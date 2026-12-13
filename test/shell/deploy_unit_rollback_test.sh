#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"

python3 - "$ROOT/deploy.sh" <<'PY'
import sys

deploy = open(sys.argv[1], encoding="utf-8").read()


def require(fragment, message):
    if fragment not in deploy:
        raise SystemExit(f"not ok - {message}")


def require_in(section, fragment, message):
    if fragment not in section:
        raise SystemExit(f"not ok - {message}")


def require_before(first, second, message):
    require(first, message)
    require(second, message)
    if deploy.index(first) >= deploy.index(second):
        raise SystemExit(f"not ok - {message}")


require_before(
    'step "Snapshotting installed systemd units"',
    'step "Installing systemd units"',
    "both installed units must be snapshotted before either is activated",
)
require(
    "snapshot_systemd_units",
    "deploy must expose one fail-closed systemd-unit snapshot operation",
)
require(
    "restore_systemd_units",
    "deploy must expose one systemd-unit restore operation used by failures",
)

for unit in ("cympho.service", "cympho-git-agent.service"):
    require(
        unit,
        f"transaction must cover {unit}",
    )
require(
    'live="/etc/systemd/system/\\$unit"',
    "both unit names must resolve under /etc/systemd/system",
)

restore_start = deploy.index("restore_systemd_units()")
restore_end = deploy.index("\ncommit_systemd_units()", restore_start)
restore_body = deploy[restore_start:restore_end]
if restore_body.count("cmp -s") < 2:
    raise SystemExit(
        "not ok - restore must compare both live units before overwriting external changes"
    )
require_in(
    restore_body,
    "systemctl daemon-reload",
    "unit restoration must reload the systemd manager",
)
snapshot_start = deploy.index("snapshot_systemd_units()")
snapshot_end = deploy.index("\nrestore_systemd_units()", snapshot_start)
snapshot_body = deploy[snapshot_start:snapshot_end]
require_in(
    snapshot_body,
    "systemctl is-enabled",
    "snapshot must record whether the main unit was enabled before deployment",
)
require_in(
    snapshot_body,
    "main-unit.enabled",
    "enable-state evidence must be stored with the protected unit snapshot",
)
require_in(snapshot_body, "main-unit.active", "snapshot must record prior main service active state")
require_in(snapshot_body, "stat -c '%a %u %g'", "snapshot must preserve prior unit metadata")
require_in(snapshot_body, "main-unit.active", "snapshot must preserve active state text")
require_in(snapshot_body, "Unexpected active state", "snapshot must fail closed on transitional active states")
if "is-active --quiet" in snapshot_body:
    raise SystemExit("not ok - active-state snapshot must preserve exact systemctl text")
require_in(restore_body, "unit.meta", "rollback must validate saved unit metadata")
require_in(restore_body, 'fresh_meta="644 0 0"', "rollback must use installed candidate metadata, not read-only source metadata")
if "fresh_meta=\\$(_sudo stat -c '%a %u %g' -- \\\"\\$fresh\\\")" in restore_body:
    raise SystemExit("not ok - rollback must not treat source mode 0444 as installed unit metadata")
require_in(restore_body, '-m "\\$prior_mode" -o "\\$prior_uid" -g "\\$prior_gid"', "rollback must restore exact prior unit metadata")
require_in(snapshot_body, "Active state does not match an absent main unit", "snapshot must reject active not-found service state")
require_in(restore_body, "main-unit.active", "rollback must restore prior main service active state")
require_in(restore_body, "systemctl restart", "rollback must restore a previously active service")
require_in(restore_body, "systemctl stop", "rollback must restore a previously inactive service")
if restore_body.index("systemctl stop ${SERVICE_NAME}") >= restore_body.index("restore_unit ${SERVICE_NAME}.service"):
    raise SystemExit("not ok - first-deploy cleanup must stop a possibly started service before removing its unit")
if snapshot_body.count("enabled|disabled|not-found) ;;\n") != 1 or restore_body.count(
    "enabled|disabled|not-found) ;;\n"
) < 1 or "static|" in snapshot_body or "static|" in restore_body:
    raise SystemExit(
        "not ok - enable-state transaction must fail closed on states it cannot restore exactly"
    )
require_in(
    snapshot_body,
    "Enablement state does not match the installed main unit",
    "snapshot must reject contradictory is-enabled output and unit-file existence",
)
require_in(
    restore_body,
    "systemctl disable",
    "rollback must undo enablement when the main unit was previously disabled or absent",
)
require_in(
    restore_body,
    "systemctl enable",
    "rollback must restore prior main-unit enablement",
)
require_in(
    restore_body,
    "main-unit.enable-attempted",
    "rollback must distinguish an interrupted enable operation",
)
require_in(
    restore_body,
    "main-unit.expected-enabled",
    "rollback must require activation-owned expected enablement evidence",
)
if "Refusing automatic unit rollback after an interrupted enable operation" in restore_body:
    raise SystemExit("not ok - known partial enable outcomes must remain CAS-restorable")
require_in(restore_body, "Ambiguous enable operation outcome", "unknown partial enablement must still fail closed")
require_in(
    restore_body,
    "Unexpected current enablement state",
    "rollback must fail closed when live enablement differs from activation evidence",
)
disable_call = restore_body.index("systemctl disable")
restore_main_call = restore_body.index("\nrestore_unit ${SERVICE_NAME}.service")
if disable_call >= restore_main_call:
    raise SystemExit(
        "not ok - rollback must remove new enablement while the new unit bytes still exist"
    )
if "systemctl disable ${SERVICE_NAME} >/dev/null 2>&1 || true" in restore_body:
    raise SystemExit("not ok - rollback must fail closed if prior disablement cannot be restored")
require(
    'main_live=/etc/systemd/system/${SERVICE_NAME}.service',
    "enable-state restore must identify whether the main unit was actually installed",
)
require(
    'if [ "\\$current_enabled_state" = enabled ] && [ "\\$main_enabled_state" != enabled ]',
    "rollback must disable only a known newly enabled unit",
)
if "systemctl enable ${SERVICE_NAME} >/dev/null 2>&1 || true" in deploy:
    raise SystemExit("not ok - enablement failure must trigger transactional rollback")

