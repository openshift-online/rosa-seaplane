#!/bin/bash
# CI entrypoint for unit tests.
set -euo pipefail

export UV_NO_CACHE=1

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "=== Running render.py unit tests ==="
uv run scripts/test_render.py
python3 -m unittest discover -s scripts -p 'test_authz_shell.py'
uv run --with 'PyYAML>=6.0' python -m unittest discover -s scripts -p 'test_network_policies.py'
uv run scripts/check_network_policies.py


echo ""
echo "=== Running API Gateway account ownership tests ==="
uv run scripts/test_api_gateway_account_ownership.py

echo ""
echo "=== Running promtool rule tests ==="
./ci/promtool-test.sh

echo ""
echo "=== Running Helm lock / vendored tgz check ==="
./ci/check-helm-locks.sh
