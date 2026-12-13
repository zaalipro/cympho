#!/usr/bin/env bash
#
# Runs the deploy's local isolation check step text with the privileged call
# replaced by a recorder that also emits stray output (text and non-text) and
# records whether its standard input was already at end-of-file, and checks
# that only the check's fixed status lines are shown and that the recorded
# call carries the service unit's settings.

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY_SCRIPT="$ROOT/deploy.sh"

TMP_DIR="$(mktemp -d /tmp/cympho-isolation-gate.XXXXXX)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
chgrp "$(id -g)" "$TMP_DIR" 2>/dev/null || true

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

unset WEB_ONLY
APP_USER=cympho
APP_NAME=cympho
DEPLOY_NONCE=deadbeef
RELEASE_DIR=/opt/cympho/releases/20261211000000-0123456789ab-deadbeef
OUTPUT_SENTINEL=sentinel-stray-output-do-not-print
ENV_SENTINEL=sentinel-environment-value-do-not-print

ENV_FILE="$TMP_DIR/cympho.env"
printf 'SECRET_KEY_BASE=%s\n' "$ENV_SENTINEL" > "$ENV_FILE"

gate_block="$(awk '
  index($0, "step \"Checking local agent isolation in the new release\"") == 1 { capture=1 }
  index($0, "step \"Running database migrations\"") == 1 { capture=0 }
  capture { print }
' "$DEPLOY_SCRIPT")"

# --- Part 1: placement and spelling ------------------------------------------

bash -n "$DEPLOY_SCRIPT" || fail "deploy.sh does not pass a syntax check"

count_exact() {
  grep -c -x -F "$1" "$DEPLOY_SCRIPT" || true
}

[ "$(count_exact 'step "Placing release at ${RELEASE_DIR}"')" = 1 ] ||
  fail "the placement step line is missing or duplicated"
[ "$(count_exact 'step "Checking local agent isolation in the new release"')" = 1 ] ||
  fail "the isolation check step line is missing or duplicated"
[ "$(count_exact 'step "Running database migrations"')" = 1 ] ||
  fail "the migrations step line is missing or duplicated"
[ "$(count_exact 'step "Activating release and restarting service"')" = 1 ] ||
  fail "the activation step line is missing or duplicated"

placement_line="$(grep -n -x -F 'step "Placing release at ${RELEASE_DIR}"' "$DEPLOY_SCRIPT" | cut -d: -f1)"
gate_line="$(grep -n -x -F 'step "Checking local agent isolation in the new release"' "$DEPLOY_SCRIPT" | cut -d: -f1)"
migration_line="$(grep -n -x -F 'step "Running database migrations"' "$DEPLOY_SCRIPT" | cut -d: -f1)"
activation_line="$(grep -n -x -F 'step "Activating release and restarting service"' "$DEPLOY_SCRIPT" | cut -d: -f1)"

{ [ "$placement_line" -lt "$gate_line" ] &&
  [ "$gate_line" -lt "$migration_line" ] &&
  [ "$migration_line" -lt "$activation_line" ]; } ||
  fail "the isolation check is not between placement and migrations and activation"

awk '
  index($0, "step \"Checking local agent isolation in the new release\"") == 1 { capture=1 }
  index($0, "step \"Running database migrations\"") == 1 { capture=0 }
  capture { print }
' "$DEPLOY_SCRIPT" > "$TMP_DIR/gate-slice"

[ -n "$gate_block" ] || fail "could not extract the isolation check step"

[ "$(grep -c -x -F 'run_remote_script <<EOF || rollback_release "Local agent isolation check failed"' "$TMP_DIR/gate-slice" || true)" = 1 ] ||
  fail "the isolation check step does not roll back with the expected reason"
[ "$(grep -c -F 'systemd-run' "$TMP_DIR/gate-slice" || true)" = 1 ] ||
  fail "the isolation check step does not make exactly one bounded call"
[ "$(grep -c -x -F '  --property=EnvironmentFile=${ENV_FILE} \' "$TMP_DIR/gate-slice" || true)" = 1 ] ||
  fail "the isolation check step does not pass the environment file by path"
