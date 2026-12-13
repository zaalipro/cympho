#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/cympho-deploy-source-test.XXXXXX")"

cleanup() { rm -rf -- "$FIXTURE"; }
trap cleanup EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

git -C "$FIXTURE" init -q
git -C "$FIXTURE" config user.email test@example.test
git -C "$FIXTURE" config user.name "Cympho test"
cp "$ROOT/deploy.sh" "$FIXTURE/deploy.sh"
printf 'tracked\n' >"$FIXTURE/input.txt"
printf 'private\n' >"$FIXTURE/private-note.md"
touch "$FIXTURE"/{.tool-versions,mix.exs,mix.lock}
for dir in assets bin config deploy lib priv; do
  mkdir "$FIXTURE/$dir"
  touch "$FIXTURE/$dir/fixture"
done
git -C "$FIXTURE" add .
git -C "$FIXTURE" commit -qm initial
INITIAL_REVISION="$(git -C "$FIXTURE" rev-parse HEAD)"

FAKE_BIN="$FIXTURE/fake-bin"
mkdir "$FAKE_BIN"
printf 'fake-bin/\n' >>"$FIXTURE/.git/info/exclude"
export PATH="$FAKE_BIN:$PATH" DEPLOY_RUN_LOG="$FAKE_BIN/run.log"
export DEPLOY_HOST=ambient.invalid DEPLOY_USER=ambient CYMPHO_DOMAIN=app.example.test CYMPHO_SKIP_TESTS=1
unset CYMPHO_DEPLOY_HOST CYMPHO_DEPLOY_USER CYMPHO_DEPLOY_PORT CYMPHO_SKIP_HOST_CHECK
cat >"$FAKE_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *' -G '* ]]; then
  printf 'config %s\n' "$*" >>"$DEPLOY_RUN_LOG"
  login=${FAKE_LOGIN:-operator} port=2200
  [[ " $* " == *' publisher@alternate '* || " $* " == *' -l publisher '* ]] && login=publisher
  [[ " $* " == *' -p 2222 '* ]] && port=2222
  printf 'user %s\nport %s\nhostname 192.0.2.40\n' "$login" "$port"
  exit 0
fi
printf 'connect %s\n' "${*:1:$#-1}" >>"$DEPLOY_RUN_LOG"
if [[ -x "${0%/*}/remote" ]]; then exec "${0%/*}/remote" "$@"; fi
if [[ "$*" == *"command -v flock"* ]]; then exit 0; fi
printf 'flock: failed to acquire lock\n' >&2
exit 75
EOF
cat >"$FAKE_BIN/dig" <<'EOF'
#!/usr/bin/env bash
printf 'dns %s\n' "$*" >>"$DEPLOY_RUN_LOG"
case " $* " in
  *' app.example.test '*) printf '%s\n' "${FAKE_DOMAIN_IP:-192.0.2.40}" ;;
  *' 192.0.2.40 '*) printf '192.0.2.40\n' ;;
  *) exit 1 ;;
esac
EOF
for cmd in curl rsync; do printf '#!/bin/sh\nexit 99\n' >"$FAKE_BIN/$cmd"; done
chmod +x "$FAKE_BIN"/{ssh,dig,rsync,curl}

set +e
OUTPUT="$(CYMPHO_SERVICE_NAME='bad;touch injected' CYMPHO_SKIP_HOST_CHECK=1 bash "$FIXTURE/deploy.sh" 2>&1)"
STATUS=$?
set -e
[[ "$STATUS" == 1 ]] || fail "injection-shaped service override must fail validation"
[[ "$OUTPUT" == *"simple systemd service name"* ]] ||
  fail "unsafe service override must have a stable diagnostic"
[[ ! -e "$FIXTURE/injected" ]] || fail "unsafe override must never execute shell text"

