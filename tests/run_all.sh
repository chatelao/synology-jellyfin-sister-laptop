#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

TESTS=(
  "python3 tests/test_compose_syntax.py"
  "bash tests/test_host_configs.sh"
)

now_ms() {
  python3 -c 'import time; print(int(time.monotonic() * 1000))'
}

total_start="$(now_ms)"
passed=0

for cmd in "${TESTS[@]}"; do
  test_file="${cmd#* }"
  t0="$(now_ms)"
  if $cmd; then
    t1="$(now_ms)"
    echo "[PASS] $test_file ($((t1 - t0)) ms)"
    passed=$((passed + 1))
  else
    t1="$(now_ms)"
    echo "[FAIL] $test_file ($((t1 - t0)) ms)"
    exit 1
  fi
done

total_end="$(now_ms)"
echo "All $passed test suite(s) passed in $((total_end - total_start)) ms."