[ "$(awk 'NF { last=$0 } END { print last }' "$TMP_DIR/gate-slice")" = EOF ] ||
  fail "the isolation check step is not closed before the migrations step"

awk '
  index($0, "step \"Placing release at ${RELEASE_DIR}\"") == 1 { capture=1 }
  index($0, "step \"Checking local agent isolation in the new release\"") == 1 { capture=0 }
  capture { print }
' "$DEPLOY_SCRIPT" > "$TMP_DIR/placement-slice"

[ "$(grep -c -F 'run_remote_script' "$TMP_DIR/placement-slice" || true)" = 1 ] ||
  fail "something other than the placement call runs between placement and the isolation check"
[ "$(tail -n +2 "$TMP_DIR/placement-slice" | grep -c '^step ' || true)" = 0 ] ||
  fail "another step runs between placement and the isolation check"

[ "$(grep -c -F 'Cympho.Release.check_local_cli_isolation!()' "$DEPLOY_SCRIPT" || true)" = 1 ] ||
  fail "the isolation check call is missing or duplicated in deploy.sh"
[ "$(count_exact 'ENV_FILE="${CYMPHO_ENV_FILE:-/etc/cympho.env}"')" = 1 ] ||
  fail "the environment file path definition changed"

printf 'ok - the isolation check runs after placement and before migrations and activation\n'

# --- Fixture: run the real step text with a recording privileged call --------
#
# The fake `_sudo` records its arguments, notes whether anything is left to
# read on its standard input, prints the child's recorded stdout and stderr,
# and returns the scenario's status. Values the fake reads are passed in the
# child Bash's environment on every run. The remote script is fed to
# `bash -s`, as the deploy does, so the fake inherits that stream unless the
# step redirects it.

cat > "$TMP_DIR/fake-sudo.sh" <<'FAKE_SUDO'
_sudo() {
  if [ "$1" != "systemd-run" ]; then
    printf '%s\n' 'unexpected privileged command' >&2
    exit 97
  fi
  shift
  printf '%s\000' "$@" > "$GATE_ARGV_FILE"
  if IFS= read -r -n 1 -t 2 gate_stdin_char; then
    printf 'present\n' > "$GATE_STDIN_FILE"
  fi
  cat "$GATE_STDOUT_FILE"
  cat "$GATE_STDERR_FILE" >&2
  return "$GATE_STATUS"
}
FAKE_SUDO

step() {
  printf '==> %s\n' "$*"
}

rollback_release() {
  printf '%s\n' "$1" > "$TMP_DIR/rollback-reason"
}

run_remote_script() {
  cat > "$TMP_DIR/remote-script"
  {
    printf '%s\n' 'set -euo pipefail'
    cat "$TMP_DIR/fake-sudo.sh"
    cat "$TMP_DIR/remote-script"
  } > "$TMP_DIR/remote-run.sh"
  GATE_STATUS="$gate_status" GATE_ARGV_FILE="$TMP_DIR/argv" GATE_STDOUT_FILE="$TMP_DIR/child-stdout" GATE_STDERR_FILE="$TMP_DIR/child-stderr" GATE_STDIN_FILE="$TMP_DIR/child-stdin" bash -s < "$TMP_DIR/remote-run.sh"
}

run_gate() {
  gate_label="$1"
  gate_status="$2"
  shift 2
  rm -f -- "$TMP_DIR/argv" "$TMP_DIR/rollback-reason" "$TMP_DIR/remote-script" "$TMP_DIR/child-stdin"
  : > "$TMP_DIR/child-stdout"
  : > "$TMP_DIR/child-stderr"
  for gate_line in "$@"; do
    if [ "${gate_binary:-0}" = 1 ] && [ "$gate_line" = "$LAUNCHER_OK" ]; then
      printf '%s\000\n' "$gate_line" >> "$TMP_DIR/child-stdout"
    else
      printf '%s\n' "$gate_line" >> "$TMP_DIR/child-stdout"
    fi
  done
  if [ -n "${gate_stderr_line:-}" ]; then
    printf '%s\n' "$gate_stderr_line" >> "$TMP_DIR/child-stderr"
    gate_stderr_line=
  fi
  if [ "${gate_binary:-0}" = 1 ]; then
    printf 'unexpected\000diagnostic %s\000\n' "$OUTPUT_SENTINEL" >> "$TMP_DIR/child-stdout"
    printf 'unexpected\000diagnostic %s\000\n' "$OUTPUT_SENTINEL" >> "$TMP_DIR/child-stderr"
  else
    printf 'unexpected diagnostic %s\n' "$OUTPUT_SENTINEL" >> "$TMP_DIR/child-stdout"
    printf 'unexpected diagnostic %s\n' "$OUTPUT_SENTINEL" >> "$TMP_DIR/child-stderr"
  fi
  gate_output=$(eval "$gate_block" 2>&1) || fail "$gate_label: the check step itself failed to run"
}

