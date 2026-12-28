#!/usr/bin/env bash
# What the provisioning scripts do when AWS says no, or when they are run
# in the wrong order: stop, and say so.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Each script, on an empty account, with the first thing it creates or
# sets up refused: it has to stop there and say so.
for script in network/*.sh security/*.sh iam/*.sh backend/0*.sh dns-tls/*.sh frontend/0*.sh; do
  new_world fresh
  use_state
  cat > "${FAKE_DIR}/override.sh" <<'O'
override() {
  case "$CALL" in
    "ssm put-parameter") return 1 ;;
    *" create-"* | *" put-"* | *" run-"* | *" request-"* | *" authorize-"* | *" change-"*)
      echo "$CALL" >> "${FAKE_DIR}/refused"; echo "AccessDenied" >&2; exit 254 ;;
  esac
  return 1
}
O
  ANSWERS=owner@example.com run "$script" dev
  fails "${script} stops"
  equals "${script} tries nothing after it" "$(wc -l < "${FAKE_DIR}/refused" | tr -d ' ')" "1"
done

new_world fresh
cat > "${FAKE_DIR}/override.sh" <<'O'
override() { [[ "$CALL" == "ec2 create-internet-gateway" ]] && exit 254; return 1; }
O
ANSWERS=owner@example.com run ./deploy.sh dev
fails "deploy.sh stops at a step that fails"
lacks "and doesn't start the next one" "$(calls)" "route-table"

new_world fresh
run backend/01-ec2-instance.sh dev
fails "a script run too early"
contains "names what is missing" "$OUTPUT" "missing — run the network/"

finish