install_step = deploy.index('step "Installing systemd units"')
install_end = deploy.index('\nstep "Verifying Postgres', install_step)
install_body = deploy[install_step:install_end]
require_in(install_body, "stat -c '%a %u %g'", "unit installation must inspect existing metadata")
require_in(install_body, '644 0 0', "unit installation must require root-owned non-writable metadata")
require_in(install_body, 'install_unit \"\\$unit_src\" \"\\$unit_dst\"', "unsafe metadata must trigger atomic reinstall")
require_in(
    install_body,
    "main-unit.enable-attempted",
    "activation must record enablement intent before invoking systemctl enable",
)
require_in(
    install_body,
    "main-unit.expected-enabled",
    "activation must record successfully read-back enablement",
)
if "_sudo tee '${UNIT_SNAPSHOT_DIR}/main-unit.enable" in install_body:
    raise SystemExit("not ok - enablement transaction markers must not use tee publication")
require_in(install_body, "atomic_enable_marker", "enablement markers must use atomic same-directory publication")
require_in(install_body, "sync -d", "enablement markers must sync their file and parent directory")
require_in(install_body, "enable_status=\\$?", "enable command failure must be captured before readback recording")
if install_body.index("enable_status=\\$?") >= install_body.index("systemctl is-enabled"):
    raise SystemExit("not ok - enable failure status must be captured before mandatory readback")
if install_body.index("main-unit.enable-attempted") >= install_body.index("systemctl enable"):
    raise SystemExit("not ok - enablement intent must be recorded before enable starts")
if install_body.index("systemctl enable") >= install_body.index("main-unit.expected-enabled"):
    raise SystemExit("not ok - expected enablement marker must follow successful enable")
require_in(
    install_body,
    "systemctl is-enabled",
    "activation must read enablement back before recording its expected state",
)
enable_call = install_body.index("systemctl enable")
enable_readback = install_body.index("systemctl is-enabled")
expected_marker = install_body.index("main-unit.expected-enabled")
if not enable_call < enable_readback < expected_marker:
    raise SystemExit(
        "not ok - expected enablement must be recorded only after successful enable readback"
    )

cleanup_start = deploy.index("cleanup_local()")
cleanup_end = deploy.index("\n}\n", cleanup_start)
cleanup_body = deploy[cleanup_start:cleanup_end]
require(
    "restore_systemd_units",
    "the EXIT trap must restore units after failures before release cutover",
)
if cleanup_body.index("restore_systemd_units") >= cleanup_body.index('kill "${DEPLOY_LOCK_PID}"'):
    raise SystemExit("not ok - unit restoration must run while the remote deploy lock is held")
require_in(
    cleanup_body,
    '"${UNIT_SNAPSHOT_CLEANUP_DEBT}" != "1"',
    "post-commit cleanup debt must preserve its referenced source evidence",
)
require_in(
    cleanup_body,
    "restore_systemd_units under-held-lock",
    "EXIT cleanup must never independently reacquire from a restore helper",
)
require(
    'PREVIOUS_RELEASE=""\n# Assigned only after a release id exists.',
    "rollback release path must be initialized before any failure can expand it",
)
require_before(
    'RELEASE_DIR=""',
    "cleanup_local()",
    "release path initialization must precede the EXIT failure handler",
)
require_before(
    "trap cleanup_local EXIT",
    'RELEASE_DIR="${RELEASES_DIR}/${RELEASE_ID}"',
    "the failure handler is installed before a release directory exists",
)
require_in(cleanup_body, "restore_transaction_after_lock_loss", "lock loss must restore env and units under one reacquired lock")
require_in(cleanup_body, "under-held-lock", "cleanup must use non-reacquiring restore mode while original lock is live")
require_in(cleanup_body, "restore_transaction_after_lock_loss", "cleanup must funnel lock-loss races through one coordinator")
transaction_start = deploy.index("restore_transaction_after_lock_loss()")
transaction_end = deploy.index("\n}\n", transaction_start)
transaction_body = deploy[transaction_start:transaction_end]
require_in(transaction_body, "restore_runtime_env under-recovered-lock", "combined recovery must restore env under recovered lock")
require_in(transaction_body, "restore_systemd_units under-recovered-lock", "combined recovery must restore units under recovered lock")
if transaction_body.count("flock --wait 20") != 1:
    raise SystemExit("not ok - lock-loss transaction must reacquire exactly one bounded flock")
if transaction_body.index("restore_runtime_env") >= transaction_body.index("restore_systemd_units"):
    raise SystemExit("not ok - lock-loss transaction must restore environment before systemd units")
cas_start = deploy.index("run_remote_script_with_current_link_cas()")
cas_end = deploy.index("\n}\n", cas_start)
cas_body = deploy[cas_start:cas_end]
require_in(cas_body, "run_ssh_nonfatal", "cleanup CAS runner must return lock loss to the coordinator")
if '| run_ssh "bash -s"' in cas_body:
    raise SystemExit("not ok - cleanup CAS runner must not use fail-fast run_ssh")
if "run_remote_script_with_reacquired_lock" in deploy:
    raise SystemExit("not ok - individual restore helpers must not reacquire their own flock")
require_in(restore_body, '_sudo ln -s "\\$previous_release" "\\$rollback_link"', "recovery must stage the previous release link")
require_in(restore_body, '_sudo mv -fT -- "\\$rollback_link"', "recovery must atomically publish the previous release link")
require_in(restore_body, "systemctl restart ${SERVICE_NAME}", "recovery must restart the previous release after cutover rollback")
require_in(restore_body, '[ "\\$current_enabled_state" != "\\$expected_current_state" ] &&', "unit rollback must accept an already-restored prior enablement state")
require_in(restore_body, '[ "\\$main_enabled_state" != not-found ] || [ "\\$current_enabled_state" != disabled ]', "retry after disabling a newly installed candidate must accept only the sealed disabled candidate state")
require_in(restore_body, '[ "\\$main_enabled_state" = not-found ] && _sudo test -f "\\$main_live"', "rollback must stop a newly started service before removing an absent prior unit")
require_in(restore_body, 'under-recovered-lock', "recovery mode must trigger current-link CAS")