ln -s input.txt "$FIXTURE/tracked-link"
git -C "$FIXTURE" add tracked-link
git -C "$FIXTURE" commit -qm tracked-symlink
set +e
OUTPUT="$(CYMPHO_SKIP_HOST_CHECK=1 bash "$FIXTURE/deploy.sh" 2>&1)"
STATUS=$?
set -e
[[ "$STATUS" == 1 ]] || fail "a tracked source symlink must fail before deployment"
[[ "$OUTPUT" == *"tracked symlinks are not permitted in deployment source"* ]] ||
  fail "a tracked source symlink must have a stable diagnostic"
git -C "$FIXTURE" reset -q --hard "$INITIAL_REVISION"

run_fixture() {
  set +e
  OUTPUT="$(bash "$FIXTURE/deploy.sh" "$@" 2>&1)"
  STATUS=$?
  set -e
}

printf 'dirty\n' >>"$FIXTURE/input.txt"
run_fixture
[[ "$STATUS" == 1 ]] || fail "tracked worktree drift must fail before deployment"
[[ "$OUTPUT" == *"working tree, index, or untracked build inputs differ from HEAD"* ]] ||
  fail "tracked drift must explain the attestation failure"
git -C "$FIXTURE" checkout -q -- input.txt

printf 'staged\n' >>"$FIXTURE/input.txt"
git -C "$FIXTURE" add input.txt
run_fixture
[[ "$STATUS" == 1 ]] || fail "index drift must fail before deployment"
[[ "$OUTPUT" == *"working tree, index, or untracked build inputs differ from HEAD"* ]] ||
  fail "index drift must explain the attestation failure"
git -C "$FIXTURE" reset -q --hard HEAD

printf 'untracked\n' >"$FIXTURE/untracked.txt"
run_fixture
[[ "$STATUS" == 1 ]] || fail "untracked build input must fail before deployment"
[[ "$OUTPUT" == *"working tree, index, or untracked build inputs differ from HEAD"* ]] ||
  fail "untracked drift must explain the attestation failure"

rm -f "$FIXTURE/untracked.txt"
[[ ! -s "$DEPLOY_RUN_LOG" ]] || fail "source checks must precede SSH configuration and DNS"
run_fixture
grep -Eq '^config .* hostkey$' "$DEPLOY_RUN_LOG" || fail "expected ssh -G on hostkey, ignoring ambient deployment variables"
[[ "$STATUS" == 1 ]] || fail "a held host lock must refuse a concurrent deploy"
[[ "$OUTPUT" == *"Refusing concurrent deploy"* ]] ||
  fail "a held host lock must produce a stable diagnostic"

for login in root cympho 'bad;login'; do
  : >"$DEPLOY_RUN_LOG"
  FAKE_LOGIN="$login" run_fixture
  [[ "$STATUS" != 0 ]] && grep -q '^config ' "$DEPLOY_RUN_LOG" &&
    ! grep -q '^connect ' "$DEPLOY_RUN_LOG" || fail "unsafe resolved login must abort before connection"
done
: >"$DEPLOY_RUN_LOG"
FAKE_DOMAIN_IP=192.0.2.41 run_fixture
[[ "$STATUS" != 0 ]] && grep -q '^dns .*app.example.test' "$DEPLOY_RUN_LOG" &&
  ! grep -Eq '^connect |^dns .*hostkey' "$DEPLOY_RUN_LOG" || fail "mismatched DNS must abort before connection"

