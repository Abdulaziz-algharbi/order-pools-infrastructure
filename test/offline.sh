#!/usr/bin/env bash
# Every check that needs no AWS account: lint, then the offline tests, all
# at the same time. Takes seconds, costs nothing, touches nothing.
#   ./test/offline.sh                      everything
#   ./test/offline.sh deploy settings      just those test files
#   UPDATE_SNAPSHOTS=1 ./test/offline.sh   record new snapshots (read the diff!)
# (test/verify-dev.sh is the other kind: it checks a live environment.)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
for cmd in jq git shellcheck openssl xxd; do
  command -v "$cmd" >/dev/null || { echo "Needs ${cmd}." >&2; exit 1; }
done

logs="$(mktemp -d)"
trap 'rm -rf "$logs"' EXIT
names=("$@")
if [[ ${#names[@]} -eq 0 ]]; then
  names=(lint)
  for f in test/offline/*.test.sh; do names+=("$(basename "$f" .test.sh)"); done
fi

pids=()
for name in "${names[@]}"; do
  if [[ "$name" == "lint" ]]; then file=test/lint.sh; else file="test/offline/${name}.test.sh"; fi
  bash "$file" > "${logs}/${name}" 2>&1 &
  pids+=($!)
done

failed=()
for i in "${!names[@]}"; do
  wait "${pids[$i]}" || failed+=("${names[$i]}")
  echo "${names[$i]}"
  cat "${logs}/${names[$i]}"
done
echo
if [[ ${#failed[@]} -gt 0 ]]; then echo "FAILED: ${failed[*]}"; exit 1; fi
echo "All ${#names[@]} files passed."