rollback_start = deploy.index("rollback_release()")
rollback_end = deploy.index('\nstep "Placing release', rollback_start)
rollback_body = deploy[rollback_start:rollback_end]
require_in(rollback_body, "prior_active_state", "rollback must read saved active state before probing")
require_in(rollback_body, "readiness probe skipped", "inactive rollback must report skipped readiness probe")
require_in(rollback_body, "systemctl is-active", "inactive rollback must verify exact inactive state")
require(
    "restore_systemd_units",
    "post-cutover rollback must restore unit bytes as well as the release link",
)
require_in(rollback_body, "atomic_current_link", "explicit rollback must atomically publish the prior release link")
require_in(rollback_body, "restore_systemd_units", "explicit rollback must delegate active-state restoration to unit rollback")
first_branch = rollback_body[rollback_body.index('No previous release exists'):]
if 'systemctl stop ${SERVICE_NAME}" || true' in first_branch:
    raise SystemExit("not ok - first deployment stop failure must remain recoverable")
if 'sudo rm -f \'${CURRENT_LINK}\'" || true' in first_branch:
    raise SystemExit("not ok - first deployment link removal failure must remain recoverable")
require_in(first_branch, "Failed to stop first deployment service", "first deployment stop failure needs a stable diagnostic")
if not first_branch.index("systemctl stop") < first_branch.index("sudo rm -f -- '${CURRENT_LINK}'") < first_branch.index("restore_runtime_env") < first_branch.index("restore_systemd_units"):
    raise SystemExit("not ok - first deployment must stop, remove link, then consume rollback snapshots")

public_ready = deploy.index('echo "Public HTTPS readiness verified at revision ${BUILD_REVISION}."')
commit_call = deploy.index('UNIT_SNAPSHOT_ACTIVE=0', public_ready)
if public_ready >= commit_call:
    raise SystemExit("not ok - new unit bytes must not be committed until public readiness succeeds")
commit_start = deploy.index("commit_systemd_units()")
commit_end = deploy.index("\n}\n", commit_start)
commit_body = deploy[commit_start:commit_end]
require_in(
    commit_body,
    "UNIT_SNAPSHOT_ACTIVE=0",
    "logical unit commit must be recorded locally",
)
require_in(
    commit_body,
    "WARNING: committed systemd-unit snapshot cleanup failed",
    "failed post-commit cleanup must leave explicit cleanup debt",
)
require_in(
    commit_body,
    "run_remote_script_nonfatal",
    "post-commit snapshot cleanup must be best-effort even if the lock holder died",
)
if commit_body.index("UNIT_SNAPSHOT_ACTIVE=0") >= commit_body.index("run_remote_script_nonfatal"):
    raise SystemExit(
        "not ok - local transaction must commit before ambiguous remote snapshot deletion"
    )
if "run_ssh" in commit_body or "ssh \"${SSH_OPTS[@]}\"" in commit_body:
    raise SystemExit(
        "not ok - best-effort post-commit cleanup must not invoke the fail-fast lock guard"
    )
if "commit_systemd_units || rollback_release" in deploy:
    raise SystemExit("not ok - snapshot cleanup failure after public readiness must not roll release back")
require_in(
    deploy[public_ready:],
    "UNIT_SNAPSHOT_ACTIVE=0",
    "combined logical commit must clear unit transaction before cleanup",
)
require_in(
    deploy[public_ready:],
    "ENV_SNAPSHOT_ACTIVE=0",
    "combined logical commit must clear environment transaction before cleanup",
)

for current_fragment in ("ln -sfn '${CURRENT_LINK}'", "ln -sfn \"${CURRENT_LINK}\""):
    if current_fragment in deploy:
        raise SystemExit("not ok - current release cutover must not use non-atomic ln -sfn")
require_in(deploy, "atomic_current_link", "release cutover/rollback must use atomic current-link replacement")
activation_start = deploy.index('step "Activating release and restarting service"')
activation_end = deploy.index('\nstep "Attested readiness check', activation_start)
activation_body = deploy[activation_start:activation_end]
require_in(activation_body, "mv -fT", "release activation must publish current with atomic rename")

require_in(rollback_body, '[[ "${rollback_link_ok}" == "1" ]] && restore_systemd_units', "explicit rollback must not restore the service before the old link is back")
require_in(snapshot_body, '[ \'${PROVISION}\' = 1 ] || ! _sudo test -e "\\$snapshot_parent"', "an existing-host deploy must not re-install an existing snapshot parent")

print("ok - deploy snapshots and transactionally restores both systemd units")
PY