LAUNCHER_OK='local isolation launcher: ok'
DESCRIPTORS_OK='local isolation descriptors: ok'
PROCESS_VIEW_OK='local isolation process view: ok'
CLAUDE_OK='local isolation claude command: ok'
CLAUDE_NOT_INSTALLED='local isolation claude command: not installed'

# --- Part 2: the recorded call ------------------------------------------------

run_gate 'recorded call' 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

split_argv() {
  : > "$TMP_DIR/argv-rest"
  while IFS= read -r -d '' arg; do
    case "$arg" in
      --uid=*|--gid=*|--setenv=*|--property=EnvironmentFile=*|--property=LimitNOFILE=*|--property=NoNewPrivileges=*|--property=PrivateTmp=*|--property=ProtectSystem=*|--property=ProtectHome=*|--property=ReadWritePaths=*)
        : ;;
      *)
        printf '%s\000' "$arg" >> "$TMP_DIR/argv-rest"
        ;;
    esac
  done < "$TMP_DIR/argv" || true
}

split_argv

printf '%s\000' \
  '--wait' '--pipe' '--collect' '--quiet' \
  '--unit=cympho-isolation-check-deadbeef' \
  "--working-directory=$RELEASE_DIR" \
  '--property=RuntimeMaxSec=60s' \
  "$RELEASE_DIR/bin/cympho" 'eval' 'Cympho.Release.check_local_cli_isolation!()' \
  > "$TMP_DIR/expected-rest"

cmp -s "$TMP_DIR/expected-rest" "$TMP_DIR/argv-rest" ||
  fail "the recorded call is not the bounded placed-release check with no extra settings"

argv_all=()
argv_count=0
while IFS= read -r -d '' arg; do
  argv_all[argv_count]="$arg"
  argv_count=$((argv_count + 1))
done < "$TMP_DIR/argv" || true
[ "$argv_count" -ge 3 ] ||
  fail "the recorded call is too short to run the check"
{ [ "${argv_all[argv_count-3]}" = "$RELEASE_DIR/bin/cympho" ] &&
  [ "${argv_all[argv_count-2]}" = 'eval' ] &&
  [ "${argv_all[argv_count-1]}" = 'Cympho.Release.check_local_cli_isolation!()' ]; } ||
  fail "the recorded call does not end with the placed release check command"
if grep -a -q -F '/opt/cympho/current' "$TMP_DIR/argv"; then
  fail "the recorded call uses the current release instead of the placed one"
fi

printf 'ok - the check runs the placed release with a bound and no extra settings\n'

# --- Part 3: the mirrored settings match the unit, both ways ------------------

unit_mirror() {
  in_service=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '[Service]') in_service=1; continue ;;
      '['*) in_service=0 ;;
    esac
    [ "$in_service" = 1 ] || continue
    case "$line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      User) printf '%s\000' "--uid=$value" ;;
      Group) printf '%s\000' "--gid=$value" ;;
      Environment) printf '%s\000' "--setenv=$value" ;;
      EnvironmentFile|LimitNOFILE|NoNewPrivileges|PrivateTmp|ProtectSystem|ProtectHome|ReadWritePaths)
        printf '%s\000' "--property=$key=$value"
        ;;
      *) : ;;
    esac
  done < "$1" || true
}

