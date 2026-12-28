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
# "Next: run that script" misleads once the file is renamed: every script
# a script or the README names by its folder must exist.
while IFS=: read -r f name; do
  [[ -f "$name" ]] || problem "${f} names ${name}, which doesn't exist"
done < <(git ls-files -co --exclude-standard 'README.md' '*.sh' '*.sh.tmpl' '*.yml' 'config/*.env' 'config/*.example' | grep -v '^test/offline/' \
  | while read -r f; do [[ -f "$f" ]] && grep -oE '\b(backend|billing|config|dns-tls|email|frontend|iam|lib|network|security|test)/[a-z0-9-][a-z0-9./-]*\.(sh|sh\.tmpl|env|env\.example)\b' "$f" | sort -u | grep -vE '\.(local|secrets)\.env$|^config/prod|/\.env$' | sed "s|^|${f}:|"; done)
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