# Behavioral: an existing-host recovery that publishes the old link and then
# loses its connection before the restart must restart on the retry, which
# sees the old link and has no in-memory cutover. The real restore and CAS
# functions run locally; only sudo, systemctl and the transport are faked.
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cympho-unit-rollback.XXXXXX")"
trap 'rm -rf -- "$TMP_DIR"' EXIT
eval "$(awk '/^run_remote_script_with_current_link_cas\(\)/{c=1} /^atomic_current_link\(\)/{c=0} c' "$ROOT/deploy.sh")"
eval "$(awk '/^restore_systemd_units\(\)/{c=1} /^commit_systemd_units\(\)/{c=0} c' "$ROOT/deploy.sh")"
cat >"$TMP_DIR/fake-sudo" <<'FAKE'
_sudo() {
  local args=() arg
  for arg in "$@"; do args+=("${arg/#\/etc\/systemd\/system/$FIXTURE_ETC}"); done
  set -- "${args[@]}"
  case "$1" in
    systemctl)
      printf '%s\n' "$*" >>"$FIXTURE_LOG"
      case "$2" in
        is-enabled) echo enabled ;;
        is-active) state="$(cat "$FIXTURE_STATE" 2>/dev/null || echo inactive)"; echo "$state"; [ "$state" = active ] ;;
        restart|stop) [ ! -e "$FIXTURE_DROP" ] || { rm -f -- "$FIXTURE_DROP"; exit 255; }
          printf '%s resolves %s\n' "$2" "$(readlink -- "$FIXTURE_CURRENT" 2>/dev/null || true)" >>"$FIXTURE_LOG"
          if [ "$2" = restart ]; then echo active >"$FIXTURE_STATE"
          elif [ -z "${FIXTURE_STOP_STAYS:-}" ] && [ "$(cat "$FIXTURE_STATE" 2>/dev/null || true)" = active ]; then echo inactive >"$FIXTURE_STATE"; fi
          if [ "$2" = stop ] && [ -n "${FIXTURE_STOP_SWAP:-}" ]; then ln -sfn "$FIXTURE_SWAP_TARGET" "$FIXTURE_CURRENT"; fi ;;
      esac ;;
    stat) echo 0 ;;
    sync) [ -z "${FIXTURE_SYNC_SWAP:-}" ] || ln -sfn "$FIXTURE_SWAP_TARGET" "$FIXTURE_CURRENT" ;;
    touch) printf '%s\n' "$*" >>"$FIXTURE_LOG"; "$@" ;;
    mv) printf '%s\n' "$*" >>"$FIXTURE_LOG"; shift 2; [ "$1" = -- ] && shift
      if mv --version >/dev/null 2>&1; then command mv -fT -- "$@"; else command mv -fh -- "$@"; fi ;;
    *) "$@" ;;
  esac
}
sleep() { :; }
FAKE
run_fenced_ssh_nonfatal() {
  sed -e '/^_sudo() { sudo "\$@"; }$/{r '"$TMP_DIR/fake-sudo" -e 'd;}' | bash
}
export FIXTURE_ETC="$TMP_DIR/etc" FIXTURE_LOG="$TMP_DIR/systemctl.log" FIXTURE_DROP="$TMP_DIR/drop"
export FIXTURE_STATE="$TMP_DIR/state" FIXTURE_CURRENT="$TMP_DIR/current" FIXTURE_SWAP_TARGET="$TMP_DIR/other"
export FIXTURE_NOT_READY="$TMP_DIR/not-ready"
mkdir -p "$FIXTURE_ETC" "$TMP_DIR/releases/old" "$TMP_DIR/releases/new" "$TMP_DIR/snapshot" "$TMP_DIR/source/deploy" "$TMP_DIR/source/bin"
touch "$TMP_DIR/source/deploy/cympho.service" "$TMP_DIR/source/deploy/cympho-git-agent.service"
# Ready only when the service runs and the release current names carries the
# expected identity, asked for through the trusted source validator.
cat >"$TMP_DIR/source/bin/cymphoctl" <<'FAKE'
#!/usr/bin/env bash
printf 'readiness %s\n' "${3:-}" >>"$FIXTURE_LOG"
[ "$1 $2" = "readiness --expect-revision" ] && [ ! -e "$FIXTURE_NOT_READY" ] &&
  [ "$(cat "$FIXTURE_STATE")" = active ] && [ "$(cat "$FIXTURE_CURRENT/identity")" = "$3" ] &&
  [ "$CYMPHOCTL_SERVICE_NAME:$CYMPHOCTL_HEALTH_PORT:$CYMPHOCTL_APP_HOST" = cympho:4000:example.test ] &&
  [ "$CYMPHOCTL_HEALTH_VALIDATOR" = "${0%/cymphoctl}/cympho-health-validator" ]
FAKE
chmod +x "$TMP_DIR/source/bin/cymphoctl"
CURRENT_LINK="$TMP_DIR/current" PREVIOUS_RELEASE="$TMP_DIR/releases/old" RELEASE_DIR="$TMP_DIR/releases/new"
UNIT_SNAPSHOT_DIR="$TMP_DIR/snapshot" SOURCE_DIR="$TMP_DIR/source" SERVICE_NAME=cympho
DEPLOY_CONTEXT="$TMP_DIR" DEPLOY_NONCE=deadbeef DEPLOY_LOCK_PID=$$ PROVISION=0 RELEASE_CUTOVER=0 UNIT_SNAPSHOT_ACTIVE=1
ln -s "$RELEASE_DIR" "$CURRENT_LINK"
echo enabled >"$UNIT_SNAPSHOT_DIR/main-unit.enabled"
echo active >"$UNIT_SNAPSHOT_DIR/main-unit.active"
: >"$FIXTURE_DROP"
if restore_systemd_units under-recovered-lock; then
  echo "not ok - fixture must drop the connection before the restart" >&2; exit 1
fi
[ "$(readlink -- "$CURRENT_LINK")" = "$PREVIOUS_RELEASE" ] || { echo "not ok - recovery must publish the old link" >&2; exit 1; }
: >"$FIXTURE_LOG"
restore_systemd_units under-recovered-lock || { echo "not ok - retry must succeed" >&2; exit 1; }
grep -qx 'systemctl restart cympho' "$FIXTURE_LOG" ||
  { echo "not ok - retry after an interrupted recovery must restart the previous release" >&2; exit 1; }
[ ! -e "$UNIT_SNAPSHOT_DIR" ] || { echo "not ok - successful retry must retire the snapshot" >&2; exit 1; }

# Pre-cutover failure stays non-disruptive: old link, no marker, no restart.
mkdir "$UNIT_SNAPSHOT_DIR"
echo enabled >"$UNIT_SNAPSHOT_DIR/main-unit.enabled"
echo active >"$UNIT_SNAPSHOT_DIR/main-unit.active"
UNIT_SNAPSHOT_ACTIVE=1
: >"$FIXTURE_LOG"
restore_systemd_units under-recovered-lock || { echo "not ok - pre-cutover recovery must succeed" >&2; exit 1; }
! grep -Eq 'systemctl (restart|stop)' "$FIXTURE_LOG" ||
  { echo "not ok - pre-cutover recovery must not touch the running service" >&2; exit 1; }
echo "ok - interrupted existing-host recovery restarts the previous release on retry"

