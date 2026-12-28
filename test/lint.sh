#!/usr/bin/env bash
# Reads every script without running it: syntax, shellcheck, bash 4
# features (macOS ships 3.2, see lib/common.sh), and the workflows.
set -uo pipefail
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars) # set when run from a git hook
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
failed=0
problem() { echo "  FAIL  $1"; failed=1; }

scripts=()
while IFS= read -r f; do [[ -f "$f" ]] && scripts+=("$f"); done \
  < <(git ls-files -co --exclude-standard '*.sh' '*.sh.tmpl' 'test/offline/bin/*')

for f in "${scripts[@]}"; do
  /bin/bash -n "$f" || problem "syntax: $f"
  # Comments may name these features; code may not use them.
  [[ "$f" == "test/lint.sh" ]] && continue # it names them in the pattern
  # (sed blanks comment lines rather than dropping them: line numbers stay)
  if sed -E 's/^[[:space:]]*#.*//' "$f" | grep -nE '\b(mapfile|readarray)\b|(declare|local) -[a-zA-Z]*[An]|\$\{[^}]*(,|\^)\}|\[-1\]|printf [^|]*%\(|\bwait -n\b'; then
    problem "needs bash 4: $f"
  fi
done
# Every script is run as ./name, except the ones that are only sourced.
for f in $(git ls-files -co --exclude-standard '*.sh' 'test/offline/bin/*' | grep -vE '^lib/|helpers.sh$'); do
  [[ ! -f "$f" || -x "$f" ]] || problem "not executable: $f"
done
shellcheck --severity=warning "${scripts[@]}" || problem "shellcheck"
if command -v actionlint >/dev/null; then
  # actionlint 1.7.12 doesn't know job.workflow_repository/_sha yet (GitHub
  # documents them under "Contexts" for called workflows).
  actionlint -ignore 'property "workflow_(repository|sha)" is not defined' || problem "actionlint"
else
  echo "  (actionlint isn't installed: workflows not checked)"
fi
[[ "$failed" -eq 0 ]] && echo "  ok    ${#scripts[@]} scripts"
exit "$failed"