argv_mirror() {
  while IFS= read -r -d '' arg; do
    case "$arg" in
      --uid=*|--gid=*|--setenv=*|--property=EnvironmentFile=*|--property=LimitNOFILE=*|--property=NoNewPrivileges=*|--property=PrivateTmp=*|--property=ProtectSystem=*|--property=ProtectHome=*|--property=ReadWritePaths=*)
        if [ "$arg" = "--property=EnvironmentFile=$ENV_FILE" ]; then
          arg='--property=EnvironmentFile=/etc/cympho.env'
        fi
        printf '%s\000' "$arg"
        ;;
    esac
  done < "$1" || true
}

unit_mirror "$ROOT/deploy/cympho.service" > "$TMP_DIR/unit-mirror"
argv_mirror "$TMP_DIR/argv" > "$TMP_DIR/argv-mirror"

cmp -s "$TMP_DIR/unit-mirror" "$TMP_DIR/argv-mirror" ||
  fail "the recorded settings do not mirror the service unit"

grep -v -x -F 'ProtectHome=true' "$ROOT/deploy/cympho.service" > "$TMP_DIR/unit-no-protect-home"
unit_mirror "$TMP_DIR/unit-no-protect-home" > "$TMP_DIR/unit-mirror-no-protect-home"
if cmp -s "$TMP_DIR/unit-mirror-no-protect-home" "$TMP_DIR/argv-mirror"; then
  fail "dropping a hardening setting from the unit still matches the recorded call"
fi

awk '
  /^EnvironmentFile=\/etc\/cympho.env$/ { first=$0; next }
  /^EnvironmentFile=-\/etc\/cympho-git.env$/ { print $0; print first; next }
  { print }
' "$ROOT/deploy/cympho.service" > "$TMP_DIR/unit-swapped-env-files"
unit_mirror "$TMP_DIR/unit-swapped-env-files" > "$TMP_DIR/unit-mirror-swapped"
if cmp -s "$TMP_DIR/unit-mirror-swapped" "$TMP_DIR/argv-mirror"; then
  fail "swapping the environment files still matches the recorded call"
fi

awk '/^\[Install\]/ { print "TimeoutStopSec=30" } { print }' \
  "$ROOT/deploy/cympho.service" > "$TMP_DIR/unit-extra-setting"
unit_mirror "$TMP_DIR/unit-extra-setting" > "$TMP_DIR/unit-mirror-extra"
cmp -s "$TMP_DIR/unit-mirror-extra" "$TMP_DIR/argv-mirror" ||
  fail "an unrelated unit setting that needs no mirror changed the comparison"

printf 'ok - the check mirrors the unit'\''s identity, environment files, environment and hardening\n'

# --- Part 4: pass and fail decisions, and nothing raw leaks -------------------

assert_no_leaks() {
  [ ! -e "$TMP_DIR/child-stdin" ] ||
    fail "$gate_label: the privileged call inherited the script stream on standard input"
  case "$gate_output" in
    *"$OUTPUT_SENTINEL"*) fail "$gate_label: stray output from the check was shown" ;;
  esac
  case "$gate_output" in
    *"$ENV_SENTINEL"*) fail "$gate_label: an environment value was shown" ;;
  esac
  if grep -a -q -F "$ENV_SENTINEL" "$TMP_DIR/argv"; then
    fail "$gate_label: an environment value reached the recorded call"
  fi
  if grep -q -F "$ENV_SENTINEL" "$TMP_DIR/remote-script"; then
    fail "$gate_label: an environment value reached the remote script"
  fi
  grep -a -q -F -e "--property=EnvironmentFile=$ENV_FILE" "$TMP_DIR/argv" ||
    fail "$gate_label: the environment file was not passed by path only"
}

assert_pass() {
  if [ -e "$TMP_DIR/rollback-reason" ]; then
    fail "$gate_label: a passing report was rolled back"
  fi
  expected_output=$(printf '%s\n' \
    '==> Checking local agent isolation in the new release' \
    "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" \
    "local isolation claude command: $1")
  [ "$gate_output" = "$expected_output" ] ||
    fail "$gate_label: a passing report did not show exactly the four status lines"
  assert_no_leaks
}