# Behavioral: a web-only activation stops the prior service while the current
# link still names it (ExecStop uses that release's cookie), inspects the
# stopped service's files, rechecks the link and only then switches and starts.
ACT="$(mkdir "$TMP_DIR/act" && cd -- "$TMP_DIR/act" && pwd -P)"
export ACT ACT_LOG="$TMP_DIR/act.log"
ACTIVATION="$(awk '/^step "Activating release and restarting service"/{c=1} /^step "Attested readiness check/{c=0} c' "$ROOT/deploy.sh")"
cat >"$TMP_DIR/act-sudo" <<'FAKE'
_sudo() {
  printf '%s\n' "$*" >>"$ACT_LOG"
  case "$1" in
    systemctl)
      case "$2" in
        stop)
          printf 'stop identity %s\n' "$(cat "$ACT/current/identity")" >>"$ACT_LOG"
          [ -n "${ACT_STOP_STAYS:-}" ] || printf '%s\n' "${ACT_STOP_STATE-inactive}" >"$ACT/stopped"
          [ -z "${ACT_STOP_SWAP:-}" ] || ln -sfn "$ACT/other" "$ACT/current" ;;
        start|restart)
          printf '%s identity %s\n' "$2" "$(cat "$ACT/current/identity")" >>"$ACT_LOG"
          rm -f "$ACT/stopped" ;;
        is-active) if [ -e "$ACT/stopped" ]; then cat "$ACT/stopped"; return 3; else echo active; fi ;;
        show) [ "$3 $4 $6" = "cympho -p --value" ] || return 97
          [ "${ACT_SHOW_FAIL:-}" != "$5" ] || return 1
          eval "printf '%s\n' \"\${ACT_SHOW_$5-\$(_act_show_default $5)}\""
          [ "${ACT_SHOW_RC:-}" != "$5" ] ;;
        list-jobs) [ "$3 $4" = "--no-legend cympho.service" ] || return 97
          printf '%s' "${ACT_JOBS:-}"; return "${ACT_JOBS_RC:-0}" ;;
        *) return 98 ;;
      esac ;;
    test) set -- "${@//\/sys\/fs\/cgroup/$ACT/cgroup}"; "$@" ;;
    grep) set -- "${@//\/sys\/fs\/cgroup/$ACT/cgroup}"; "$@" || return; return "${ACT_GREP_RC:-0}" ;;
    find) set -- "${@//\/sys\/fs\/cgroup/$ACT/cgroup}"; local out; out="$("$@")" || return
      case "$2" in "$ACT/cgroup/"*) [ -z "${ACT_FIND_OUT+x}" ] || out="$ACT_FIND_OUT"
        [ -z "$out" ] || printf '%s\n' "${out//"$ACT"\/cgroup//sys/fs/cgroup}"; return "${ACT_FIND_RC:-0}" ;; esac
      [ -z "$out" ] || printf '%s\n' "$out" ;;
    mv) shift 2; [ "$1" = -- ] && shift
      if mv --version >/dev/null 2>&1; then command mv -fT -- "$@"; else command mv -fh -- "$@"; fi ;;
    sync) [ -z "${ACT_SYNC_SWAP:-}" ] || ln -sfn "$ACT/other" "$ACT/current" ;;
    *) "$@" ;;
  esac
}
_act_show_default() { case "$1" in ActiveState|SubState) echo failed ;; Result) echo exit-code ;; *) echo 0 ;; esac; }
FAKE
act_setup() {
  rm -rf -- "$ACT" && mkdir -p "$ACT"/{old,new,other,snapshot,uploads/sub,claude-home/.ssh,claude-home/.config/git,cgroup/system.slice}
  : >"$ACT/cgroup/system.slice/cgroup.controllers"
  echo previous >"$ACT/old/identity"; echo new >"$ACT/new/identity"; echo other >"$ACT/other/identity"
  ln -s "$ACT/old" "$ACT/current"
  echo enabled >"$ACT/snapshot/main-unit.enabled"; echo active >"$ACT/snapshot/main-unit.active"
  : >"$ACT/uploads/sub/file"
  echo ACT_SECRET_VALUE >"$ACT/claude-home/.cld"; : >"$ACT/claude-home/.gitconfig"
  : >"$ACT_LOG"; rm -f -- "$TMP_DIR/act-rollback"
}
act_run() (
  step() { :; }
  rollback_release() { printf '%s\n' "$1" >"$TMP_DIR/act-rollback"; return 1; }
  run_remote_script() { { printf '%s\n' 'set -euo pipefail'; cat "$TMP_DIR/act-sudo"; cat; } | bash; }
  WEB_ONLY="${ACT_WEB_ONLY:-1}" PROVISION=0 SERVICE_NAME=cympho DEPLOY_NONCE=deadbeef DEPLOY_ROOT="$ACT"
  CURRENT_LINK="$ACT/current" PREVIOUS_RELEASE="$ACT/old" RELEASE_DIR="$ACT/new"
  UNIT_SNAPSHOT_DIR="$ACT/snapshot" UPLOADS_DIR="$ACT/uploads"
  eval "${ACTIVATION}"$'\n'
)
act_fail() {
  [ "$(readlink -- "$ACT/current")" = "$1" ] || { echo "not ok - $2: link must stay unswitched" >&2; exit 1; }
  ! grep -Eq '^(start|restart) identity' "$ACT_LOG" || { echo "not ok - $2: no service may start" >&2; exit 1; }
  [ -s "$TMP_DIR/act-rollback" ] || { echo "not ok - $2: failure must reach rollback" >&2; exit 1; }
}

act_setup
act_run >"$TMP_DIR/act.out" 2>&1 || { cat "$TMP_DIR/act.out" >&2; echo "not ok - web-only activation must succeed" >&2; exit 1; }
grep -qx 'stop identity previous' "$ACT_LOG" || { echo "not ok - web-only must stop the prior release through its own link" >&2; exit 1; }
grep -qx 'start identity new' "$ACT_LOG" || { echo "not ok - web-only must start the new release after the switch" >&2; exit 1; }
! grep -q '^restart identity' "$ACT_LOG" || { echo "not ok - web-only must not restart across releases" >&2; exit 1; }
[ "$(readlink -- "$ACT/current")" = "$ACT/new" ] || { echo "not ok - web-only must switch the link" >&2; exit 1; }
[ -f "$ACT/snapshot/service-reconcile" ] || { echo "not ok - web-only must leave the reconcile marker in the snapshot" >&2; exit 1; }
sync_line="$(grep -nx "sync -d $ACT/snapshot" "$ACT_LOG" | head -1 | cut -d: -f1)"
stop_line="$(grep -nx 'systemctl stop cympho' "$ACT_LOG" | head -1 | cut -d: -f1)"
[ -n "$sync_line" ] && [ -n "$stop_line" ] && [ "$sync_line" -lt "$stop_line" ] ||
  { echo "not ok - the reconcile marker must be synced before the stop" >&2; exit 1; }

