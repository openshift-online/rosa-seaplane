#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["output_dir"])')"
"${SCRIPT_DIR}/package.sh" "${OUTPUT_DIR}" >&2
python3 -c 'import json,sys; print(json.dumps({"package_dir": sys.argv[1]}))' "${OUTPUT_DIR}"