: >"$DEPLOY_RUN_LOG"
cat >"$FAKE_BIN/remote" <<'EOF'
#!/usr/bin/env bash
command="${!#}"
case "$command" in
  *"flock --nonblock"*)
    printf 'CYMPHO_DEPLOY_LOCKED\n'
    exec sleep 60
    ;;
  *"command -v flock"*) exit 0 ;;
  *"if sudo test -L '/opt/cympho/current'"*)
    printf '/opt/cympho/releases/20260101010101'
    ;;
  *"release-revision"*)
    [[ "${FAKE_PREVIOUS_OK:-0}" == 1 ]] || exit 1
    printf 'abcdef1234567'
    ;;
  *"Cympho.BuildInfo.revision"*) printf 'abcdef1234567' ;;
  *)
    printf '%s\n' "$command" >>"$DEPLOY_RUN_LOG"
    if [[ "$command" == *"bash -s"* || "$command" == *"'bash' '-s'"* ]]; then
      body=$(cat)
      printf '%s\n' "$body" >>"$DEPLOY_RUN_LOG"
      if [[ "$body" == *'DB_PUBLISH_PORT='* ]]; then
        printf '%s\n' "${FAKE_DB_PORT:-6501}"
        exit "${FAKE_DB_PORT_STATUS:-0}"
      fi
      # An absent db.env: anything but the parent-path check that needs it fails.
      if [[ "${FAKE_NO_DB_ENV:-0}" == 1 && "$body" == *'/opt/cympho/db.env'* &&
            "$body" != *'database-env-parent'* ]]; then
        printf 'db.env missing\n' >>"$DEPLOY_RUN_LOG"
        exit 1
      fi
      if [[ "$body" == *'build-native.sh'* ]]; then
        printf 'build reached\n' >>"$DEPLOY_RUN_LOG"
        exit 1
      fi
      if [[ "${FAKE_BWRAP_FAILURE:-0}" == 1 && "$body" == *'/usr/bin/bwrap'* ]]; then
        printf 'probe refused\n' >>"$DEPLOY_RUN_LOG"
        exit 1
      fi
      if [[ "${FAKE_MANAGED_PATH_FAILURE:-0}" == 1 &&
            "$body" == *"validate_managed_directory_path"* ]]; then
        printf '%s\n' 'Managed deployment path is not a canonical directory: /opt/cympho/releases' >&2
        exit 1
      fi
      if [[ "${FAKE_ACCOUNT_FAILURE:-0}" == 1 &&
            "$body" == *"Application service account"* ]]; then
        printf '%s\n' 'Application service account must not have supplementary groups.' >&2
        exit 1
      fi
    fi
    printf '%s\n' '---' >>"$DEPLOY_RUN_LOG"
    ;;
esac
EOF
cat >"$FAKE_BIN/rsync" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 2 && $1 != -e ]]; do shift; done
[[ $1 == -e ]] || exit 1
printf 'rsync %s %s\n' "$2" "${!#}" >>"$DEPLOY_RUN_LOG"
cd -- "${@: -2:1}" || exit 1
shopt -s dotglob
export LC_ALL=C
printf '%s\n' * >>"$DEPLOY_RUN_LOG.inputs"
find . ! -perm -0044 -print >>"$DEPLOY_RUN_LOG.private"
EOF
chmod +x "$FAKE_BIN/remote" "$FAKE_BIN/rsync"

FAKE_BWRAP_FAILURE=1 run_fixture
[[ "$STATUS" != 0 ]] && grep -q '^probe refused$' "$DEPLOY_RUN_LOG" || fail "must abort on failed sandbox probe"
grep -Fq '/usr/bin/true' "$DEPLOY_RUN_LOG" || fail "probe must exercise a real sandbox command"
if grep -Eq '^rsync |install -d |systemctl .*restart|cympho-migrate-|(install|tee|mv) .*/etc/cympho.env|build-native.sh' "$DEPLOY_RUN_LOG"; then
  fail "sandbox refusal must leave the existing installation unchanged"
fi
: >"$DEPLOY_RUN_LOG"

set +e
OUTPUT="$(PATH="$FAKE_BIN:$PATH" DEPLOY_RUN_LOG="$DEPLOY_RUN_LOG" \
  FAKE_MANAGED_PATH_FAILURE=1 CYMPHO_SKIP_HOST_CHECK=1 \
  bash "$FIXTURE/deploy.sh" 2>&1)"
STATUS=$?
set -e
[[ "$STATUS" == 1 ]] || fail "an unsafe managed deployment path must abort deployment"
[[ "$OUTPUT" == *"Managed deployment path is not a canonical directory"* ]] ||
  fail "an unsafe managed path must have a stable diagnostic"