# A successful stop whose old ExecStop exited nonzero leaves the unit failed;
# the switch proceeds only when systemd shows it fully quiescent.
act_stop_case() {
  local expect="$1" label="$2" prep="$3"; shift 3
  act_setup; eval "$prep"
  if (export ACT_STOP_STATE=failed "$@"; act_run) >"$TMP_DIR/act.out" 2>&1; then
    [ "$expect" = ok ] || { echo "not ok - $label must be refused" >&2; exit 1; }
    grep -qx 'start identity new' "$ACT_LOG" || { echo "not ok - $label must start the new release" >&2; exit 1; }
  else
    [ "$expect" = refused ] || { cat "$TMP_DIR/act.out" >&2; echo "not ok - $label must be accepted" >&2; exit 1; }
    act_fail "$ACT/old" "$label"
  fi
  ! grep -q 'reset-failed' "$ACT_LOG" || { echo "not ok - $label must not reset the failed state" >&2; exit 1; }
}
cg="$ACT/cgroup/system.slice/cympho.service"
act_stop_case ok "quiescent failed stop, cgroup removed" :
act_stop_case ok "quiescent failed stop, empty cgroup" 'mkdir "$cg" && printf "populated 0\nfrozen 0\n" >"$cg/cgroup.events"'
act_stop_case refused "failed stop with live cgroup" 'mkdir "$cg" && printf "populated 1\nfrozen 0\n" >"$cg/cgroup.events"'
act_stop_case refused "failed stop with unreadable cgroup events" 'mkdir "$cg"'
act_stop_case refused "failed stop without cgroup v2" 'rm "$ACT/cgroup/system.slice/cgroup.controllers"'
act_stop_case refused "failed stop with main pid" : ACT_SHOW_MainPID=42
act_stop_case refused "failed stop with control pid" : ACT_SHOW_ControlPID=43
act_stop_case refused "failed stop with wrong result" : ACT_SHOW_Result=signal
act_stop_case refused "failed stop with wrong substate" : ACT_SHOW_SubState=dead
act_stop_case refused "failed stop with empty result" : ACT_SHOW_Result=
act_stop_case refused "failed stop with show error" : ACT_SHOW_FAIL=ControlPID
act_stop_case refused "failed stop with pending job" : ACT_JOBS='9 cympho.service start waiting'
act_stop_case refused "failed stop with list-jobs error" : ACT_JOBS_RC=1
act_stop_case refused "failed stop with wrong active state" : ACT_SHOW_ActiveState=inactive
act_stop_case refused "failed stop with show error and right output" : ACT_SHOW_RC=Result
act_stop_case refused "failed stop with active state show error" : ACT_SHOW_RC=ActiveState
act_stop_case refused "failed stop with events read error and right output" 'mkdir "$cg" && printf "populated 0\n" >"$cg/cgroup.events"' ACT_GREP_RC=2
act_stop_case refused "failed stop with cgroup lookup error, empty output" : ACT_FIND_RC=1
act_stop_case refused "failed stop with cgroup lookup error, right output" 'mkdir "$cg" && printf "populated 0\n" >"$cg/cgroup.events"' ACT_FIND_RC=1
act_stop_case refused "failed stop with unexpected cgroup lookup output" : ACT_FIND_OUT=/sys/fs/cgroup/system.slice/other.service
act_stop_case refused "sentinel state after stop" : ACT_STOP_STATE=ACT_SECRET_VALUE
! grep -q ACT_SECRET_VALUE "$TMP_DIR/act.out" || { echo "not ok - refusal must not echo the unit state" >&2; exit 1; }
act_stop_case refused "unknown state after stop" : ACT_STOP_STATE=deactivating
act_stop_case refused "empty state after stop" : ACT_STOP_STATE=

act_setup; ACT_STOP_STAYS=1 act_run >/dev/null 2>&1 && { echo "not ok - a service still active after stop must fail" >&2; exit 1; }
act_fail "$ACT/old" "still-active service"
act_setup; ACT_STOP_SWAP=1 act_run >/dev/null 2>&1 && { echo "not ok - a link changed during the stop must fail" >&2; exit 1; }
act_fail "$ACT/other" "link changed during stop"
act_setup; ACT_SYNC_SWAP=1 act_run >/dev/null 2>&1 && { echo "not ok - a link changed at marker sync must fail" >&2; exit 1; }
! grep -qx 'systemctl stop cympho' "$ACT_LOG" || { echo "not ok - a link changed at marker sync must stop nothing" >&2; exit 1; }
act_fail "$ACT/other" "link changed at marker sync"
# An alias resolving to the prior release is still a different literal link,
# which recovery refuses, so it must refuse before the stop.
act_setup; rm -rf -- "$ACT/other" && ln -s "$ACT/old" "$ACT/other"
ACT_SYNC_SWAP=1 act_run >/dev/null 2>&1 && { echo "not ok - an alias to the prior release at marker sync must fail" >&2; exit 1; }
! grep -qx 'systemctl stop cympho' "$ACT_LOG" || { echo "not ok - an alias to the prior release at marker sync must stop nothing" >&2; exit 1; }
act_fail "$ACT/other" "alias to the prior release at marker sync"

act_bad() {
  local label="$1"; shift
  act_setup; "$@"
  if act_run >"$TMP_DIR/act.out" 2>&1; then echo "not ok - $label must be refused" >&2; exit 1; fi
  ! grep -q ACT_SECRET_VALUE "$TMP_DIR/act.out" "$ACT_LOG" || { echo "not ok - $label: home file contents must not be read" >&2; exit 1; }
  grep -qx 'stop identity previous' "$ACT_LOG" || { echo "not ok - $label must be inspected after the stop" >&2; exit 1; }
  act_fail "$ACT/old" "$label"
}
act_bad "symlinked uploads directory" eval 'rm -rf "$ACT/uploads" && mkdir "$ACT/real-uploads" && ln -s "$ACT/real-uploads" "$ACT/uploads"'
act_bad "symlink inside uploads" ln -s /etc/hosts "$ACT/uploads/sub/link"
act_bad "hard link inside uploads" ln "$ACT/uploads/sub/file" "$ACT/uploads/hard"
act_bad "fifo inside uploads" mkfifo "$ACT/uploads/pipe"
act_bad "symlinked .cld" eval 'rm "$ACT/claude-home/.cld" && ln -s /etc/hosts "$ACT/claude-home/.cld"'
act_bad "directory .gitconfig" eval 'rm "$ACT/claude-home/.gitconfig" && mkdir "$ACT/claude-home/.gitconfig"'
act_bad "regular-file .ssh" eval 'rm -r "$ACT/claude-home/.ssh" && : >"$ACT/claude-home/.ssh"'
act_bad "symlinked .config" eval 'mv "$ACT/claude-home/.config" "$ACT/cfg" && ln -s "$ACT/cfg" "$ACT/claude-home/.config"'
act_bad "symlinked .config/git" eval 'rmdir "$ACT/claude-home/.config/git" && ln -s "$ACT/old" "$ACT/claude-home/.config/git"'

