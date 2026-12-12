#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "${SCRIPT_DIR}/.." && pwd)
PATCH_DIR="${REPO_ROOT}/patches"
RUNNER_DIR="${REPO_ROOT}/.work/actions-runner"

dry_run=0
commit_patches=0

usage() {
    cat <<'EOF'
Usage: scripts/apply-patches.sh [options]

Options:
  --source-dir <path>  Runner source tree (default: .work/actions-runner)
  --dry-run            Validate patches without changing files
  --commit             Create one local git commit for each applied patch
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source-dir)
            RUNNER_DIR=$2
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --commit)
            commit_patches=1
            shift
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ ! -d "${RUNNER_DIR}" ]]; then
    echo "Runner source directory not found: ${RUNNER_DIR}" >&2
    echo "Run scripts/sync-upstream.sh first or pass --source-dir." >&2
    exit 1
fi

declare -a patch_files=()

if [[ -f "${PATCH_DIR}/series.txt" ]]; then
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        [[ "${line}" =~ ^# ]] && continue
        patch_files+=("${PATCH_DIR}/${line}")
    done < "${PATCH_DIR}/series.txt"
fi

if [[ ${#patch_files[@]} -eq 0 ]]; then
    while IFS= read -r file; do
        patch_files+=("${file}")
    done < <(find "${PATCH_DIR}" -maxdepth 1 -type f -name '*.patch' | sort)
fi

if [[ ${#patch_files[@]} -eq 0 ]]; then
    echo "No patch files found in ${PATCH_DIR}; skipping."
    exit 0
fi

patch_target=${RUNNER_DIR}
if [[ ${dry_run} -eq 1 ]]; then
    validation_dir=$(mktemp -d)
    trap 'rm -rf "${validation_dir}"' EXIT
    cp -a "${RUNNER_DIR}/." "${validation_dir}/"
    patch_target=${validation_dir}
fi

for patch_file in "${patch_files[@]}"; do
    if [[ ! -f "${patch_file}" ]]; then
        echo "Missing patch file: ${patch_file}" >&2
        exit 1
    fi

    if [[ "$(basename "${patch_file}")" == "0003-update-vulnerable-webutilities.patch" ]]; then
        project_file="${patch_target}/src/Runner.Worker/Runner.Worker.csproj"
        if [[ ! -f "${project_file}" ]]; then
            echo "Runner.Worker project not found: ${project_file}" >&2
            exit 1
        fi

        dependency_state=$(python3 - "${project_file}" <<'PY'
import re
import sys
from pathlib import Path

project = Path(sys.argv[1])
text = project.read_text()
pattern = re.compile(
    r'<PackageReference\b(?=[^>]*\b(?:Include|Update)\s*=\s*["\']Microsoft\.AspNetCore\.WebUtilities["\'])[^>]*>',
    re.DOTALL,
)
matches = list(pattern.finditer(text))
if len(matches) > 1:
    raise SystemExit(
        "Runner.Worker.csproj already contains multiple Microsoft.AspNetCore.WebUtilities references."
    )
if not matches:
    print("missing")
    raise SystemExit(0)

match = matches[0]
tag = match.group(0)
version_match = re.search(r'\bVersion\s*=\s*(["\'])([^"\']+)\1', tag)
desired = (8, 0, 34)
current = None
if version_match:
    numeric = re.match(r'^(\d+(?:\.\d+){1,3})', version_match.group(2))
    if numeric:
        current = tuple(int(part) for part in numeric.group(1).split('.'))
        current += (0,) * (4 - len(current))

if current is not None and current >= desired + (0,):
    print("satisfied")
    raise SystemExit(0)

if version_match:
    replacement = f'Version={version_match.group(1)}8.0.34{version_match.group(1)}'
    updated_tag = tag[:version_match.start()] + replacement + tag[version_match.end():]
else:
    updated_tag = tag[:-1] + ' Version="8.0.34">'

project.write_text(text[:match.start()] + updated_tag + text[match.end():])
print("updated")
PY
)
        case "${dependency_state}" in
            satisfied)
                echo "Skipping $(basename "${patch_file}"): WebUtilities is already pinned to 8.0.34 or newer."
                continue
                ;;
            updated)
                echo "Updated existing WebUtilities reference to 8.0.34."
                if [[ ${dry_run} -eq 0 && ${commit_patches} -eq 1 ]]; then
                    git -C "${RUNNER_DIR}" add -A
                    git -C "${RUNNER_DIR}" commit -m "Apply $(basename "${patch_file}" .patch)"
                fi
                continue
                ;;
            missing)
                ;;
            *)
                echo "Unexpected WebUtilities patch state: ${dependency_state}" >&2
                exit 1
                ;;
        esac
    fi

    echo "Applying $(basename "${patch_file}")"
    if [[ ${dry_run} -eq 1 ]]; then
        patch --batch --forward --fuzz=3 -d "${patch_target}" -p1 < "${patch_file}"
    else
        patch --batch --forward --fuzz=3 -d "${patch_target}" -p1 < "${patch_file}"
        if [[ ${commit_patches} -eq 1 ]]; then
            git -C "${RUNNER_DIR}" add -A
            git -C "${RUNNER_DIR}" commit -m "Apply $(basename "${patch_file}" .patch)"
        fi
    fi
done

echo "Patch application complete."