if grep -Fq '_sudo install -d -m 0755 -o root -g root /opt/cympho' "$DEPLOY_RUN_LOG"; then
  fail "managed path validation must run before bootstrap directory writes"
fi
if grep -Eq "sudo rm -rf '?/opt/cympho/sources/" "$DEPLOY_RUN_LOG"; then
  fail "cleanup must not delete a source path rejected by managed-path validation"
fi
: >"$DEPLOY_RUN_LOG"

set +e
OUTPUT="$(PATH="$FAKE_BIN:$PATH" DEPLOY_RUN_LOG="$DEPLOY_RUN_LOG" \
  FAKE_ACCOUNT_FAILURE=1 CYMPHO_SKIP_HOST_CHECK=1 \
  bash "$FIXTURE/deploy.sh" 2>&1)"
STATUS=$?
set -e
[[ "$STATUS" == 1 ]] || fail "an unsafe application service account must abort deployment"
[[ "$OUTPUT" == *"must not have supplementary groups"* ]] ||
  fail "an unsafe application service account must have a stable diagnostic"
if grep -Fq '_sudo install -d -m 0755 -o root -g root /opt/cympho' "$DEPLOY_RUN_LOG"; then
  fail "service account validation must run before bootstrap directory writes"
fi
: >"$DEPLOY_RUN_LOG"

run_fixture
[[ "$STATUS" == 1 ]] || fail "an invalid previous manifest must abort deployment"
[[ "$OUTPUT" == *"Current release has no valid trusted revision manifest; refusing deployment."* ]] ||
  fail "an invalid previous manifest must have a stable diagnostic"
if [[ "$OUTPUT" == *"==> Ensuring secrets"* ]]; then
  fail "an invalid previous manifest must abort before environment/secret mutation"
fi
if [[ "$OUTPUT" == *"==> Snapshotting installed systemd units"* ]] ||
   [[ "$OUTPUT" == *"==> Installing systemd units"* ]]; then
  fail "an invalid previous manifest must abort before systemd-unit mutation"
fi
if [[ "$OUTPUT" == *"==> Verifying Postgres"* ]]; then
  fail "an invalid previous manifest must abort before Postgres preflight"
fi
if [[ "$OUTPUT" == *"==> Building native release"* ]]; then
  fail "an invalid previous manifest must abort before release build"
fi
if grep -Fq 'cympho-migrate-' "$DEPLOY_RUN_LOG"; then
  fail "an invalid previous manifest must abort before migrations"
fi
if grep -Fq '_sudo ln -sfn /opt/cympho/releases/' "$DEPLOY_RUN_LOG"; then
  fail "an invalid previous manifest must abort before release cutover"
fi

diff -u <(printf '%s\n' .tool-versions assets bin config deploy lib mix.exs mix.lock priv) "$DEPLOY_RUN_LOG.inputs" ||
  fail "sync only build inputs, without private notes, lock or temporary files"
grep -q '^dns .*app.example.test' "$DEPLOY_RUN_LOG" && ! grep -q '^dns .*hostkey' "$DEPLOY_RUN_LOG" ||
  fail "compare the domain with the resolved address, not the alias"
for mode in default override; do
  if [[ $mode == override ]]; then
    : >"$DEPLOY_RUN_LOG"
    CYMPHO_DEPLOY_HOST=alternate CYMPHO_DEPLOY_USER=publisher CYMPHO_DEPLOY_PORT=2222 run_fixture
    grep -Eq '^config .*[@ ]alternate$' "$DEPLOY_RUN_LOG" || fail "resolve the explicit alias"
  fi
  for transport in connect rsync; do
    grep -q "^$transport " "$DEPLOY_RUN_LOG" || fail "missing $transport"
  done
  while IFS= read -r line; do
    [[ $line == *StrictHostKeyChecking=yes* && $line == *UpdateHostKeys=no* ]] || fail "pin host keys for both transports"
    if [[ $mode == default ]]; then
      [[ $line =~ [[:space:]](operator@)?hostkey(:|$) && $line != *' -p'* ]] || fail "honor alias login and port"
    else
      [[ $line == *'publisher@alternate'* && $line == *' -p 2222 '* ]] || fail "apply explicit transport overrides"
    fi
  done < <(grep -E '^(connect|rsync) ' "$DEPLOY_RUN_LOG")