assert_rollback() {
  [ -f "$TMP_DIR/rollback-reason" ] || fail "$gate_label: a failing report was admitted"
  [ "$(cat "$TMP_DIR/rollback-reason")" = 'Local agent isolation check failed' ] ||
    fail "$gate_label: rollback used the wrong reason"
  expected_output='==> Checking local agent isolation in the new release'
  if [ "$#" -gt 0 ]; then
    for expected_line in "$@"; do
      expected_output="$expected_output
$expected_line"
    done
  fi
  [ "$gate_output" = "$expected_output" ] ||
    fail "$gate_label: a failing report did not show exactly the expected status lines"
  assert_no_leaks
}

run_gate a 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
assert_pass ok

run_gate b 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_NOT_INSTALLED"
assert_pass 'not installed'

run_gate c 0
assert_rollback

run_gate d 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK"
assert_rollback "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK"

run_gate e 0 "$LAUNCHER_OK" 'local isolation descriptors: failed' "$PROCESS_VIEW_OK" "$CLAUDE_OK"
assert_rollback "$LAUNCHER_OK" 'local isolation descriptors: failed' "$PROCESS_VIEW_OK" "$CLAUDE_OK"

run_gate f 0 'local isolation launcher: not installed' "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
case "$gate_output" in
  *'local isolation launcher: not installed'*)
    fail "f: a status combination the check cannot report was shown"
    ;;
esac
assert_rollback "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

run_gate g 0 'local isolation: not required on this system'
assert_rollback

run_gate h 1 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
assert_rollback "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

run_gate i 1 '** (RuntimeError) local isolation check failed'
assert_rollback

gate_binary=1
run_gate j 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
gate_binary=0
assert_rollback "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

gate_stderr_line="$CLAUDE_OK"
run_gate k 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK"
case "$gate_output" in
  *"$CLAUDE_OK"*) fail "k: a status line received only on standard error was shown" ;;
esac
assert_rollback "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK"

run_gate l 1 'local isolation launcher: bubblewrap not found' 'local isolation descriptors: failed' 'local isolation process view: failed' "$CLAUDE_NOT_INSTALLED"
assert_rollback 'local isolation launcher: bubblewrap not found' 'local isolation descriptors: failed' 'local isolation process view: failed' "$CLAUDE_NOT_INSTALLED"

run_gate m 1 'local isolation launcher: failed' 'local isolation descriptors: failed' 'local isolation process view: failed' 'local isolation claude command: failed'
assert_rollback 'local isolation launcher: failed' 'local isolation descriptors: failed' 'local isolation process view: failed' 'local isolation claude command: failed'

run_gate n 0 "$DESCRIPTORS_OK" "$LAUNCHER_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
assert_rollback "$DESCRIPTORS_OK" "$LAUNCHER_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

run_gate o 0 "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"
assert_rollback "$LAUNCHER_OK" "$DESCRIPTORS_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK"

printf 'ok - only a complete passing report admits the release and no raw output or environment value is shown\n'
disabled='local agents: disabled'
full=("$LAUNCHER_OK" "$DESCRIPTORS_OK" "$PROCESS_VIEW_OK" "$CLAUDE_OK")
WEB_ONLY=1
run_gate web-only 0 "$disabled"
[ ! -e "$TMP_DIR/rollback-reason" ] || fail "web-only: disabled report was rolled back"
[ "$gate_output" = "==> Checking local agent isolation in the new release
$disabled" ] || fail "web-only: unexpected status output"
assert_no_leaks
run_gate web-error 1 "$disabled"
assert_rollback "$disabled"
run_gate web-duplicate 0 "$disabled" "$disabled"
assert_rollback "$disabled" "$disabled"
gate_stderr_line="$disabled"
run_gate web-stderr 0
assert_rollback
run_gate web-full 0 "${full[@]}"
assert_rollback "${full[@]}"
WEB_ONLY=0
run_gate full-web 0 "$disabled"
assert_rollback "$disabled"
run_gate mixed 0 "${full[@]}" "$disabled"
assert_rollback "${full[@]}" "$disabled"
printf 'ok - only the requested release mode passes the placed-release check\n'
printf '1..5\n'