# Absent optional home entries are accepted.
act_setup; rm -rf -- "$ACT/claude-home/.cld" "$ACT/claude-home/.gitconfig" "$ACT/claude-home/.ssh" "$ACT/claude-home/.config"
act_run >/dev/null 2>&1 || { echo "not ok - absent home entries must be accepted" >&2; exit 1; }

# The marker left by a failed inspection makes old-link recovery restart the
# prior service even though the link never moved.
act_setup; ln -s /etc/hosts "$ACT/uploads/link"
act_run >/dev/null 2>&1 && { echo "not ok - fixture inspection must fail" >&2; exit 1; }
CURRENT_LINK="$ACT/current" PREVIOUS_RELEASE="$ACT/old" RELEASE_DIR="$ACT/new" UNIT_SNAPSHOT_DIR="$ACT/snapshot" UNIT_SNAPSHOT_ACTIVE=1
WEB_ONLY=1 FIXTURE_CURRENT="$ACT/current" PREVIOUS_REVISION=previous APP_PORT=4000 DOMAIN=example.test
: >"$FIXTURE_LOG"
restore_systemd_units under-recovered-lock || { echo "not ok - recovery after a web-only stop must succeed" >&2; exit 1; }
grep -qx 'systemctl restart cympho' "$FIXTURE_LOG" && grep -qx 'readiness previous' "$FIXTURE_LOG" ||
  { echo "not ok - recovery after a web-only stop must restart and verify the prior service" >&2; exit 1; }
[ "$(readlink -- "$ACT/current")" = "$ACT/old" ] || { echo "not ok - recovery must keep the old link" >&2; exit 1; }

# Normal mode keeps its activation: no early stop and no marker.
act_setup; ACT_WEB_ONLY=0 act_run >/dev/null 2>&1 || { echo "not ok - normal activation must succeed" >&2; exit 1; }
! grep -q '^stop identity' "$ACT_LOG" && [ ! -e "$ACT/snapshot/service-reconcile" ] &&
  grep -qx 'restart identity new' "$ACT_LOG" || { echo "not ok - normal activation must be unchanged" >&2; exit 1; }
echo "ok - web-only activation stops the prior release before the switch and recovers on failure"

# Behavioral: after a web-only cutover (for example a post-start readiness
# failure), both the explicit rollback and the EXIT recovery stop the running
# candidate while current still names it (ExecStop uses that release's cookie),
# and only then move the link back and restart the previous release.
eval "$(awk '/^atomic_current_link\(\)/{c=1} /^snapshot_runtime_env\(\)/{c=0} c' "$ROOT/deploy.sh")"
eval "$(awk '/^rollback_release\(\)/{c=1} /^step "Placing release/{c=0} c' "$ROOT/deploy.sh")"
RB="$(mkdir "$TMP_DIR/rb" && cd -- "$TMP_DIR/rb" && pwd -P)"
run_remote_script() { { printf '%s\n' 'set -euo pipefail' '_sudo() { sudo "$@"; }'; cat; } | run_fenced_ssh_nonfatal; }
run_ssh_capture() { local __v="$1" __out; shift; __out="$(bash -c 'sudo() { "$@"; }; '"$*")"; printf -v "$__v" '%s' "$__out"; }
run_ssh() { return 0; }
restore_runtime_env() { printf 'env restore\n' >>"$FIXTURE_LOG"; }
rb_setup() {
  rm -rf -- "$RB" && mkdir -p "$RB"/{old,new,other,snapshot}
  echo previous >"$RB/old/identity"; echo new >"$RB/new/identity"
  ln -s "$RB/new" "$RB/current"
  echo enabled >"$RB/snapshot/main-unit.enabled"; echo "${2:-active}" >"$RB/snapshot/main-unit.active"
  echo "${1:-active}" >"$FIXTURE_STATE"; : >"$FIXTURE_LOG"; rm -f -- "$FIXTURE_NOT_READY"
  CURRENT_LINK="$RB/current" PREVIOUS_RELEASE="$RB/old" RELEASE_DIR="$RB/new" UNIT_SNAPSHOT_DIR="$RB/snapshot"
  FIXTURE_CURRENT="$RB/current" FIXTURE_SWAP_TARGET="$RB/other" WEB_ONLY=1 RELEASE_CUTOVER=0 UNIT_SNAPSHOT_ACTIVE=1
  PREVIOUS_REVISION=previous APP_PORT=4000 DOMAIN=example.test ENV_SNAPSHOT_ACTIVE=0
}
rb_line() { { grep -nx -- "$1" "$FIXTURE_LOG" || true; } | head -1 | cut -d: -f1; }
rb_ordered() {
  local label="$1" marker stop mv restart
  marker="$(rb_line "touch $RB/snapshot/service-reconcile")"
  stop="$(rb_line "stop resolves $RB/new")"
  mv="$({ grep -n "^mv -fT -- .*cympho.* $RB/current\$" "$FIXTURE_LOG" || true; } | head -1 | cut -d: -f1)"
  restart="$(rb_line "restart resolves $RB/old")"
  [ -n "$marker" ] && [ -n "$stop" ] && [ -n "$mv" ] && [ -n "$restart" ] &&
    [ "$marker" -lt "$stop" ] && [ "$stop" -lt "$mv" ] && [ "$mv" -lt "$restart" ] ||
    { cat "$FIXTURE_LOG" >&2; echo "not ok - $label: marker, candidate stop, link move, restart must run in order" >&2; exit 1; }
  [ "$(readlink -- "$RB/current")" = "$RB/old" ] || { echo "not ok - $label: previous link must be restored" >&2; exit 1; }
  ! grep -q "resolves $RB/old" <(sed -n "1,${mv}p" "$FIXTURE_LOG") ||
    { echo "not ok - $label: the previous release must not be touched before the link moves" >&2; exit 1; }
}
rb_refused() {
  local label="$1" link="$2"
  [ "$(readlink -- "$RB/current")" = "$link" ] || { echo "not ok - $label: link must stay unchanged" >&2; exit 1; }
  ! grep -Eq '^(restart resolves|mv -fT)' "$FIXTURE_LOG" ||
    { cat "$FIXTURE_LOG" >&2; echo "not ok - $label: no link move or restart may follow" >&2; exit 1; }
  [ "$(cat "$RB/old/identity")" = previous ] && [ -f "$RB/snapshot/service-reconcile" ] ||
    { echo "not ok - $label: previous release and durable marker must be kept" >&2; exit 1; }
}
rb_explicit() { ( rollback_release "Readiness check failed" ) >"$TMP_DIR/rb.out" 2>&1 || true; }