done

# Database port discovery: a port printed by a failed remote read must not be
# trusted, a valid read reaches the build, and an explicit port needs no db.env.
db_port_case() {
  : >"$DEPLOY_RUN_LOG"
  FAKE_PREVIOUS_OK=1 run_fixture
  grep -q '^build reached$' "$DEPLOY_RUN_LOG"
}
FAKE_DB_PORT_STATUS=255 db_port_case && fail "a failed database port read must stop before the build"
[[ "$OUTPUT" == *"DB_PUBLISH_PORT"* ]] || fail "a failed database port read needs a stable diagnostic"
FAKE_DB_PORT=not-a-port db_port_case && fail "an invalid database port must stop before the build"
db_port_case || fail "a valid database port must reach the build"
grep -qx '_sudo test ! -L /opt/cympho/db.env' "$DEPLOY_RUN_LOG" && grep -qx '_sudo test -f /opt/cympho/db.env' "$DEPLOY_RUN_LOG" ||
  fail "the database port read must check no-link and regular-file separately"
FAKE_NO_DB_ENV=1 CYMPHO_DB_PORT=6502 db_port_case ||
  fail "an explicit CYMPHO_DB_PORT must not require db.env"

# Web-only changes only the launcher preflight and the builder's second argument.
: >"$DEPLOY_RUN_LOG"
run_fixture --web-only --provision
[[ "$STATUS" != 0 && ! -s "$DEPLOY_RUN_LOG" ]] || fail "web-only must reject provisioning before SSH"
FAKE_PREVIOUS_OK=1 FAKE_BWRAP_FAILURE=1 run_fixture --web-only
grep -q '^build reached$' "$DEPLOY_RUN_LOG" || fail "web-only must reach the build without a launcher"
grep -Eq "build-native.sh '?${INITIAL_REVISION}'? '?1'? " "$DEPLOY_RUN_LOG" || fail "missing web-only build argument"
grep -Fq '/etc/systemd/system/cympho.service' "$DEPLOY_RUN_LOG" &&
  grep -Fq 'validate_managed_directory_path' "$DEPLOY_RUN_LOG" || fail "web-only skipped installation or path checks"
if grep -Eq '/usr/bin/bwrap|cympho-sandbox-preflight-|(install|tee|mv) .*(/etc/cympho.env|/etc/systemd/system/)' "$DEPLOY_RUN_LOG"; then
  fail "web-only must not probe the launcher or replace environment files or units"
fi
: >"$DEPLOY_RUN_LOG"
WEB_ONLY=1 CYMPHO_WEB_ONLY=1 FAKE_PREVIOUS_OK=1 run_fixture
grep -Fq '/usr/bin/bwrap' "$DEPLOY_RUN_LOG" &&
  grep -Eq "build-native.sh '?${INITIAL_REVISION}'? '?0'? " "$DEPLOY_RUN_LOG" || fail "ambient flags must not select web-only"

# A private operator umask must not make the synced source unreadable to the
# service's build user; only the extracted source is pinned to 022.
: >"$DEPLOY_RUN_LOG"; rm -f -- "$DEPLOY_RUN_LOG.private"
(umask 077; FAKE_PREVIOUS_OK=1 run_fixture; [[ "$(umask)" == 0077 ]]) || fail "the operator umask must stay unchanged"
grep -q '^rsync ' "$DEPLOY_RUN_LOG" && [[ -f "$DEPLOY_RUN_LOG.private" && ! -s "$DEPLOY_RUN_LOG.private" ]] ||
  fail "extracted source must be world-readable under a private umask: $(head -3 "$DEPLOY_RUN_LOG.private" 2>/dev/null)"

grep -Fq 'snapshot_runtime_env' "$ROOT/deploy.sh" ||
  fail "deploy must snapshot runtime environment files before mutation"
grep -Fq 'restore_runtime_env' "$ROOT/deploy.sh" ||
  fail "deploy must restore runtime environment files during rollback"
grep -Fq 'Refusing to regenerate secrets when a current release exists.' "$ROOT/deploy.sh" ||
  fail "deploy must refuse missing environment secrets on an existing release"
grep -Fq 'Refusing to overwrite externally changed runtime environment file' "$ROOT/deploy.sh" ||
  fail "runtime environment rollback must use compare-and-swap"
grep -Fq 'Application service group must not have named members.' "$ROOT/deploy.sh" ||
  fail "deploy must reject supplementary readers of the service secret group"
grep -Fq 'Application service group must not be shared by another account.' "$ROOT/deploy.sh" ||
  fail "deploy must reject another account sharing the service group as its primary GID"
grep -Fq 'Application service group GID must not have another group alias.' "$ROOT/deploy.sh" ||
  fail "deploy must reject numeric aliases of the service group"
grep -Fq 'Application service account UID must not be shared by another username.' "$ROOT/deploy.sh" ||
  fail "deploy must reject numeric aliases of the service account"
grep -Fq 'validate_root_owned_ancestor_chain' "$ROOT/deploy.sh" ||
  fail "deploy must validate root-owned privileged path ancestors"
grep -Fq '_sudo install -d -m 0755 -o root -g root ${SOURCES_DIR}' "$ROOT/deploy.sh" ||
  fail "the privileged sources parent must be root-owned"
grep -Fq "validate_root_owned_ancestor_chain '\${DEPLOY_ROOT}/data' data-parent" "$ROOT/deploy.sh" ||
  fail "the privileged data parent must reject service-user ownership"
python3 - "$ROOT/deploy.sh" <<'PY' || fail "data parent must be root-owned before app-owned leaves are created"
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
parent = '_sudo install -d -m 0755 -o root -g root ${DEPLOY_ROOT}/data'
leaf = '_sudo install -d -m 0750 -o ${APP_USER} -g ${APP_USER} ${UPLOADS_DIR}'
raise SystemExit(0 if parent in s and s.index(parent) < s.index(leaf) else 1)
PY
grep -Fq '_sudo find ${SOURCE_DIR}/_rel -type l -print -quit' "$ROOT/deploy.sh" ||
  fail "deploy must reject every symlink in the extracted release"
grep -Fq '_sudo find ${RELEASE_DIR} -type l -print -quit' "$ROOT/deploy.sh" ||
  fail "deploy must reject every symlink in the published release"
grep -Fq 'find "${DEPLOY_CONTEXT}" -xdev -type l -print -quit' "$ROOT/deploy.sh" ||
  fail "deploy must reject symlinks in the extracted source archive"
[[ "$(grep -c 'git --no-replace-objects -C "${REPO_DIR}"' "$ROOT/deploy.sh")" -ge 6 ]] ||
  fail "every local Git attestation operation must disable replacement objects"
grep -Fq "_sudo systemctl show '\${SERVICE_NAME}' -p MainPID --value" "$ROOT/deploy.sh" ||
  fail "deploy readiness must obtain the service MainPID"
grep -Fq 'Readiness accepted only while MainPID remains active' "$ROOT/deploy.sh" ||
  fail "deploy readiness must remain associated with one active MainPID"
printf 'ok - deploy refuses tracked, indexed, and untracked source drift before attestation\n'
printf 'ok - deploy fails closed when the host serialization lock is held\n'
printf 'ok - deploy rejects injection-shaped environment overrides before use\n'
printf 'ok - deploy refuses an unattestable previous release before migration/cutover\n'
printf 'ok - deploy rejects unsafe managed path ancestors before bootstrap writes\n'
printf 'ok - deploy rejects unsafe existing application service accounts before writes\n'
printf 'ok - deploy rejects tracked and extracted release symlinks\n'
printf 'ok - deploy readiness is bound to one stable active MainPID\n'
printf '1..8\n'