for state in active failed; do
  rb_setup "$state"; rb_explicit
  rb_ordered "explicit rollback from $state candidate"
  grep -q 'Rollback readiness verified' "$TMP_DIR/rb.out" || { cat "$TMP_DIR/rb.out" >&2; echo "not ok - explicit rollback from $state candidate must finish" >&2; exit 1; }
  env_line="$(rb_line 'env restore')"; stop_line="$(rb_line "stop resolves $RB/new")"
  [ -n "$env_line" ] && [ "$stop_line" -lt "$env_line" ] || { echo "not ok - environment restore must follow the candidate stop" >&2; exit 1; }
  rb_setup "$state"; restore_systemd_units under-recovered-lock || { cat "$FIXTURE_LOG" >&2; echo "not ok - recovery from $state candidate must succeed" >&2; exit 1; }
  rb_ordered "recovery from $state candidate"
done
rb_setup; FIXTURE_STOP_STAYS=1 rb_explicit; rb_refused "explicit rollback with a candidate that stays active" "$RB/new"
rb_setup; if FIXTURE_STOP_STAYS=1 restore_systemd_units under-recovered-lock 2>/dev/null; then echo "not ok - recovery must refuse a candidate that stays active" >&2; exit 1; fi
rb_refused "recovery with a candidate that stays active" "$RB/new"
rb_setup; FIXTURE_STOP_SWAP=1 rb_explicit; rb_refused "explicit rollback after current changed during the stop" "$RB/other"
rb_setup; if FIXTURE_STOP_SWAP=1 restore_systemd_units under-recovered-lock 2>/dev/null; then echo "not ok - recovery must refuse a current link changed during the stop" >&2; exit 1; fi
rb_refused "recovery after current changed during the stop" "$RB/other"
rb_no_stop() { ! grep -q '^stop resolves' "$FIXTURE_LOG" || { echo "not ok - $1: nothing may be stopped" >&2; exit 1; }; }
rb_setup; FIXTURE_SYNC_SWAP=1 rb_explicit; rb_refused "explicit rollback after current changed at marker sync" "$RB/other"
rb_no_stop "explicit rollback after current changed at marker sync"
rb_setup; if FIXTURE_SYNC_SWAP=1 restore_systemd_units under-recovered-lock 2>/dev/null; then echo "not ok - recovery must refuse a current link changed at marker sync" >&2; exit 1; fi
rb_refused "recovery after current changed at marker sync" "$RB/other"; rb_no_stop "recovery after current changed at marker sync"
# A previous release that does not verify keeps the snapshot and its marker
# (and the active flag), and a later retry restores and verifies it.
rb_setup; : >"$FIXTURE_NOT_READY"
if restore_systemd_units under-recovered-lock 2>/dev/null; then echo "not ok - recovery must fail while the previous release is not ready" >&2; exit 1; fi
[ -f "$RB/snapshot/service-reconcile" ] && [ "$UNIT_SNAPSHOT_ACTIVE" = 1 ] && [ "$(readlink -- "$RB/current")" = "$RB/old" ] ||
  { echo "not ok - unverified recovery must keep the snapshot, marker and old link" >&2; exit 1; }
rm -f -- "$FIXTURE_NOT_READY"; : >"$FIXTURE_LOG"
restore_systemd_units under-recovered-lock || { cat "$FIXTURE_LOG" >&2; echo "not ok - recovery retry must succeed once ready" >&2; exit 1; }
grep -qx "restart resolves $RB/old" "$FIXTURE_LOG" && grep -qx 'readiness previous' "$FIXTURE_LOG" && [ ! -e "$RB/snapshot" ] && [ "$UNIT_SNAPSHOT_ACTIVE" = 0 ] ||
  { echo "not ok - recovery retry must restart, verify and retire the snapshot" >&2; exit 1; }
# A previously inactive service is confirmed inactive, without readiness.
rb_setup active inactive; restore_systemd_units under-recovered-lock || { echo "not ok - recovery to an inactive service must succeed" >&2; exit 1; }
grep -qx "stop resolves $RB/old" "$FIXTURE_LOG" && ! grep -q '^readiness' "$FIXTURE_LOG" && [ ! -e "$RB/snapshot" ] ||
  { cat "$FIXTURE_LOG" >&2; echo "not ok - recovery must confirm the previously inactive state" >&2; exit 1; }
# Normal mode keeps its rollback: no early stop, the link moves before the restart.
rb_setup; WEB_ONLY=0; rb_explicit
! grep -q '^stop resolves' "$FIXTURE_LOG" && grep -qx "restart resolves $RB/old" "$FIXTURE_LOG" ||
  { cat "$FIXTURE_LOG" >&2; echo "not ok - normal explicit rollback must be unchanged" >&2; exit 1; }
rb_setup; WEB_ONLY=0; restore_systemd_units under-recovered-lock || { echo "not ok - normal recovery must succeed" >&2; exit 1; }
! grep -q '^stop resolves' "$FIXTURE_LOG" && grep -qx "restart resolves $RB/old" "$FIXTURE_LOG" ||
  { cat "$FIXTURE_LOG" >&2; echo "not ok - normal recovery must be unchanged" >&2; exit 1; }
echo "ok - web-only rollback and recovery stop the candidate through its own link before restoring the previous release"
echo "1..4"
