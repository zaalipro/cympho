#!/usr/bin/env bash
#
# Deploy Cympho to the target host.
#
#   * Builds a self-contained release (bundled ERTS) natively on the host with
#     deploy/build-native.sh in a transient sandboxed systemd unit. If the
#     host's default Elixir/OTP does not match .tool-versions, the builder
#     downloads the pinned Ubuntu 24.04 x86_64 builds into its scratch directory
#     and checks their SHA256 digests. The release RUNS natively under systemd.
#   * Postgres runs natively under systemd on the host, bound to loopback. The
#     script does not provision it — see the "Verifying Postgres" step for what
#     to create by hand on a fresh host.
#   * nginx (already on 80/443) reverse-proxies cympho.llmotions.com with TLS
#     from Let's Encrypt (certbot --nginx). The site config is a separate
#     sites-available file symlinked into sites-enabled — never edited into the
#     main nginx.conf.
#
# Idempotent and safe to re-run; rolls the release symlink back on failure.
#
# By default it deploys to an existing installation: it builds a new release,
# runs database migrations, activates it and restarts the service. It adds only
# its own source, snapshot and release directories and leaves the service user,
# systemd units, runtime environment files and nginx as they are. --provision
# runs the full bootstrap for a fresh host. --web-only deploys a release
# built with local agents switched off, so the host needs no bubblewrap.
#
# Target host uses SSH key auth and passwordless sudo — no password required.
# Usage:     ./deploy.sh [--run-tests] [--provision | --web-only]

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${SCRIPT_DIR}"

# --- Target / identity -------------------------------------------------------
# The `hostkey` SSH alias (~/.ssh/config) supplies the host name, login and
# port. Only the CYMPHO_-namespaced overrides apply; generic DEPLOY_HOST and
# DEPLOY_USER from the environment are ignored.
DEPLOY_HOST="${CYMPHO_DEPLOY_HOST:-hostkey}"
DEPLOY_USER="${CYMPHO_DEPLOY_USER:-}"
DEPLOY_PORT="${CYMPHO_DEPLOY_PORT:-}"
DEPLOY_TARGET="${DEPLOY_USER:+${DEPLOY_USER}@}${DEPLOY_HOST}"
DEPLOY_HOSTNAME=""
PROVISION=0
# Set only by --web-only, never from the environment.
WEB_ONLY=0
RELEASE_CUTOVER=0

# --- App layout --------------------------------------------------------------
APP_NAME="${CYMPHO_APP_NAME:-cympho}"
APP_USER="${CYMPHO_APP_USER:-cympho}"
DOMAIN="${CYMPHO_DOMAIN:-cympho.llmotions.com}"
APP_PORT="${CYMPHO_APP_PORT:-4000}"
DB_PORT="${CYMPHO_DB_PORT:-5432}"
DB_PORT_EXPLICIT="${CYMPHO_DB_PORT:+1}"
DEPLOY_ROOT="${CYMPHO_DEPLOY_ROOT:-/opt/cympho}"
ENV_FILE="${CYMPHO_ENV_FILE:-/etc/cympho.env}"
SERVICE_NAME="${CYMPHO_SERVICE_NAME:-cympho}"

# TLS certificate contact for certbot's first issuance on this host.
CERTBOT_EMAIL="${CYMPHO_CERTBOT_EMAIL:-admin@llmotions.com}"

SKIP_TESTS="${CYMPHO_SKIP_TESTS:-1}"

SOURCES_DIR="${DEPLOY_ROOT}/sources"
SOURCE_DIR=""
SOURCE_DIR_SAFE=0
RELEASES_DIR="${DEPLOY_ROOT}/releases"
CURRENT_LINK="${DEPLOY_ROOT}/current"
DB_ENV_FILE="${DEPLOY_ROOT}/db.env"
UPLOADS_DIR="${DEPLOY_ROOT}/data/uploads"
IMPORT_SPOOL_DIR="${DEPLOY_ROOT}/data/import-transfers"
LOCAL_READINESS_URL="http://127.0.0.1:${APP_PORT}/api/health"
PUBLIC_READINESS_URL="https://${DOMAIN}/api/health"
BUILD_REVISION="${CYMPHO_BUILD_REVISION:-}"
SOURCE_REVISION=""
DEPLOY_CONTEXT="${CYMPHO_DEPLOY_CONTEXT:-${DEPLOY_CONTEXT:-}}"
DEPLOY_LOCK_PID="${DEPLOY_LOCK_PID:-}"
DEPLOY_LOCK_MONITOR_PID=""
DEPLOY_MAIN_PID="$$"
DEPLOY_ACTIVE_OP_PID=""
DEPLOY_ACTIVE_OP_STARTING=0
DEPLOY_PENDING_SIGNAL=""
DEPLOY_LOCK_OUTPUT="${DEPLOY_LOCK_OUTPUT:-}"
STARTED_DEPLOY_LOCK_PID=""
DEPLOY_SESSION_LOCK="/var/lock/cympho-deploy.lock"
DEPLOY_SESSION_LOCK="${CYMPHO_DEPLOY_SESSION_LOCK:-${DEPLOY_SESSION_LOCK}}"
DEPLOY_OPERATION_LOCK="/var/lock/cympho-deploy-operation.lock"
DEPLOY_OPERATION_LOCK="${CYMPHO_DEPLOY_OPERATION_LOCK:-${DEPLOY_OPERATION_LOCK}}"
DEPLOY_EPOCH_FILE="/var/lock/cympho-deploy.epoch"
DEPLOY_EPOCH_FILE="${CYMPHO_DEPLOY_EPOCH_FILE:-${DEPLOY_EPOCH_FILE}}"
DEPLOY_REMOTE_COMMAND_PREFIX="${CYMPHO_DEPLOY_REMOTE_COMMAND_PREFIX:-}"
DEPLOY_EPOCH="${DEPLOY_EPOCH:-}"
DEPLOY_NONCE=""
UNIT_SNAPSHOT_DIR=""
UNIT_SNAPSHOT_ACTIVE=0
UNIT_SNAPSHOT_CLEANUP_DEBT=0
ENV_SNAPSHOT_DIR=""
ENV_SNAPSHOT_ACTIVE=0
ENV_SNAPSHOT_CLEANUP_DEBT=0
PREVIOUS_RELEASE=""
# Assigned only after a release id exists. The EXIT trap and rollback helpers
# expand this before that point, so an early failure (migrations included)
# must see an empty value rather than abort under `set -u` and misreport
# rollback failure. Do not default this to a guessed release path.
RELEASE_DIR=""

usage() {
  cat <<EOF
Usage: ./deploy.sh [--run-tests] [--provision | --web-only]

  --run-tests   Run 'mix test' locally before deploying (default: skip).
  --provision   Bootstrap a fresh host: service user, directories, runtime
                environment, systemd units, nginx and certbot. Without it the
                deploy requires an existing installation; it runs database
                migrations, switches the release and restarts the service.
  --web-only    Deploy to an existing installation a release whose local
                agents, dispatcher and background agent work are switched off
                at build time. The host needs no bubblewrap. Not with
                --provision.

TLS + routing are handled by the host's nginx; with --provision certbot issues
or renews one cert for ${DOMAIN}. Point DNS here. Production previews are
disabled; only ${DOMAIN} is served.

The target is the SSH alias 'hostkey' (its HostName, User and Port come from
~/.ssh/config; the host key must already be in known_hosts). Generic
DEPLOY_HOST/DEPLOY_USER are ignored. Overrides: CYMPHO_DEPLOY_HOST,
CYMPHO_DEPLOY_USER, CYMPHO_DEPLOY_PORT, CYMPHO_DOMAIN, CYMPHO_DB_PORT (default:
DB_PUBLISH_PORT from ${DB_ENV_FILE}; 5432 with --provision),
CYMPHO_CERTBOT_EMAIL, CYMPHO_SKIP_HOST_CHECK.

This checked-in systemd unit is fixed to app/service 'cympho', user 'cympho',
/opt/cympho, /etc/cympho.env, and port 4000. Overrides for those fixed values
are rejected rather than silently installing an inconsistent unit.
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required command: $1" >&2; exit 1; }
}

valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

valid_hostname() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

valid_absolute_path() {
  [[ "$1" =~ ^/[A-Za-z0-9_./-]+$ ]] &&
    [[ "$1" != "/" && "$1" != *"//"* && "$1" != *"/../"* && "$1" != */.. ]]
}

valid_release_path() {
  [[ "$1" =~ ^/opt/cympho/releases/([0-9]{14}|[0-9]{14}-[0-9a-f]{12}-[0-9a-f]{8})$ ]]
}

new_deploy_epoch() {
  python3 -c 'import secrets; print(secrets.token_hex(16))'
}

if [[ "${CYMPHO_DEPLOY_SOURCE_ONLY:-0}" != "1" ]]; then
  while (($# > 0)); do
    case "$1" in
      --run-tests) SKIP_TESTS=0 ;;
      --skip-tests) SKIP_TESTS=1 ;;
      --provision) PROVISION=1 ;;
      --web-only) WEB_ONLY=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
    shift
  done
  if [[ "${WEB_ONLY}" == "1" && "${PROVISION}" == "1" ]]; then
    echo "--web-only deploys to an existing installation; it cannot be combined with --provision." >&2
    exit 1
  fi

  [[ "${APP_NAME}" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || {
    echo "CYMPHO_APP_NAME must be a safe lowercase release name." >&2; exit 1;
  }
  [[ "${APP_USER}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || {
    echo "CYMPHO_APP_USER must be a safe Unix account name." >&2; exit 1;
  }
  [[ -z "${DEPLOY_USER}" || "${DEPLOY_USER}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || {
    echo "CYMPHO_DEPLOY_USER must be a safe Unix account name." >&2; exit 1;
  }
  [[ "${SERVICE_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]{0,127}$ ]] || {
    echo "CYMPHO_SERVICE_NAME must be a simple systemd service name." >&2; exit 1;
  }
  valid_hostname "${DEPLOY_HOST}" || {
    echo "CYMPHO_DEPLOY_HOST must be a bare hostname or IPv4 address." >&2; exit 1;
  }
  valid_hostname "${DOMAIN}" || {
    echo "CYMPHO_DOMAIN must be a bare hostname." >&2; exit 1;
  }
  [[ -z "${DEPLOY_PORT}" ]] || valid_port "${DEPLOY_PORT}" || { echo "CYMPHO_DEPLOY_PORT must be 1-65535." >&2; exit 1; }
  valid_port "${APP_PORT}" || { echo "CYMPHO_APP_PORT must be 1-65535." >&2; exit 1; }
  valid_port "${DB_PORT}" || { echo "CYMPHO_DB_PORT must be 1-65535." >&2; exit 1; }
  valid_absolute_path "${DEPLOY_ROOT}" || {
    echo "CYMPHO_DEPLOY_ROOT must be a safe absolute path." >&2; exit 1;
  }
  valid_absolute_path "${ENV_FILE}" || {
    echo "CYMPHO_ENV_FILE must be a safe absolute path." >&2; exit 1;
  }
  [[ "${CERTBOT_EMAIL}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || {
    echo "CYMPHO_CERTBOT_EMAIL must be a simple email address." >&2; exit 1;
  }

  if [[ "${APP_NAME}" != "cympho" || "${APP_USER}" != "cympho" ||
        "${SERVICE_NAME}" != "cympho" || "${DEPLOY_ROOT}" != "/opt/cympho" ||
        "${ENV_FILE}" != "/etc/cympho.env" || "${APP_PORT}" != "4000" ]]; then
    echo "This deployment unit requires app/service/user cympho, /opt/cympho, /etc/cympho.env, and port 4000." >&2
    exit 1
  fi
  if [[ "${DEPLOY_USER}" == "${APP_USER}" ]]; then
    echo "CYMPHO_DEPLOY_USER must differ from the untrusted application service user." >&2
    exit 1
  fi

  require_cmd ssh
  require_cmd rsync
  require_cmd curl
  require_cmd git
  require_cmd tar
  require_cmd python3

  SOURCE_REVISION="$(git --no-replace-objects -C "${REPO_DIR}" rev-parse --verify HEAD)"
  if [[ -z "${BUILD_REVISION}" ]]; then BUILD_REVISION="${SOURCE_REVISION}"; fi

  if [[ ! "${BUILD_REVISION}" =~ ^[0-9a-fA-F]{7,64}$ ]]; then
    echo "CYMPHO_BUILD_REVISION must be a 7-64 character hexadecimal revision." >&2
    exit 1
  fi

  if [[ "${BUILD_REVISION}" != "${SOURCE_REVISION}" ]]; then
    echo "Refusing to attest the synced source as ${BUILD_REVISION}: HEAD is ${SOURCE_REVISION}." >&2
    exit 1
  fi

  if ! git --no-replace-objects -C "${REPO_DIR}" diff --quiet -- ||
     ! git --no-replace-objects -C "${REPO_DIR}" diff --cached --quiet -- ||
     [[ -n "$(git --no-replace-objects -C "${REPO_DIR}" ls-files --others --exclude-standard)" ]]; then
    echo "Refusing to deploy while the working tree, index, or untracked build inputs differ from HEAD." >&2
    echo "Commit or remove those changes so the deployed revision matches operator intent." >&2
    exit 1
  fi

  if git --no-replace-objects -C "${REPO_DIR}" ls-files -s |
     awk '$1 == 120000 { found=1 } END { exit(found ? 0 : 1) }'; then
    echo "Refusing to deploy: tracked symlinks are not permitted in deployment source." >&2
    exit 1
  fi
fi

DEPLOY_CONTEXT="${DEPLOY_CONTEXT:-$(mktemp -d "${TMPDIR:-/tmp}/cympho-deploy.XXXXXX")}"
DEPLOY_LOCK_OUTPUT="${DEPLOY_LOCK_OUTPUT:-${DEPLOY_CONTEXT}/deploy-lock.out}"
DEPLOY_EPOCH="${DEPLOY_EPOCH:-$(new_deploy_epoch)}"
DEPLOY_NONCE="${DEPLOY_NONCE:-$(python3 -c 'import secrets; print(secrets.token_hex(4))')}"
SOURCE_DIR="${SOURCES_DIR}/${BUILD_REVISION:0:12}-${DEPLOY_NONCE}"
UNIT_SNAPSHOT_DIR="${DEPLOY_ROOT}/unit-snapshots/${BUILD_REVISION:0:12}-${DEPLOY_NONCE}"
ENV_SNAPSHOT_DIR="${DEPLOY_ROOT}/env-snapshots/${BUILD_REVISION:0:12}-${DEPLOY_NONCE}"
close_deploy_lock_fifo() {
  if { true >&8; } 2>/dev/null; then
    exec 8>&-
  fi
}

reap_active_operation() {
  local op_pid="${DEPLOY_ACTIVE_OP_PID:-}"
  local op_pgid="${DEPLOY_ACTIVE_OP_PGID:-${op_pid}}"
  DEPLOY_ACTIVE_OP_PID=""
  DEPLOY_ACTIVE_OP_PGID=""
  if [[ -n "${op_pid}" || -n "${op_pgid}" ]] && ( { [[ -n "${op_pid}" ]] && kill -0 "${op_pid}" 2>/dev/null; } || { [[ -n "${op_pgid}" ]] && kill -0 -"${op_pgid}" 2>/dev/null; } ); then
    if [[ -n "${op_pgid}" ]]; then
      kill -TERM -"${op_pgid}" 2>/dev/null || true
    fi
    if [[ -n "${op_pid}" ]]; then
      kill -TERM "${op_pid}" 2>/dev/null || true
    fi
    if command -v pgrep >/dev/null 2>&1; then
      local child_pids
      child_pids="$( { [[ -n "${op_pgid}" ]] && pgrep -g "${op_pgid}" 2>/dev/null; } || { [[ -n "${op_pid}" ]] && pgrep -P "${op_pid}" 2>/dev/null; } || true )"
      if [[ -n "${child_pids}" ]]; then
        for cp in ${child_pids}; do
          kill -TERM "${cp}" 2>/dev/null || true
        done
      fi
    fi
    for _ in $(seq 1 20); do
      local still_alive=0
      if [[ -n "${op_pid}" ]] && kill -0 "${op_pid}" 2>/dev/null; then still_alive=1; fi
      if [[ -n "${op_pgid}" ]] && kill -0 -"${op_pgid}" 2>/dev/null; then still_alive=1; fi
      if [[ "${still_alive}" == "0" ]]; then break; fi
      command sleep 0.05
    done
    local needs_kill=0
    if [[ -n "${op_pid}" ]] && kill -0 "${op_pid}" 2>/dev/null; then needs_kill=1; fi
    if [[ -n "${op_pgid}" ]] && kill -0 -"${op_pgid}" 2>/dev/null; then needs_kill=1; fi
    if [[ "${needs_kill}" == "1" ]]; then
      if [[ -n "${op_pgid}" ]]; then
        kill -KILL -"${op_pgid}" 2>/dev/null || true
      fi
      if [[ -n "${op_pid}" ]]; then
        kill -KILL "${op_pid}" 2>/dev/null || true
      fi
      if command -v pgrep >/dev/null 2>&1; then
        local child_pids
        child_pids="$( { [[ -n "${op_pgid}" ]] && pgrep -g "${op_pgid}" 2>/dev/null; } || { [[ -n "${op_pid}" ]] && pgrep -P "${op_pid}" 2>/dev/null; } || true )"
        if [[ -n "${child_pids}" ]]; then
          for cp in ${child_pids}; do
            kill -KILL "${cp}" 2>/dev/null || true
          done
        fi
      fi
      for _ in $(seq 1 20); do
        local still_alive_kill=0
        if [[ -n "${op_pid}" ]] && kill -0 "${op_pid}" 2>/dev/null; then still_alive_kill=1; fi
        if [[ -n "${op_pgid}" ]] && kill -0 -"${op_pgid}" 2>/dev/null; then still_alive_kill=1; fi
        if [[ "${still_alive_kill}" == "0" ]]; then break; fi
        command sleep 0.05
      done
    fi
    if [[ -n "${op_pid}" ]]; then
      wait "${op_pid}" 2>/dev/null || true
    fi
  fi
}

handle_deploy_signal() {
  local sig="${1:-TERM}"
  # run_owned_op is starting a step and has not yet recorded its pid. Let
  # it record the pid; it calls this handler again straight after.
  if [[ "${DEPLOY_ACTIVE_OP_STARTING:-0}" == "1" ]]; then
    DEPLOY_PENDING_SIGNAL="${sig}"
    return 0
  fi
  trap '' HUP INT TERM
  reap_active_operation
  exit 1
}

run_owned_op() {
  if [[ -n "${DEPLOY_ACTIVE_OP_PID}" ]] && ( kill -0 "${DEPLOY_ACTIVE_OP_PID}" 2>/dev/null || { [[ -n "${DEPLOY_ACTIVE_OP_PGID:-}" ]] && kill -0 -"${DEPLOY_ACTIVE_OP_PGID}" 2>/dev/null; } ); then
    "$@"
    return $?
  fi
  set -m
  DEPLOY_ACTIVE_OP_STARTING=1
  "$@" 0<&0 &
  DEPLOY_ACTIVE_OP_PID=$!
  DEPLOY_ACTIVE_OP_PGID=$!
  DEPLOY_ACTIVE_OP_STARTING=0
  set +m
  local status=0
  set +e
  if [[ -n "${DEPLOY_PENDING_SIGNAL}" ]]; then
    handle_deploy_signal "${DEPLOY_PENDING_SIGNAL}"
  fi
  wait "${DEPLOY_ACTIVE_OP_PID}"
  status=$?
  set -e
  DEPLOY_ACTIVE_OP_PID=""
  DEPLOY_ACTIVE_OP_PGID=""
  return "${status}"
}

run_owned_op_capture() {
  local __var_name="$1"
  shift
  local __out_file="${DEPLOY_CONTEXT}/capture.$$.${RANDOM}_${DEPLOY_NONCE}.out"
  local __status=0
  if run_owned_op "$@" > "${__out_file}"; then
    __status=0
  else
    __status=$?
  fi
  if [[ -f "${__out_file}" ]]; then
    printf -v "${__var_name}" '%s' "$(<"${__out_file}")"
    rm -f -- "${__out_file}"
  else
    printf -v "${__var_name}" ''
  fi
  return "${__status}"
}

sleep() {
  run_owned_op command sleep "$@"
}

settle_remote_operation() {
  if [[ "${CYMPHO_DEPLOY_SOURCE_ONLY:-0}" == "1" && "${CYMPHO_DEPLOY_SETTLE_REMOTE:-0}" != "1" ]]; then
    return 0
  fi
  if [[ -n "${DEPLOY_LOCK_PID:-}" ]] && kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null && [[ -n "${DEPLOY_TARGET:-}" ]]; then
    local lock_path="${DEPLOY_OPERATION_LOCK}"
    local settle_body
    settle_body="operation_lock=\"\$1\"
[ ! -L \"\$operation_lock\" ] && [ -f \"\$operation_lock\" ] || { echo \"invalid deploy operation lock for settlement\" >&2; exit 76; }
[ \"\$(stat -c %u -- \"\$operation_lock\")\" = 0 ] || { echo \"deploy operation lock is not root-owned for settlement\" >&2; exit 76; }
exec 9>>\"\$operation_lock\"
flock --exclusive --wait 10 9 || { echo \"timed out waiting to settle deploy operation lock\" >&2; exit 76; }
flock --unlock 9"
    local settle_cmd
    settle_cmd="sudo bash -c $(shell_quote "${settle_body}") cympho-settle $(shell_quote "${lock_path}")"
    if ! run_ssh "${settle_cmd}"; then
      echo "Failed to settle remote operation lock on ${DEPLOY_TARGET}." >&2
      return 1
    fi
  fi
  return 0
}

cleanup_local() {
  local exit_code=$?
  trap '' HUP INT TERM
  # A step started in the background is briefly a forked copy of this script,
  # and a stop signal in that moment can make the copy run this EXIT trap.
  # Only the main script may restore, release the lock or remove the context.
  # BASHPID is used only on bash 4 and later, where bash itself sets it.
  if [[ "${BASH_SUBSHELL}" != "0" ]] ||
     { [[ "${BASH_VERSINFO[0]}" -ge 4 ]] && [[ "${BASHPID:-$$}" != "$$" ]]; }; then
    return 0
  fi
  # This exit already answers any stop signal that run_owned_op held back.
  DEPLOY_PENDING_SIGNAL=""
  set +e

  local unit_restore_failed=0
  local env_restore_failed=0
  local recovery_attempted=0
  local settle_failed=0

  reap_active_operation
  if ! settle_remote_operation; then
    settle_failed=1
  fi

  if [[ -n "${DEPLOY_LOCK_MONITOR_PID}" ]]; then
    kill "${DEPLOY_LOCK_MONITOR_PID}" 2>/dev/null || true
    wait "${DEPLOY_LOCK_MONITOR_PID}" 2>/dev/null || true
    DEPLOY_LOCK_MONITOR_PID=""
  fi
  if [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" || "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]]; then
    if [[ "${settle_failed}" == "1" ]]; then
      echo "CRITICAL: remote operation settlement failed before recovery; preserving deployment evidence." >&2
      [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] && env_restore_failed=1
      [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]] && unit_restore_failed=1
    elif [[ -n "${DEPLOY_LOCK_PID}" ]] && kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
      if [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] && ! restore_runtime_env under-held-lock; then env_restore_failed=1; fi
      if [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" && "${env_restore_failed}" != "1" ]] && ! restore_systemd_units under-held-lock; then unit_restore_failed=1; fi
    else
      recovery_attempted=1
      if ! restore_transaction_after_lock_loss; then
        [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] && env_restore_failed=1
        [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]] && unit_restore_failed=1
      fi
    fi
    if [[ "${env_restore_failed}" == "1" || "${unit_restore_failed}" == "1" ]] &&
       [[ "${recovery_attempted}" == "0" ]] &&
       { [[ -z "${DEPLOY_LOCK_PID}" ]] || ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; } &&
       [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" || "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]]; then
      recovery_attempted=1
      env_restore_failed=0
      unit_restore_failed=0
      if ! restore_transaction_after_lock_loss; then
        [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] && env_restore_failed=1
        [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]] && unit_restore_failed=1
      fi
    fi
    if [[ "${env_restore_failed}" == "1" || "${unit_restore_failed}" == "1" ]]; then
      echo "CRITICAL: failed to restore deployment transaction; preserving deployment evidence." >&2
    fi
  fi
  if [[ -n "${DEPLOY_LOCK_PID}" ]]; then
    if kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
      if [[ "${SOURCE_DIR_SAFE}" == "1" &&
            "${unit_restore_failed}" != "1" && "${env_restore_failed}" != "1" &&
            "${UNIT_SNAPSHOT_CLEANUP_DEBT}" != "1" && "${ENV_SNAPSHOT_CLEANUP_DEBT}" != "1" &&
            "${settle_failed}" != "1" ]]; then
        cleanup_remote_source_dir >/dev/null 2>&1 || true
      fi
    fi
    close_deploy_lock_fifo
    kill "${DEPLOY_LOCK_PID}" 2>/dev/null || true
    wait "${DEPLOY_LOCK_PID}" 2>/dev/null || true
    DEPLOY_LOCK_PID=""
  fi
  close_deploy_lock_fifo
  rm -rf -- "${DEPLOY_CONTEXT}"

  if [[ "${exit_code}" != "0" ]]; then
    exit "${exit_code}"
  fi
  if [[ "${settle_failed}" == "1" || "${env_restore_failed}" == "1" || "${unit_restore_failed}" == "1" ]]; then
    echo "CRITICAL: settlement or recovery failure during cleanup; failing deployment." >&2
    exit 1
  fi
}
init_deploy_traps() {
  trap cleanup_local EXIT
  trap 'handle_deploy_signal HUP' HUP
  trap 'handle_deploy_signal INT' INT
  trap 'handle_deploy_signal TERM' TERM
}

# One option set for ssh and rsync: known host keys only (from the user's
# known_hosts), no forwarding, a fresh connection, and the alias port unless
# CYMPHO_DEPLOY_PORT overrides it.
SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=yes
  -o UpdateHostKeys=no
  -o ForwardAgent=no
  -o ForwardX11=no
  -o ClearAllForwardings=yes
  -o ControlMaster=no
  -o ControlPath=none
  -o ConnectTimeout=20
  -o ServerAliveInterval=15
  -o ServerAliveCountMax=3
)
if [[ -n "${DEPLOY_PORT}" ]]; then SSH_OPTS+=(-p "${DEPLOY_PORT}"); fi
RSYNC_RSH="ssh ${SSH_OPTS[*]}"

if [[ "${CYMPHO_DEPLOY_SOURCE_ONLY:-0}" != "1" ]]; then
  init_deploy_traps
  # Only the reviewed build inputs go into source/, which is the only directory
  # synced; the lock output and scratch files stay outside it.
  # The private context stays 0700; only the source synced to the host is
  # pinned to 022 so the service's build user can read it whatever the
  # operator's umask.
  (
    umask 022
    mkdir "${DEPLOY_CONTEXT}/source"
    git --no-replace-objects -C "${REPO_DIR}" archive --format=tar "${SOURCE_REVISION}^{commit}" -- \
      .tool-versions mix.exs mix.lock assets bin config deploy lib priv |
      tar -xf - -C "${DEPLOY_CONTEXT}/source"
  )
  if find "${DEPLOY_CONTEXT}" -xdev -type l -print -quit | grep -q .; then
    echo "Refusing to deploy: symlinks are not permitted in the extracted source archive." >&2
    exit 1
  fi

  # Resolve the effective login and host name from the SSH configuration
  # without connecting, and refuse an unsafe or mismatched login.
  ssh_config="$(ssh -G "${SSH_OPTS[@]}" "${DEPLOY_TARGET}")" || {
    echo "Could not resolve the SSH configuration for ${DEPLOY_TARGET}." >&2; exit 1;
  }
  resolved_user="$(printf '%s\n' "${ssh_config}" | awk '$1 == "user" { sub(/^user /, ""); print; exit }')"
  DEPLOY_HOSTNAME="$(printf '%s\n' "${ssh_config}" | awk '$1 == "hostname" { sub(/^hostname /, ""); print; exit }')"
  if [[ ! "${resolved_user}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ||
        "${resolved_user}" == root || "${resolved_user}" == "${APP_USER}" ]]; then
    echo "The SSH login for ${DEPLOY_TARGET} must be a safe non-root account other than ${APP_USER}." >&2
    exit 1
  fi
  if [[ -n "${DEPLOY_USER}" && "${DEPLOY_USER}" != "${resolved_user}" ]]; then
    echo "CYMPHO_DEPLOY_USER does not match the SSH login for ${DEPLOY_TARGET}." >&2
    exit 1
  fi
  DEPLOY_USER="${resolved_user}"
  valid_hostname "${DEPLOY_HOSTNAME}" || {
    echo "The SSH host name for ${DEPLOY_TARGET} must be a bare hostname or IPv4 address." >&2; exit 1;
  }

  # Safety guard: the domain must point at the deploy host. If it doesn't, we're
  # almost certainly aimed at the wrong machine — abort. Best-effort (needs dig).
  if [[ "${CYMPHO_SKIP_HOST_CHECK:-0}" != "1" ]] && command -v dig >/dev/null 2>&1; then
    domain_ip="$(dig +short "${DOMAIN}" A | tail -1)"
    host_ip="$(dig +short "${DEPLOY_HOSTNAME}" A | tail -1)"
    [[ -z "${host_ip}" ]] && host_ip="${DEPLOY_HOSTNAME}"  # the host name is already an IP
    if [[ -n "${domain_ip}" && "${domain_ip}" != "${host_ip}" ]]; then
      echo "Refusing to deploy: ${DOMAIN} resolves to ${domain_ip}, but deploy host" >&2
      echo "${DEPLOY_TARGET} is ${host_ip}. Wrong target? Set CYMPHO_SKIP_HOST_CHECK=1 to override." >&2
      exit 1
    fi
  fi
fi

run_ssh() {
  require_deploy_lock
  if [[ -n "${DEPLOY_REMOTE_COMMAND_PREFIX:-}" ]]; then
    run_owned_op ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "${DEPLOY_REMOTE_COMMAND_PREFIX}$*"
  else
    run_owned_op ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "$@"
  fi
}

run_ssh_capture() {
  local __var_name="$1"
  shift
  require_deploy_lock
  if [[ -n "${DEPLOY_REMOTE_COMMAND_PREFIX:-}" ]]; then
    run_owned_op_capture "${__var_name}" ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "${DEPLOY_REMOTE_COMMAND_PREFIX}$*"
  else
    run_owned_op_capture "${__var_name}" ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "$@"
  fi
}

shell_quote() {
  local quoted="" rest="${1-}" prefix
  while [[ "${rest}" == *"'"* ]]; do
    prefix="${rest%%\'*}"
    quoted+="${prefix}'\"'\"'"
    rest="${rest#*\'}"
  done
  printf "'%s%s'" "${quoted}" "${rest}"
}

# Render a remote command that holds the permanent operation-lock inode for
# its entire body and validates this deploy's root-published epoch after the
# lock is acquired. The command itself still runs as the SSH deploy user.
operation_fence_command() {
  (($# > 0)) || { echo "remote command required" >&2; return 1; }
  local fence_body command remote_command_arg quoted_args=""

  for remote_command_arg in "$@"; do
    quoted_args+=" $(shell_quote "${remote_command_arg}")"
  done

  fence_body="set -euo pipefail
operation_lock=$(shell_quote "${DEPLOY_OPERATION_LOCK}")
epoch_file=$(shell_quote "${DEPLOY_EPOCH_FILE}")
expected_epoch=$(shell_quote "${DEPLOY_EPOCH}")
[ ! -L \"\$operation_lock\" ] && [ -f \"\$operation_lock\" ] || { echo \"invalid deploy operation lock\" >&2; exit 76; }
[ \"\$(stat -c %u -- \"\$operation_lock\")\" = 0 ] || { echo \"deploy operation lock is not root-owned\" >&2; exit 76; }
exec 9>>\"\$operation_lock\"
flock --exclusive --wait 60 9 || { echo \"timed out waiting for deploy operation lock\" >&2; exit 76; }
[ ! -L \"\$epoch_file\" ] && [ -f \"\$epoch_file\" ] || { echo \"invalid deploy epoch file\" >&2; exit 76; }
[ \"\$(stat -c %u -- \"\$epoch_file\")\" = 0 ] || { echo \"deploy epoch file is not root-owned\" >&2; exit 76; }
actual_epoch=\$(cat -- \"\$epoch_file\")
[ \"\$actual_epoch\" = \"\$expected_epoch\" ] || { echo \"stale deploy epoch; refusing remote mutation\" >&2; exit 76; }

child_pid=\"\"
child_pgid=\"\"
watcher_pid=\"\"
cleanup_remote_op() {
  trap '' HUP INT TERM EXIT
  if [ -n \"\${watcher_pid:-}\" ]; then
    kill \"\${watcher_pid}\" 2>/dev/null || true
    wait \"\${watcher_pid}\" 2>/dev/null || true
    watcher_pid=\"\"
  fi
  local c_pid=\"\${child_pid:-}\"
  local c_pgid=\"\${child_pgid:-\${c_pid}}\"
  child_pid=\"\"
  child_pgid=\"\"
  if [ -n \"\${c_pid}\" ] || [ -n \"\${c_pgid}\" ]; then
    local is_alive=0
    if [ -n \"\${c_pid}\" ] && kill -0 \"\${c_pid}\" 2>/dev/null; then is_alive=1; fi
    if [ -n \"\${c_pgid}\" ] && kill -0 -- -\"\${c_pgid}\" 2>/dev/null; then is_alive=1; fi
    if [ \"\${is_alive}\" = 1 ]; then
      if [ -n \"\${c_pgid}\" ]; then
        kill -TERM -- -\"\${c_pgid}\" 2>/dev/null || true
      fi
      if [ -n \"\${c_pid}\" ]; then
        kill -TERM \"\${c_pid}\" 2>/dev/null || true
      fi
      if command -v pgrep >/dev/null 2>&1; then
        local cpids
        cpids=\"\$( { [ -n \"\${c_pgid}\" ] && pgrep -g \"\${c_pgid}\" 2>/dev/null; } || { [ -n \"\${c_pid}\" ] && pgrep -P \"\${c_pid}\" 2>/dev/null; } || true )\"
        if [ -n \"\${cpids}\" ]; then
          for cp in \${cpids}; do
            kill -TERM \"\${cp}\" 2>/dev/null || true
          done
        fi
      fi
      for _ in \$(seq 1 20); do
        local alive=0
        if [ -n \"\${c_pid}\" ] && kill -0 \"\${c_pid}\" 2>/dev/null; then alive=1; fi
        if [ -n \"\${c_pgid}\" ] && kill -0 -- -\"\${c_pgid}\" 2>/dev/null; then alive=1; fi
        if [ \"\${alive}\" = 0 ]; then break; fi
        command sleep 0.05
      done
      local needs_kill=0
      if [ -n \"\${c_pid}\" ] && kill -0 \"\${c_pid}\" 2>/dev/null; then needs_kill=1; fi
      if [ -n \"\${c_pgid}\" ] && kill -0 -- -\"\${c_pgid}\" 2>/dev/null; then needs_kill=1; fi
      if [ \"\${needs_kill}\" = 1 ]; then
        if [ -n \"\${c_pgid}\" ]; then
          kill -KILL -- -\"\${c_pgid}\" 2>/dev/null || true
        fi
        if [ -n \"\${c_pid}\" ]; then
          kill -KILL \"\${c_pid}\" 2>/dev/null || true
        fi
        if command -v pgrep >/dev/null 2>&1; then
          local cpids
          cpids=\"\$( { [ -n \"\${c_pgid}\" ] && pgrep -g \"\${c_pgid}\" 2>/dev/null; } || { [ -n \"\${c_pid}\" ] && pgrep -P \"\${c_pid}\" 2>/dev/null; } || true )\"
          if [ -n \"\${cpids}\" ]; then
            for cp in \${cpids}; do
              kill -KILL \"\${cp}\" 2>/dev/null || true
            done
          fi
        fi
        for _ in \$(seq 1 20); do
          local alive=0
          if [ -n \"\${c_pid}\" ] && kill -0 \"\${c_pid}\" 2>/dev/null; then alive=1; fi
          if [ -n \"\${c_pgid}\" ] && kill -0 -- -\"\${c_pgid}\" 2>/dev/null; then alive=1; fi
          if [ \"\${alive}\" = 0 ]; then break; fi
          command sleep 0.05
        done
      fi
      if [ -n \"\${c_pid}\" ]; then
        wait \"\${c_pid}\" 2>/dev/null || true
      fi
    fi
  fi
}
trap 'cleanup_remote_op; exit 1' HUP INT TERM
trap 'cleanup_remote_op' EXIT

ppid=\$PPID
(
  while kill -0 \"\$ppid\" 2>/dev/null && [ \"\$(ps -o ppid= -p \"\$\$\" 2>/dev/null | tr -d ' ')\" = \"\$ppid\" ]; do
    command sleep 0.1
  done
  kill -HUP \"\$\$\" 2>/dev/null || true
) &
watcher_pid=\$!

# Do not exec the deploy-user child: sudo may close inherited descriptors,
# while this root wrapper must retain FD 9 until the entire body exits.
set -m
sudo -u $(shell_quote "${DEPLOY_USER}") -- \"\$@\" 0<&0 &
child_pid=\$!
child_pgid=\$!
set +m
status=0
set +e
wait \"\${child_pid}\"
status=\$?
set -e
cleanup_remote_op
exit \"\${status}\""
  command="${DEPLOY_REMOTE_COMMAND_PREFIX:-}sudo bash -c $(shell_quote "${fence_body}") cympho-deploy-operation${quoted_args}"
  printf '%s\n' "${command}"
}

run_fenced_ssh() {
  local command
  require_deploy_lock
  command="$(operation_fence_command bash -s)"
  run_owned_op ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "${command}"
}

run_fenced_ssh_nonfatal() {
  local command
  if [[ -z "${DEPLOY_LOCK_PID}" ]] || ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
    echo "Remote deploy admission holder exited during cleanup." >&2
    return 1
  fi
  command="$(operation_fence_command bash -s)"
  run_owned_op ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "${command}"
}

require_deploy_lock() {
  if [[ -n "${DEPLOY_LOCK_PID}" ]] && ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
    echo "Remote deploy lock holder exited; refusing to continue unlocked." >&2
    exit 1
  fi
}

# Run a bash script on the host with `set -euo pipefail`. The deploy user has
# passwordless sudo, so `_sudo` is plain sudo (kept as a helper so the remote
# script bodies stay unchanged).
run_remote_script() {
  local body
  body="$(cat)"
  local script_file="${DEPLOY_CONTEXT}/remote-script.$$.${RANDOM}.tmp"
  {
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' '_sudo() { sudo "$@"; }'
    printf '%s\n' "${body}"
  } > "${script_file}"
  local status=0
  run_fenced_ssh < "${script_file}" || status=$?
  rm -f -- "${script_file}"
  return "${status}"
}

run_remote_script_nonfatal() {
  local body
  body="$(cat)"
  local script_file="${DEPLOY_CONTEXT}/remote-script-nonfatal.$$.${RANDOM}.tmp"
  {
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' '_sudo() { sudo "$@"; }'
    printf '%s\n' "${body}"
  } > "${script_file}"
  local status=0
  run_fenced_ssh_nonfatal < "${script_file}" || status=$?
  rm -f -- "${script_file}"
  return "${status}"
}

run_remote_script_capture() {
  local __var_name="$1"
  shift
  local body
  body="$(cat)"
  local script_file="${DEPLOY_CONTEXT}/remote-script-capture.$$.${RANDOM}.tmp"
  {
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' '_sudo() { sudo "$@"; }'
    printf '%s\n' "${body}"
  } > "${script_file}"
  local status=0
  local command
  require_deploy_lock
  command="$(operation_fence_command bash -s)"
  if run_owned_op_capture "${__var_name}" ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" "${command}" < "${script_file}"; then
    status=0
  else
    status=$?
  fi
  rm -f -- "${script_file}"
  return "${status}"
}

validate_managed_paths() {
  run_remote_script <<EOF
validate_managed_directory_path() {
  local path label nearest parent canonical
  path="\$1"; label="\$2"
  if _sudo test -L "\$path" || { _sudo test -e "\$path" && ! _sudo test -d "\$path"; }; then
    echo "\$label is not a canonical directory: \$path" >&2
    return 1
  fi
  nearest="\$path"
  while ! _sudo test -e "\$nearest"; do
    parent=\$(dirname -- "\$nearest")
    [ "\$parent" != "\$nearest" ] || break
    nearest="\$parent"
  done
  _sudo test -d "\$nearest"
  canonical=\$(_sudo readlink -f -- "\$nearest")
  [ "\$canonical" = "\$nearest" ] || {
    echo "\$label has a symlinked ancestor: \$nearest" >&2
    return 1
  }
  if _sudo test -e "\$path"; then
    canonical=\$(_sudo readlink -f -- "\$path")
    [ "\$canonical" = "\$path" ] || {
      echo "\$label is not canonical: \$path" >&2
      return 1
    }
  fi
}

validate_root_owned_ancestor_chain() {
  local path label nearest parent component owner unsafe
  path="\$1"; label="\$2"
  nearest="\$path"
  while ! _sudo test -e "\$nearest"; do
    parent=\$(dirname -- "\$nearest")
    [ "\$parent" != "\$nearest" ] || break
    nearest="\$parent"
  done
  component="\$nearest"
  while :; do
    _sudo test ! -L "\$component"
    _sudo test -d "\$component"
    owner=\$(_sudo stat -c %u -- "\$component")
    unsafe=\$(_sudo find "\$component" -maxdepth 0 \\( ! -user root -o -perm /022 \\) -print -quit)
    if [ "\$owner" != 0 ] || [ -n "\$unsafe" ]; then
      echo "\$label has a non-root-owned or writable privileged ancestor: \$component" >&2
      return 1
    fi
    [ "\$component" != / ] || break
    component=\$(dirname -- "\$component")
  done
}

validate_managed_file_path() {
  local path label parent
  path="\$1"; label="\$2"; parent=\$(dirname -- "\$path")
  validate_managed_directory_path "\$parent" "\$label parent"
  if _sudo test -L "\$path" || { _sudo test -e "\$path" && ! _sudo test -f "\$path"; }; then
    echo "\$label is not a regular non-symlink file: \$path" >&2
    return 1
  fi
}

validate_managed_directory_path '${DEPLOY_ROOT}' DEPLOY_ROOT
validate_managed_directory_path '${SOURCES_DIR}' sources
validate_managed_directory_path '${SOURCE_DIR}' source
validate_managed_directory_path '${RELEASES_DIR}' releases
validate_managed_directory_path '${DEPLOY_ROOT}/data' data
validate_managed_directory_path '${UPLOADS_DIR}' uploads
validate_managed_directory_path '${IMPORT_SPOOL_DIR}' import-spool
validate_managed_directory_path '${DEPLOY_ROOT}/claude-home' claude-home
validate_managed_directory_path '${DEPLOY_ROOT}/bin' bin
validate_managed_directory_path '${DEPLOY_ROOT}/env-snapshots' env-snapshots
validate_managed_directory_path '${DEPLOY_ROOT}/unit-snapshots' unit-snapshots
validate_managed_file_path '${ENV_FILE}' runtime-env
validate_managed_file_path '${DB_ENV_FILE}' database-env
validate_root_owned_ancestor_chain '${DEPLOY_ROOT}' DEPLOY_ROOT
validate_root_owned_ancestor_chain '${SOURCES_DIR}' sources
validate_root_owned_ancestor_chain '${SOURCES_DIR}' source-parent
validate_root_owned_ancestor_chain '${RELEASES_DIR}' releases
validate_root_owned_ancestor_chain '${DEPLOY_ROOT}/data' data-parent
validate_root_owned_ancestor_chain '${DEPLOY_ROOT}/bin' bin
validate_root_owned_ancestor_chain '${DEPLOY_ROOT}/env-snapshots' env-snapshots
validate_root_owned_ancestor_chain '${DEPLOY_ROOT}/unit-snapshots' unit-snapshots
validate_root_owned_ancestor_chain "\$(dirname -- '${ENV_FILE}')" runtime-env-parent
validate_root_owned_ancestor_chain "\$(dirname -- '${DB_ENV_FILE}')" database-env-parent
EOF
}

validate_deploy_service_account() {
  run_remote_script <<EOF
if ! id -u ${APP_USER} >/dev/null 2>&1; then
  [ '${PROVISION}' = 1 ] || {
    echo "Account ${APP_USER} does not exist; use --provision for a fresh host." >&2
    exit 1
  }
  _sudo useradd --system --create-home --shell /usr/sbin/nologin --user-group ${APP_USER}
fi
uid=\$(id -u ${APP_USER})
gid=\$(id -g ${APP_USER})
deploy_uid=\$(id -u ${DEPLOY_USER})
group_entry=\$(getent group ${APP_USER})
group_gid=\$(printf '%s\n' "\$group_entry" | awk -F: 'NF >= 3 { print \$3; exit }')
group_members=\$(printf '%s\n' "\$group_entry" | awk -F: 'NF >= 4 { print \$4; exit }')
[ "\$uid" != 0 ] && [ "\$gid" != 0 ] || {
  echo "Application service account must have nonzero UID and GID." >&2
  exit 1
}
[ "\$uid" != "\$deploy_uid" ] || {
  echo "Application service account UID must differ from the deploy operator UID." >&2
  exit 1
}
[ "\$group_gid" = "\$gid" ] || {
  echo "Application service account must use its dedicated primary group." >&2
  exit 1
}
[ -z "\$group_members" ] || {
  echo "Application service group must not have named members." >&2
  exit 1
}
passwd_entries=\$(getent passwd) || {
  echo "Could not verify application service group membership." >&2
  exit 1
}
group_alias=\$(getent group 2>/dev/null || true)
group_alias=\$(printf '%s\n' "\$group_alias" | awk -F: \\
  -v gid="\$group_gid" -v service_group="${APP_USER}" \\
  '\$3 == gid && \$1 != service_group { print \$1; exit }')
[ -z "\$group_alias" ] || {
  echo "Application service group GID must not have another group alias." >&2
  exit 1
}
shared_uid_account=\$(printf '%s\n' "\$passwd_entries" | awk -F: \\
  -v uid="\$uid" -v service_user="${APP_USER}" \\
  '\$3 == uid && \$1 != service_user { print \$1; exit }')
[ -z "\$shared_uid_account" ] || {
  echo "Application service account UID must not be shared by another username." >&2
  exit 1
}
shared_primary_account=\$(printf '%s\n' "\$passwd_entries" | awk -F: \
  -v gid="\$group_gid" -v service_user="${APP_USER}" \
  '\$4 == gid && \$1 != service_user { print \$1; exit }')
[ -z "\$shared_primary_account" ] || {
  echo "Application service group must not be shared by another account." >&2
  exit 1
}
groups=\$(id -G ${APP_USER})
for group_id in \$groups; do
  [ "\$group_id" = "\$gid" ] || {
    echo "Application service account must not have supplementary groups." >&2
    exit 1
  }
done
EOF
}

cleanup_remote_source_dir() {
  run_remote_script_nonfatal <<EOF
source=${SOURCE_DIR}
parent=${SOURCES_DIR}
base=\${source##*/}
[ "\$(_sudo readlink -f -- "\$parent")" = "\$parent" ]
[ "\$(_sudo readlink -f -- "\$source")" = "\$source" ]
case "\$source" in "\$parent"/*) ;; *) exit 1 ;; esac
[[ "\$base" =~ ^${BUILD_REVISION:0:12}-[0-9a-f]{8}\$ ]]
_sudo rm -rf -- "\$source"
EOF
}

# The long-lived SSH process normally owns the deploy flock. If that process
# dies, EXIT cleanup gets one bounded chance to reacquire the same remote lock
# and restore the unit snapshot. The current-link CAS prevents an old cleanup
# from overwriting a newer deploy that acquired the lock first.
run_remote_script_with_current_link_cas() {
  local body
  body="$(cat)"
  local script_file="${DEPLOY_CONTEXT}/remote-script-cas.$$.${RANDOM}.tmp"
  # The old run_ssh_nonfatal path is intentionally replaced by this
  # operation-fenced equivalent; it still returns admission loss to recovery.
  {
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' '_sudo() { sudo "$@"; }'
    cat <<EOF
previous_release='${PREVIOUS_RELEASE}'
deploy_release='${RELEASE_DIR}'
if [ -L '${CURRENT_LINK}' ]; then
  observed_current="\$(readlink -- '${CURRENT_LINK}')"
elif [ -e '${CURRENT_LINK}' ]; then
  echo "current release changed before cleanup recovery" >&2
  exit 76
else
  observed_current=""
fi
if [ "\$observed_current" != "\$previous_release" ] &&
   { [ -z "\$deploy_release" ] || [ "\$observed_current" != "\$deploy_release" ]; }; then
  echo "current release changed before cleanup recovery" >&2
  exit 76
fi
EOF
    printf '%s\n' "${body}"
  } > "${script_file}"
  local status=0
  run_fenced_ssh_nonfatal < "${script_file}" || status=$?
  rm -f -- "${script_file}"
  return "${status}"
}

atomic_current_link() {
  local expected_target="$1"
  local new_target="$2"
  local link_tmp="${CURRENT_LINK}.cympho-${DEPLOY_NONCE}.tmp"

  run_remote_script <<EOF
observed=\$(if [ -L '${CURRENT_LINK}' ]; then readlink -- '${CURRENT_LINK}'; elif [ -e '${CURRENT_LINK}' ]; then printf INVALID; fi)
[ "\$observed" = '${expected_target}' ]
_sudo test ! -e '${link_tmp}'
_sudo test ! -L '${link_tmp}'
_sudo ln -s '${new_target}' '${link_tmp}'
_sudo mv -fT -- '${link_tmp}' '${CURRENT_LINK}'
EOF
}

snapshot_runtime_env() {
  run_remote_script <<EOF
snapshot=${ENV_SNAPSHOT_DIR}
snapshot_parent=${DEPLOY_ROOT}/env-snapshots
if [ -n '${PREVIOUS_RELEASE}' ] &&
   { _sudo test -L '${ENV_FILE}' || ! _sudo test -f '${ENV_FILE}'; }; then
  echo "Refusing to regenerate secrets when a current release exists." >&2
  exit 1
fi
for path in '${ENV_FILE}' '${DB_ENV_FILE}'; do
  if _sudo test -L "\$path"; then
    echo "Refusing a symlinked runtime environment file \$path." >&2
    exit 1
  elif _sudo test -e "\$path" && ! _sudo test -f "\$path"; then
    echo "Runtime environment path is not a regular file: \$path." >&2
    exit 1
  fi
done
if _sudo test -L "\$snapshot_parent"; then
  echo "Refusing a symlinked runtime-environment snapshot directory." >&2
  exit 1
fi
_sudo install -d -m 0700 -o root -g root "\$snapshot_parent"
[ "\$(_sudo readlink -f -- "\$snapshot_parent")" = "\$snapshot_parent" ] || {
  echo "Runtime-environment snapshot directory is not canonical." >&2
  exit 1
}
if _sudo test -e "\$snapshot" || _sudo test -L "\$snapshot"; then
  echo "Refusing to reuse an existing runtime-environment snapshot." >&2
  exit 1
fi
_sudo install -d -m 0700 -o root -g root "\$snapshot"
snapshot_complete=0
cleanup_incomplete_snapshot() {
  if [ "\$snapshot_complete" != 1 ]; then _sudo rm -rf -- "\$snapshot"; fi
}
trap cleanup_incomplete_snapshot EXIT
snapshot_file() {
  path="\$1"; key="\$2"
  if _sudo test -L "\$path"; then
    echo "Refusing a symlinked runtime environment file \$path." >&2
    return 1
  elif _sudo test -e "\$path"; then
    _sudo test -f "\$path" || return 1
    _sudo install -m 0600 -o root -g root "\$path" "\$snapshot/\$key"
    _sudo touch "\$snapshot/\$key.present"
    _sudo stat -c '%a %u %g' -- "\$path" | _sudo tee "\$snapshot/\$key.meta" >/dev/null
  fi
}
snapshot_file '${ENV_FILE}' env-file
snapshot_file '${DB_ENV_FILE}' db-env-file
snapshot_complete=1
trap - EXIT
EOF
  ENV_SNAPSHOT_ACTIVE=1
}

restore_runtime_env() {
  local recovery_mode="${1:-}"
  local remote_runner=run_remote_script

  [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] || return 0
  if [[ "${recovery_mode}" == "under-recovered-lock" || "${recovery_mode}" == "under-held-lock" ]]; then
    if [[ -n "${DEPLOY_LOCK_PID}" ]] && kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
      remote_runner=run_remote_script_with_current_link_cas
    else
      echo "Recovered deploy lock was lost during environment restoration." >&2
      return 1
    fi
  elif [[ -z "${DEPLOY_LOCK_PID}" ]] || ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
    echo "Cannot restore runtime environment after the remote deploy lock was lost." >&2
    return 1
  fi

  if "${remote_runner}" <<EOF
snapshot=${ENV_SNAPSHOT_DIR}
_sudo test ! -L "\$snapshot"
_sudo test -d "\$snapshot"
if ! _sudo test -f "\$snapshot/complete"; then
  # Candidate bytes are recorded before either live file is replaced.
  _sudo rm -rf -- "\$snapshot"
  exit 0
fi
restore_file() {
  path="\$1"; key="\$2"
  prior="\$snapshot/\$key"
  after="\$snapshot/\$key.after"
  marker="\$snapshot/\$key.present"
  published="\$snapshot/\$key.published"
  if ! _sudo test ! -L "\$published"; then
    echo "Refusing symlinked runtime environment publication marker \$published." >&2
    return 1
  fi
  if ! _sudo test -f "\$published"; then
    if _sudo test -f "\$marker"; then
      matches_file_state "\$path" "\$prior" "\$snapshot/\$key.meta" || {
        echo "Refusing to restore runtime environment file \$path without publication evidence." >&2
        return 1
      }
    else
      _sudo test ! -e "\$path" && _sudo test ! -L "\$path" || {
        echo "Refusing to restore externally created runtime environment file \$path without publication evidence." >&2
        return 1
      }
    fi
    return 0
  fi
  if _sudo test -f "\$marker"; then
    matches_file_state "\$path" "\$prior" "\$snapshot/\$key.meta" ||
      matches_file_state "\$path" "\$after" "\$snapshot/\$key.after.meta" || {
      echo "Refusing to overwrite externally changed runtime environment file \$path." >&2
      return 1
    }
    meta=\$(_sudo cat "\$snapshot/\$key.meta")
    read -r mode uid gid <<<"\$meta"
    tmp="\$path.cympho-env-rollback-${DEPLOY_NONCE}.tmp"
    _sudo test ! -e "\$tmp"
    _sudo test ! -L "\$tmp"
    _sudo install -m "\$mode" -o "\$uid" -g "\$gid" "\$prior" "\$tmp"
    _sudo mv -fT -- "\$tmp" "\$path"
  elif _sudo test -f "\$snapshot/\$key.after-absent"; then
    _sudo test ! -e "\$path" && _sudo test ! -L "\$path" || {
      echo "Refusing to overwrite externally created runtime environment file \$path." >&2
      return 1
    }
  elif _sudo test -e "\$path" || _sudo test -L "\$path"; then
    matches_file_state "\$path" "\$after" "\$snapshot/\$key.after.meta" || {
      echo "Refusing to remove externally changed runtime environment file \$path." >&2
      return 1
    }
    _sudo rm -f -- "\$path"
  fi
}
matches_file_state() {
  local path expected expected_meta_file live_meta expected_meta
  path="\$1"; expected="\$2"; expected_meta_file="\$3"
  _sudo test ! -L "\$path" && _sudo test -f "\$path" || return 1
  _sudo test ! -L "\$expected" && _sudo test -f "\$expected" || return 1
  _sudo test ! -L "\$expected_meta_file" && _sudo test -f "\$expected_meta_file" || return 1
  _sudo cmp -s "\$path" "\$expected" || return 1
  live_meta=\$(_sudo stat -c '%a %u %g' -- "\$path")
  expected_meta=\$(_sudo cat "\$expected_meta_file")
  [ "\$live_meta" = "\$expected_meta" ]
}
validate_file() {
  path="\$1"; key="\$2"
  prior="\$snapshot/\$key"
  after="\$snapshot/\$key.after"
  marker="\$snapshot/\$key.present"
  published="\$snapshot/\$key.published"
  _sudo test ! -L "\$published" || {
    echo "Refusing symlinked runtime environment publication marker \$published." >&2
    return 1
  }
  if ! _sudo test -f "\$published"; then
    if _sudo test -f "\$marker"; then
      matches_file_state "\$path" "\$prior" "\$snapshot/\$key.meta" || return 1
    else
      _sudo test ! -e "\$path" && _sudo test ! -L "\$path" || return 1
    fi
    return 0
  fi
  if _sudo test -f "\$marker"; then
    matches_file_state "\$path" "\$prior" "\$snapshot/\$key.meta" ||
      matches_file_state "\$path" "\$after" "\$snapshot/\$key.after.meta" || {
      echo "Refusing to overwrite externally changed runtime environment file \$path." >&2
      return 1
    }
  elif _sudo test -f "\$snapshot/\$key.after-absent"; then
    _sudo test ! -e "\$path" && _sudo test ! -L "\$path" || {
      echo "Refusing to remove externally changed runtime environment file \$path." >&2
      return 1
    }
  elif _sudo test -f "\$after"; then
    if _sudo test -e "\$path" || _sudo test -L "\$path"; then
      matches_file_state "\$path" "\$after" "\$snapshot/\$key.after.meta" || {
        echo "Refusing to remove externally changed runtime environment file \$path." >&2
        return 1
      }
    fi
  fi
}
validate_file '${ENV_FILE}' env-file
validate_file '${DB_ENV_FILE}' db-env-file
restore_file '${ENV_FILE}' env-file
restore_file '${DB_ENV_FILE}' db-env-file
_sudo rm -rf -- "\$snapshot"
EOF
  then
    ENV_SNAPSHOT_ACTIVE=0
    return 0
  fi
  ENV_SNAPSHOT_CLEANUP_DEBT=1
  return 1
}

commit_runtime_env() {
  local force="${1:-}"
  [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" || "${force}" == force ]] || return 0
  ENV_SNAPSHOT_ACTIVE=0
  if ! run_remote_script_nonfatal <<EOF
_sudo rm -rf -- '${ENV_SNAPSHOT_DIR}'
EOF
  then
    ENV_SNAPSHOT_CLEANUP_DEBT=1
    echo "WARNING: deployment committed but runtime-environment snapshot cleanup failed." >&2
  fi
}

snapshot_systemd_units() {
  run_remote_script <<EOF
snapshot=${UNIT_SNAPSHOT_DIR}
snapshot_parent=${DEPLOY_ROOT}/unit-snapshots
if _sudo test -L "\$snapshot_parent"; then
  echo "Refusing a symlinked systemd-unit snapshot directory." >&2
  exit 1
fi
# An existing-host deploy creates the parent only if absent and never changes
# an existing one; it must already be a protected root-owned 0700 directory.
if [ '${PROVISION}' = 1 ] || ! _sudo test -e "\$snapshot_parent"; then
  _sudo install -d -m 0700 -o root -g root "\$snapshot_parent"
fi
_sudo test -d "\$snapshot_parent" &&
  [ "\$(_sudo stat -c '%a %u %g' -- "\$snapshot_parent")" = "700 0 0" ] || {
  echo "Systemd-unit snapshot directory must be a root-owned 0700 directory." >&2
  exit 1
}
[ "\$(_sudo readlink -f -- "\$snapshot_parent")" = "\$snapshot_parent" ] || {
  echo "Systemd-unit snapshot directory is not canonical." >&2
  exit 1
}
if _sudo test -e "\$snapshot" || _sudo test -L "\$snapshot"; then
  echo "Refusing to reuse an existing systemd-unit snapshot." >&2
  exit 1
fi
_sudo install -d -m 0700 -o root -g root "\$snapshot"
snapshot_complete=0
cleanup_incomplete_snapshot() {
  if [ "\$snapshot_complete" != 1 ]; then _sudo rm -rf -- "\$snapshot"; fi
}
trap cleanup_incomplete_snapshot EXIT

main_enabled_state=\$(_sudo systemctl is-enabled ${SERVICE_NAME} 2>/dev/null || true)
if [ -z "\$main_enabled_state" ]; then main_enabled_state=not-found; fi
case "\$main_enabled_state" in
  enabled|disabled|not-found) ;;
  *)
    echo "Unexpected enablement state for ${SERVICE_NAME}: \$main_enabled_state" >&2
    exit 1
    ;;
esac
main_live=/etc/systemd/system/${SERVICE_NAME}.service
if [ "\$main_enabled_state" = not-found ]; then
  _sudo test ! -e "\$main_live" || {
    echo "Enablement state does not match the installed main unit." >&2
    exit 1
  }
elif _sudo test ! -f "\$main_live"; then
  echo "Enablement state does not match the installed main unit." >&2
  exit 1
fi
_sudo tee "\$snapshot/main-unit.enabled" >/dev/null <<<"\$main_enabled_state"
_sudo chmod 0600 "\$snapshot/main-unit.enabled"
main_active_state=\$(_sudo systemctl is-active ${SERVICE_NAME} 2>/dev/null || true)
case "\$main_active_state" in
  active|inactive) ;;
  *) echo "Unexpected active state for ${SERVICE_NAME}: \$main_active_state" >&2; exit 1 ;;
esac
if [ "\$main_enabled_state" = not-found ] && [ "\$main_active_state" = active ]; then
  echo "Active state does not match an absent main unit." >&2
  exit 1
fi
_sudo tee "\$snapshot/main-unit.active" >/dev/null <<<"\$main_active_state"
_sudo chmod 0600 "\$snapshot/main-unit.active"

for unit in ${SERVICE_NAME}.service cympho-git-agent.service; do
  live="/etc/systemd/system/\$unit"
  if _sudo test -L "\$live"; then
    echo "Refusing to snapshot symlinked systemd unit \$live." >&2
    exit 1
  elif _sudo test -e "\$live"; then
    _sudo test -f "\$live" || {
      echo "Expected \$live to be a regular file." >&2
      exit 1
    }
    _sudo install -m 0600 -o root -g root "\$live" "\$snapshot/\$unit"
    _sudo touch "\$snapshot/\$unit.present"
    _sudo stat -c '%a %u %g' -- "\$live" | _sudo tee "\$snapshot/\$unit.meta" >/dev/null
  fi
done

snapshot_complete=1
trap - EXIT
EOF
  UNIT_SNAPSHOT_ACTIVE=1
}

restore_systemd_units() {
  local recovery_mode="${1:-}"
  local remote_runner=run_remote_script

  [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]] || return 0
  if [[ "${recovery_mode}" == "under-recovered-lock" || "${recovery_mode}" == "under-held-lock" ]]; then
    if [[ -n "${DEPLOY_LOCK_PID}" ]] && kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
      remote_runner=run_remote_script_with_current_link_cas
    else
      echo "Recovered deploy lock was lost during systemd restoration." >&2
      return 1
    fi
  elif [[ -z "${DEPLOY_LOCK_PID}" ]] || ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
    echo "Cannot restore systemd units after the remote deploy lock was lost." >&2
    return 1
  fi

  if "${remote_runner}" <<EOF
snapshot=${UNIT_SNAPSHOT_DIR}
_sudo test ! -L "\$snapshot"
_sudo test -d "\$snapshot"
_sudo test "\$(_sudo stat -c %u -- "\$snapshot")" = 0
_sudo test ! -L "\$snapshot/main-unit.enabled"
_sudo test -f "\$snapshot/main-unit.enabled"
_sudo test ! -L "\$snapshot/main-unit.active"
_sudo test -f "\$snapshot/main-unit.active"
main_enabled_state=\$(_sudo cat "\$snapshot/main-unit.enabled")
main_active_state=\$(_sudo cat "\$snapshot/main-unit.active")
case "\$main_enabled_state" in
  enabled|disabled|not-found) ;;
  *) echo "Invalid saved enablement state for ${SERVICE_NAME}." >&2; exit 1 ;;
esac
case "\$main_active_state" in
  active|inactive) ;;
  *) echo "Invalid saved active state for ${SERVICE_NAME}." >&2; exit 1 ;;
esac
enable_attempted="\$snapshot/main-unit.enable-attempted"
expected_enabled="\$snapshot/main-unit.expected-enabled"
_sudo test ! -L "\$enable_attempted"
_sudo test ! -L "\$expected_enabled"
if _sudo test -e "\$expected_enabled" && ! _sudo test -f "\$enable_attempted"; then
  echo "Enablement expectation exists without an activation attempt." >&2
  exit 1
fi
if _sudo test -f "\$expected_enabled"; then
  expected_marker_state=\$(_sudo cat "\$expected_enabled")
  case "\$expected_marker_state" in
    enabled|disabled|not-found|ambiguous) ;;
    *) echo "Invalid expected enablement marker." >&2; exit 1 ;;
  esac
fi

validate_restore_candidate() {
  unit="\$1"
  fresh="\$2"
  live="/etc/systemd/system/\$unit"
  prior="\$snapshot/\$unit"
  marker="\$snapshot/\$unit.present"

  _sudo test ! -L "\$fresh"
  _sudo test -f "\$fresh"
  # The source tree is intentionally read-only (typically mode 0444) before
  # activation; installation publishes units with this explicit metadata.
  fresh_meta="644 0 0"
  if _sudo test -f "\$marker"; then
    _sudo test ! -L "\$prior"
    _sudo test -f "\$prior"
    _sudo test ! -L "\$live"
    _sudo test -f "\$live"
    _sudo test ! -L "\$snapshot/\$unit.meta"
    _sudo test -f "\$snapshot/\$unit.meta"
    prior_meta=\$(_sudo cat "\$snapshot/\$unit.meta")
    [[ "\$prior_meta" =~ ^[0-7]{3,4}[[:space:]][0-9]+[[:space:]][0-9]+$ ]] || {
      echo "Invalid saved systemd unit metadata." >&2
      return 1
    }
    live_meta=\$(_sudo stat -c '%a %u %g' -- "\$live")
    { _sudo cmp -s "\$live" "\$prior" && [ "\$live_meta" = "\$prior_meta" ]; } ||
      { _sudo cmp -s "\$live" "\$fresh" && [ "\$live_meta" = "\$fresh_meta" ]; } || {
      echo "Refusing to overwrite externally changed systemd unit \$live." >&2
      return 1
    }
  elif _sudo test -e "\$live" || _sudo test -L "\$live"; then
    _sudo test ! -L "\$live"
    _sudo test -f "\$live"
    live_meta=\$(_sudo stat -c '%a %u %g' -- "\$live")
    _sudo cmp -s "\$live" "\$fresh" && [ "\$live_meta" = "\$fresh_meta" ] || {
      echo "Refusing to remove externally created systemd unit \$live." >&2
      return 1
    }
  fi
}

restore_unit() {
  unit="\$1"
  live="/etc/systemd/system/\$unit"
  prior="\$snapshot/\$unit"
  marker="\$snapshot/\$unit.present"
  tmp="\$live.cympho-rollback-${DEPLOY_NONCE}.tmp"
  if _sudo test -f "\$marker"; then
    prior_meta=\$(_sudo cat "\$snapshot/\$unit.meta")
    read -r prior_mode prior_uid prior_gid <<<"\$prior_meta"
    _sudo test ! -e "\$tmp"
    _sudo test ! -L "\$tmp"
    _sudo install -m "\$prior_mode" -o "\$prior_uid" -g "\$prior_gid" "\$prior" "\$tmp"
    _sudo mv -fT -- "\$tmp" "\$live"
  elif _sudo test -e "\$live"; then
    _sudo rm -f -- "\$live"
  fi
}

validate_restore_candidate ${SERVICE_NAME}.service ${SOURCE_DIR}/deploy/cympho.service
validate_restore_candidate cympho-git-agent.service ${SOURCE_DIR}/deploy/cympho-git-agent.service
main_live=/etc/systemd/system/${SERVICE_NAME}.service
current_enabled_state=\$(_sudo systemctl is-enabled ${SERVICE_NAME} 2>/dev/null || true)
if [ -z "\$current_enabled_state" ]; then current_enabled_state=not-found; fi
if [ "\$main_enabled_state" = not-found ] && _sudo test -f "\$main_live"; then
  pre_enable_state=disabled
else
  pre_enable_state=\$main_enabled_state
fi
if _sudo test -f "\$expected_enabled"; then
  expected_current_state=\$(_sudo cat "\$expected_enabled")
  case "\$expected_current_state" in
    enabled|disabled|not-found) ;;
    ambiguous|*) echo "Ambiguous enable operation outcome; refusing automatic rollback." >&2; exit 1 ;;
  esac
elif _sudo test -f "\$enable_attempted"; then
  case "\$current_enabled_state" in
    enabled|"\$pre_enable_state") expected_current_state=\$current_enabled_state ;;
    *) echo "Ambiguous enable operation outcome; refusing automatic rollback." >&2; exit 1 ;;
  esac
else
  expected_current_state=\$pre_enable_state
fi
if [ "\$current_enabled_state" != "\$expected_current_state" ] &&
   [ "\$current_enabled_state" != "\$main_enabled_state" ] &&
   { [ "\$main_enabled_state" != not-found ] || [ "\$current_enabled_state" != disabled ]; }; then
  echo "Unexpected current enablement state for ${SERVICE_NAME}; refusing automatic rollback." >&2
  exit 1
fi
# A durable marker in the snapshot records that the service must be
# reconciled; it is written before recovery republishes the old link, so a
# retry that already sees the old link still restarts or stops the service.
reconcile="\$snapshot/service-reconcile"
_sudo test ! -L "\$reconcile"
cutover='${RELEASE_CUTOVER}'
if _sudo test -f "\$reconcile"; then cutover=1; fi
if [ -n "${recovery_mode}" ] &&
   [ "\$observed_current" = "\$deploy_release" ]; then
  cutover=1
  _sudo touch "\$reconcile"
  _sudo sync -d "\$snapshot"
  if [ '${WEB_ONLY:-0}' = 1 ]; then
    # ExecStop resolves current, so stop the web-only candidate while current
    # still names it and its cookie; the old link is published only after.
    [ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = "\$deploy_release" ] || {
      echo "current release changed before cleanup recovery" >&2
      exit 76
    }
    _sudo systemctl stop ${SERVICE_NAME}
    case "\$(_sudo systemctl is-active ${SERVICE_NAME} 2>/dev/null || true)" in
      inactive|failed) ;;
      *) echo "${SERVICE_NAME} did not stop; refusing recovery." >&2; exit 1 ;;
    esac
    [ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = "\$deploy_release" ] || {
      echo "current release changed before cleanup recovery" >&2
      exit 76
    }
  fi
  if [ -n "\$previous_release" ]; then
    rollback_link='${CURRENT_LINK}.cympho-recovery-${DEPLOY_NONCE}.tmp'
    _sudo test ! -e "\$rollback_link"
    _sudo test ! -L "\$rollback_link"
    _sudo ln -s "\$previous_release" "\$rollback_link"
    _sudo mv -fT -- "\$rollback_link" '${CURRENT_LINK}'
  else
    _sudo rm -f -- '${CURRENT_LINK}'
  fi
fi
if [ '${PROVISION}' != 1 ]; then
  # An existing-host deploy installed no unit and changed no enablement, so
  # nothing is written back; the service is restored only after a cutover.
  if [ "\$cutover" = 1 ]; then
    if [ '${WEB_ONLY:-0}' = 1 ]; then
      [ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = '${PREVIOUS_RELEASE}' ] || {
        echo "current release changed before cleanup recovery" >&2
        exit 76
      }
    fi
    if [ "\$main_active_state" = active ]; then
      _sudo systemctl restart ${SERVICE_NAME}
    else
      _sudo systemctl stop ${SERVICE_NAME}
    fi
    if [ '${WEB_ONLY:-0}' = 1 ]; then
      # Web-only: keep the snapshot and its marker until the previous release
      # is verified, so a later recovery retries the restore.
      restored=0
      if [ "\$main_active_state" = active ]; then
        for _ in \$(seq 1 15); do
          if env CYMPHOCTL_SERVICE_NAME='${SERVICE_NAME}' CYMPHOCTL_HEALTH_PORT='${APP_PORT:-}' CYMPHOCTL_APP_HOST='${DOMAIN:-}' CYMPHOCTL_HEALTH_VALIDATOR='${SOURCE_DIR}/bin/cympho-health-validator' '${SOURCE_DIR}/bin/cymphoctl' readiness --expect-revision '${PREVIOUS_REVISION:-}' >/dev/null; then
            restored=1
            break
          fi
          sleep 2
        done
      elif [ "\$(_sudo systemctl is-active ${SERVICE_NAME} 2>/dev/null || true)" = inactive ]; then
        restored=1
      fi
      [ "\$restored" = 1 ] || {
        echo "The previous release did not verify; keeping the recovery snapshot." >&2
        exit 1
      }
    fi
  fi
  _sudo rm -rf -- "\$snapshot"
  exit 0
fi
if [ "\$current_enabled_state" = enabled ] && [ "\$main_enabled_state" != enabled ] && _sudo test -f "\$main_live"; then
  _sudo systemctl disable ${SERVICE_NAME} >/dev/null
fi
# deploy_release is only defined by the current-link CAS runner (recovery).
if [ -n "\${deploy_release:-}" ] &&
   [ "\$main_enabled_state" = not-found ] && _sudo test -f "\$main_live"; then
  _sudo systemctl stop ${SERVICE_NAME}
fi
restore_unit ${SERVICE_NAME}.service
restore_unit cympho-git-agent.service
_sudo systemctl daemon-reload
if [ "\$main_enabled_state" = enabled ]; then
  _sudo systemctl enable ${SERVICE_NAME} >/dev/null
fi
if [ "\$main_active_state" = active ]; then
  _sudo systemctl restart ${SERVICE_NAME}
elif [ "\$main_enabled_state" != not-found ]; then
  _sudo systemctl stop ${SERVICE_NAME}
fi
_sudo rm -rf -- "\$snapshot"
EOF
  then
    UNIT_SNAPSHOT_ACTIVE=0
    return 0
  fi

  return 1
}

commit_systemd_units() {
  local force="${1:-}"
  [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" || "${force}" == force ]] || return 0
  UNIT_SNAPSHOT_ACTIVE=0
  if ! run_remote_script_nonfatal <<EOF
_sudo rm -rf -- '${UNIT_SNAPSHOT_DIR}'
EOF
  then
    UNIT_SNAPSHOT_CLEANUP_DEBT=1
    echo "WARNING: committed systemd-unit snapshot cleanup failed; preserve ${UNIT_SNAPSHOT_DIR} for operator cleanup." >&2
  fi
}

restore_transaction_after_lock_loss() {
  local recovery_output="${DEPLOY_CONTEXT}/recovery-lock.out"
  local recovery_pid
  # start_deploy_lock_holder recovery executes one bounded `flock --wait 20`
  # admission before either restore helper runs.
  DEPLOY_EPOCH="$(new_deploy_epoch)"
  start_deploy_lock_holder recovery CYMPHO_RECOVERY_LOCKED "${DEPLOY_EPOCH}" "${recovery_output}"
  recovery_pid="${STARTED_DEPLOY_LOCK_PID}"
  for _ in $(seq 1 850); do
    if grep -Fxq CYMPHO_RECOVERY_LOCKED "${recovery_output}"; then
      DEPLOY_LOCK_PID="${recovery_pid}"
      if [[ "${ENV_SNAPSHOT_ACTIVE}" == "1" ]] && ! restore_runtime_env under-recovered-lock; then return 1; fi
      if [[ "${UNIT_SNAPSHOT_ACTIVE}" == "1" ]] && ! restore_systemd_units under-recovered-lock; then return 1; fi
      return 0
    fi
    if ! kill -0 "${recovery_pid}" 2>/dev/null; then
      wait "${recovery_pid}" 2>/dev/null || true
      close_deploy_lock_fifo
      cat "${recovery_output}" >&2
      return 1
    fi
    sleep 0.1
  done
  kill "${recovery_pid}" 2>/dev/null || true
  wait "${recovery_pid}" 2>/dev/null || true
  close_deploy_lock_fifo
  echo "Timed out waiting for bounded deploy recovery lock." >&2
  return 1
}

public_readiness_matches() {
  local body_path="${DEPLOY_CONTEXT}/public-readiness.json"
  local canonical_path="${DEPLOY_CONTEXT}/public-readiness-canonical.json"
  local metadata http_status content_type curl_status

  require_deploy_lock
  set +e
  metadata="$(
    curl --disable --silent --request GET --proto '=https' \
      --connect-timeout 5 --max-time 15 --max-redirs 0 --max-filesize 65536 \
      --noproxy '*' \
      --header 'Accept: application/json' --output "${body_path}" \
      --write-out $'%{http_code}\n%{content_type}' \
      "${PUBLIC_READINESS_URL}" 2>/dev/null
  )"
  curl_status=$?
  set -e
  if ((curl_status != 0)); then return 1; fi

  http_status="${metadata%%$'\n'*}"
  content_type=""
  if [[ "${metadata}" == *$'\n'* ]]; then content_type="${metadata#*$'\n'}"; fi
  [[ "${http_status}" == "200" ]] || return 1
  [[ "${content_type}" =~ ^[Aa][Pp][Pp][Ll][Ii][Cc][Aa][Tt][Ii][Oo][Nn]/[Jj][Ss][Oo][Nn]([[:space:]]*\;.*)?$ ]] || return 1

  rm -f -- "${canonical_path}"
  python3 "${DEPLOY_CONTEXT}/source/bin/cympho-health-validator" health \
    "${body_path}" "${canonical_path}" "${BUILD_REVISION}"
}

# Acquire the session/admission lock, briefly acquire the permanent operation
# lock to publish a fresh epoch, then release operation before ACK. The caller
# maintains the controlling input stream via a private FIFO on FD 8.
#
# Finite implementation and fixture release bounds:
# 1. Normal completion or interrupt signals (SIGINT, SIGTERM, SIGHUP) trigger
#    handle_deploy_signal and cleanup_local, which reap active owned operations,
#    stop the monitor, execute ordered snapshot recovery when active, close FD 8,
#    and reap the holder. Remote cat receives EOF/HUP and terminates, releasing
#    the session flock for immediate reacquisition within finite fixture watchdog bounds
#    (typically under 1 second; fixture assertions bound release within finite
#    implementation and test deadlines).
# 2. Lost transport or controller termination closes the SSH channel.
#    Remote cat receives EOF/HUP and terminates within finite fixture bounds,
#    preventing orphan lock retention.
start_deploy_lock_holder() {
  local mode="${1:?lock-holder mode required}"
  local lock_ack="${2:?lock-holder ACK required}"
  local epoch="${3:?lock-holder epoch required}"
  local output="${4:?lock-holder output path required}"
  local lock_args="--nonblock"

  if [[ "${mode}" == "recovery" ]]; then
    lock_args="--wait 20"
  elif [[ "${mode}" != "admission" ]]; then
    echo "invalid deploy lock-holder mode: ${mode}" >&2
    return 1
  fi

  local fifo="${output}.fifo"
  rm -f -- "${fifo}"
  mkfifo "${fifo}"
  close_deploy_lock_fifo
  exec 8<>"${fifo}"

  cat >&8 <<EOF
set -euo pipefail
session_lock='${DEPLOY_SESSION_LOCK}'
operation_lock='${DEPLOY_OPERATION_LOCK}'
epoch_file='${DEPLOY_EPOCH_FILE}'
expected_epoch='${epoch}'
test ! -L "\$session_lock" && test -f "\$session_lock" || {
  echo "invalid deploy session lock" >&2
  exit 76
}
[ "\$(stat -c %u -- "\$session_lock")" = 0 ] || {
  echo "deploy session lock is not root-owned" >&2
  exit 76
}
chmod 0600 "\$session_lock"
[ "\$(stat -c %a -- "\$session_lock")" = 600 ] || {
  echo "deploy session lock has unsafe permissions" >&2
  exit 76
}
if ! test ! -L "\$operation_lock" || { test -e "\$operation_lock" && ! test -f "\$operation_lock"; }; then
  echo "invalid deploy operation lock" >&2
  exit 76
fi
if [ ! -e "\$operation_lock" ]; then
  install -m 0600 -o root -g root /dev/null "\$operation_lock"
fi
[ "\$(stat -c %u -- "\$operation_lock")" = 0 ] || {
  echo "deploy operation lock is not root-owned" >&2
  exit 76
}
chmod 0600 "\$operation_lock"
if ! test ! -L "\$epoch_file" || { test -e "\$epoch_file" && ! test -f "\$epoch_file"; }; then
  echo "invalid deploy epoch file" >&2
  exit 76
fi
exec 9>>"\$operation_lock"
flock --exclusive --wait 60 9
epoch_tmp="\$epoch_file.cympho-\$expected_epoch.tmp"
[ ! -e "\$epoch_tmp" ] && [ ! -L "\$epoch_tmp" ]
umask 077
printf '%s\\n' "\$expected_epoch" >"\$epoch_tmp"
chown root:root "\$epoch_tmp"
chmod 0644 "\$epoch_tmp"
sync -f "\$epoch_tmp"
mv -fT -- "\$epoch_tmp" "\$epoch_file"
test ! -L "\$epoch_file" && test -f "\$epoch_file"
[ "\$(stat -c %u -- "\$epoch_file")" = 0 ]
[ "\$(stat -c %a -- "\$epoch_file")" = 644 ]
sync -d "\$(dirname -- "\$epoch_file")"
flock --unlock 9
lock_ack='${lock_ack}'
printf '%s\\n' "\$lock_ack"
exec cat >/dev/null
EOF

  : >"${output}"
  ssh "${SSH_OPTS[@]}" "${DEPLOY_TARGET}" \
    "${DEPLOY_REMOTE_COMMAND_PREFIX:-}sudo flock ${lock_args} --conflict-exit-code 75 '${DEPLOY_SESSION_LOCK}' bash -s" \
    8>&- <"${fifo}" >"${output}" 2>&1 &
  STARTED_DEPLOY_LOCK_PID=$!
}


acquire_deploy_lock() {
  start_deploy_lock_holder admission CYMPHO_DEPLOY_LOCKED "${DEPLOY_EPOCH}" "${DEPLOY_LOCK_OUTPUT}"
  DEPLOY_LOCK_PID="${STARTED_DEPLOY_LOCK_PID}"

  for _ in $(seq 1 650); do
    if grep -Fxq 'CYMPHO_DEPLOY_LOCKED' "${DEPLOY_LOCK_OUTPUT}"; then
      (
        while kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; do command sleep 0.2; done
        kill -TERM "${DEPLOY_MAIN_PID}" 2>/dev/null || true
      ) 8>&- &
      DEPLOY_LOCK_MONITOR_PID=$!
      return 0
    fi
    if ! kill -0 "${DEPLOY_LOCK_PID}" 2>/dev/null; then
      wait "${DEPLOY_LOCK_PID}" 2>/dev/null || true
      close_deploy_lock_fifo
      echo "Refusing concurrent deploy: the host deploy lock is held or unavailable." >&2
      cat "${DEPLOY_LOCK_OUTPUT}" >&2
      return 1
    fi
    command sleep 0.1
  done

  kill "${DEPLOY_LOCK_PID}" 2>/dev/null || true
  wait "${DEPLOY_LOCK_PID}" 2>/dev/null || true
  close_deploy_lock_fifo
  echo "Timed out acquiring the host deploy lock." >&2
  return 1
}


step() { echo; echo "==> $*"; }

# ---------------------------------------------------------------------------

if [[ "${CYMPHO_DEPLOY_SOURCE_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

echo "Deploy target: ${DEPLOY_TARGET}"
echo "Domain:        ${DOMAIN}"
echo "Deploy root:   ${DEPLOY_ROOT}"

run_ssh "command -v flock >/dev/null 2>&1" || {
  echo "Remote host requires flock for serialized deploys." >&2
  exit 1
}
acquire_deploy_lock

run_local_tests() {
  ( cd "${REPO_DIR}" && exec mix test )
}

if [[ "${SKIP_TESTS}" != "1" ]]; then
  step "Running local tests"
  run_owned_op run_local_tests || { echo "Local tests failed. Aborting." >&2; exit 1; }
fi

step "Validating managed deployment paths"
validate_managed_paths
step "Validating application service account"
validate_deploy_service_account

if [[ "${PROVISION}" != "1" ]]; then
step "Checking the existing installation and its agent sandbox"
run_remote_script <<EOF
for dir in ${DEPLOY_ROOT} ${SOURCES_DIR} ${RELEASES_DIR} ${DEPLOY_ROOT}/data ${UPLOADS_DIR} ${IMPORT_SPOOL_DIR} ${DEPLOY_ROOT}/claude-home ${DEPLOY_ROOT}/bin; do
  _sudo test ! -L "\$dir" && _sudo test -d "\$dir" || {
    echo "Existing installation is missing \$dir; use --provision for a fresh host." >&2
    exit 1
  }
done
for file in ${ENV_FILE} /etc/systemd/system/${SERVICE_NAME}.service /etc/systemd/system/cympho-git-agent.service; do
  _sudo test ! -L "\$file" && _sudo test -f "\$file" || {
    echo "Existing installation is missing \$file; use --provision for a fresh host." >&2
    exit 1
  }
done
_sudo test -L ${CURRENT_LINK} && _sudo test -d ${CURRENT_LINK}/ || {
  echo "Existing installation has no current release; use --provision for a fresh host." >&2
  exit 1
}
EOF

if [[ "${WEB_ONLY}" == "1" ]]; then
  echo "Web-only release: local agents are off, so the agent sandbox is not checked."
else
run_remote_script <<EOF
_sudo test -x /usr/bin/bwrap || { echo "Agent sandbox launcher /usr/bin/bwrap is not installed." >&2; exit 1; }
# Launch one empty sandbox as the service user with the unit's hardening and
# no service or provider environment. Any failure stops the deploy here,
# before anything on the host is changed.
merged_usr=""
for link in bin sbin lib lib64; do
  if [ -d /usr/\$link ]; then merged_usr="\$merged_usr --symlink usr/\$link /\$link"; fi
done
_sudo systemd-run --wait --pipe --quiet --collect \
  --unit=cympho-sandbox-preflight-${DEPLOY_NONCE} \
  --uid=${APP_USER} --gid=${APP_USER} \
  --working-directory=${CURRENT_LINK} \
  --property=RuntimeMaxSec=30s \
  --property=LimitNOFILE=65536 \
  --property=NoNewPrivileges=true \
  --property=PrivateTmp=true \
  --property=ProtectSystem=strict \
  --property=ProtectHome=true \
  '--property=ReadWritePaths=/opt/cympho/data/uploads /opt/cympho/data/import-transfers /opt/cympho/claude-home' \
  /usr/bin/bwrap --die-with-parent --new-session --unshare-user --unshare-ipc --unshare-pid \
  --unshare-uts --unshare-cgroup-try --share-net --cap-drop ALL --clearenv \
  --ro-bind /usr /usr \$merged_usr --dev /dev --proc /proc --tmpfs /tmp \
  -- /usr/bin/true </dev/null || {
  echo "The agent sandbox could not start as ${APP_USER}; refusing deployment." >&2
  exit 1
}
EOF
fi

step "Creating the source directory"
run_remote_script <<EOF
_sudo mkdir -m 0755 ${SOURCE_DIR}
_sudo chown ${DEPLOY_USER}:${DEPLOY_USER} ${SOURCE_DIR}
EOF
fi

if [[ "${PROVISION}" == "1" ]]; then
step "Bootstrapping host (user, directories, systemd unit)"
run_remote_script <<EOF
command -v systemctl >/dev/null 2>&1 || { echo "systemd required" >&2; exit 1; }
command -v systemd-run >/dev/null 2>&1 || { echo "systemd-run required (migration runner)" >&2; exit 1; }
command -v bash >/dev/null 2>&1 || { echo "bash required (operator CLI)" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl required (readiness probe)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 required (operator readiness validator)" >&2; exit 1; }

_sudo install -d -m 0755 -o root -g root ${DEPLOY_ROOT}
_sudo install -d -m 0755 -o root -g root ${SOURCES_DIR}
_sudo install -d -m 0755 -o ${DEPLOY_USER} -g ${DEPLOY_USER} ${SOURCE_DIR}
_sudo install -d -m 0755 -o root -g root ${RELEASES_DIR}
_sudo install -d -m 0755 -o root -g root ${DEPLOY_ROOT}/data
_sudo install -d -m 0750 -o ${APP_USER} -g ${APP_USER} ${UPLOADS_DIR}
_sudo install -d -m 0700 -o ${APP_USER} -g ${APP_USER} ${IMPORT_SPOOL_DIR}
_sudo install -d -m 0700 -o ${APP_USER} -g ${APP_USER} ${DEPLOY_ROOT}/claude-home
if _sudo test -L ${DEPLOY_ROOT}/bin; then
  echo "Refusing to follow a symlink at ${DEPLOY_ROOT}/bin." >&2
  exit 1
fi
_sudo install -d -m 0755 -o root -g root ${DEPLOY_ROOT}/bin
if _sudo test -L ${DEPLOY_ROOT}/bin/claude; then
  echo "Refusing to follow a symlink at ${DEPLOY_ROOT}/bin/claude." >&2
  exit 1
elif _sudo test -e ${DEPLOY_ROOT}/bin/claude; then
  _sudo test -f ${DEPLOY_ROOT}/bin/claude || {
    echo "Expected ${DEPLOY_ROOT}/bin/claude to be a regular file." >&2
    exit 1
  }
  _sudo chown --no-dereference root:root ${DEPLOY_ROOT}/bin/claude
  _sudo chmod 0755 -- ${DEPLOY_ROOT}/bin/claude
fi
EOF
fi

# Recheck the directories just created before rsync or any root-owned payload,
# environment, or snapshot bytes are written through them.
validate_managed_paths
SOURCE_DIR_SAFE=1

step "Syncing the exact Git tree ${SOURCE_REVISION} to ${SOURCE_DIR}"
require_deploy_lock
RSYNC_PATH="$(operation_fence_command rsync)"
run_owned_op rsync -az --delete -e "${RSYNC_RSH}" \
  --rsync-path="${RSYNC_PATH}" \
  "${DEPLOY_CONTEXT}/source/" "${DEPLOY_TARGET}:${SOURCE_DIR}/"
run_remote_script <<EOF
_sudo chown -R root:root ${SOURCE_DIR}
_sudo chmod -R a-w ${SOURCE_DIR}
_sudo chmod 0555 ${SOURCE_DIR}
EOF

if [[ "${PROVISION}" != "1" ]]; then
step "Checking installed systemd units match this revision"
run_remote_script <<EOF
for unit in ${SERVICE_NAME}.service cympho-git-agent.service; do
  src=${SOURCE_DIR}/deploy/\$unit
  [ "\$unit" != ${SERVICE_NAME}.service ] || src=${SOURCE_DIR}/deploy/cympho.service
  dst=/etc/systemd/system/\$unit
  _sudo test ! -L "\$dst" && _sudo test -f "\$dst" && _sudo cmp -s "\$src" "\$dst" &&
    [ "\$(_sudo stat -c '%a %u %g' -- "\$dst")" = "644 0 0" ] || {
    echo "Installed \$dst differs from this revision; run with --provision to update it." >&2
    exit 1
  }
done
EOF
fi

# --- Preflight rollback attestation -----------------------------------------
# Resolve and validate the current release before publishing/reconciling the
# environment, mutating systemd units, checking Postgres, or building a
# replacement. An existing current release must remain a trustworthy rollback
# target through every later step.
PREVIOUS_RELEASE=""
if ! run_ssh_capture PREVIOUS_RELEASE "if sudo test -L '${CURRENT_LINK}'; then sudo readlink -- '${CURRENT_LINK}'; elif sudo test -e '${CURRENT_LINK}'; then printf '%s' INVALID_CURRENT_LINK; fi"; then
  echo "Failed to discover current release on ${DEPLOY_TARGET}; refusing deployment." >&2
  exit 1
fi
PREVIOUS_REVISION=""
if [[ "${PROVISION}" != "1" && -z "${PREVIOUS_RELEASE}" ]]; then
  echo "No current release on ${DEPLOY_TARGET}; use --provision for a fresh host." >&2
  exit 1
fi

if [[ -n "${PREVIOUS_RELEASE}" ]]; then
  if ! valid_release_path "${PREVIOUS_RELEASE}"; then
    echo "Current release link has an invalid or unsupported target; refusing deployment." >&2
    exit 1
  fi

  # Rollback payloads and their manifests must be outside service write
  # authority. App-owned legacy releases cannot provide durable identity and
  # require an explicit operator migration rather than automatic adoption.
  if ! run_remote_script <<EOF
target='${PREVIOUS_RELEASE}'
_sudo test "\$(_sudo readlink -- '${CURRENT_LINK}')" = "\$target"
_sudo test ! -L "\$target"
_sudo test -d "\$target"
_sudo test "\$(_sudo readlink -f -- "\$target")" = "\$target"
_sudo test -z "\$(_sudo find "\$target" -type l -print -quit)"
_sudo test -z "\$(_sudo find "\$target" \\( ! -user root -o -perm /022 \\) -print -quit)"
owner=\$(_sudo stat -c %u -- "\$target")
_sudo test "\$owner" = 0
_sudo test -z "\$(_sudo find "\$target" ! -user root -print -quit)"
_sudo test -z "\$(_sudo find "\$target" ! -group ${APP_USER} -print -quit)"
while IFS= read -r -d '' entry; do
  mode=\$(_sudo stat -c %a -- "\$entry")
  if _sudo test -d "\$entry"; then
    [ "\$mode" = 550 ] || {
      echo "Release directory is not sealed at mode 0550: \$entry" >&2
      exit 1
    }
  elif _sudo test -f "\$entry"; then
    case "\$mode" in
      440|550) ;;
      *) echo "Release file is not sealed at mode 0440 or 0550: \$entry" >&2; exit 1 ;;
    esac
  else
    echo "Release contains an unsupported entry type: \$entry" >&2
    exit 1
  fi
done < <(_sudo find "\$target" -print0)
EOF
  then
    echo "Current release target failed path or ownership validation; refusing deployment." >&2
    exit 1
  fi

  run_ssh_capture PREVIOUS_REVISION "sudo python3 '${SOURCE_DIR}/bin/cympho-health-validator' release-revision '${PREVIOUS_RELEASE}/release-info.json'" || true
  if [[ ! "${PREVIOUS_REVISION}" =~ ^[0-9a-fA-F]{7,64}$ ]]; then
    PREVIOUS_REVISION=""
  fi
  if [[ -n "${PREVIOUS_REVISION}" ]]; then
    if ! run_ssh "sudo test ! -L '${ENV_FILE}' && sudo test -f '${ENV_FILE}'"; then
      echo "Current release requires a regular runtime environment file; refusing deployment." >&2
      exit 1
    fi
    PREVIOUS_COMPILED_REVISION=""
    run_ssh_capture PREVIOUS_COMPILED_REVISION "sudo systemd-run --wait --pipe --collect --quiet \\
        --unit=cympho-previous-identity-${DEPLOY_NONCE} \\
        --property=RuntimeMaxSec=30s \\
        --property=EnvironmentFile=${ENV_FILE} \\
        --working-directory=${PREVIOUS_RELEASE} \\
        --uid=${APP_USER} --gid=${APP_USER} \\
        ${PREVIOUS_RELEASE}/bin/${APP_NAME} eval 'IO.write(Cympho.BuildInfo.revision())'" || true
    if [[ "${PREVIOUS_COMPILED_REVISION}" != "${PREVIOUS_REVISION}" ]]; then
      echo "Current release compiled identity does not match its trusted manifest; refusing deployment." >&2
      exit 1
    fi
  fi
fi

# A current release is the only rollback target once migrations or cutover
# begin.  If its identity cannot be attested by the trusted validator above,
# fail closed now rather than creating an unrecoverable deployment state.
if [[ -n "${PREVIOUS_RELEASE}" && -z "${PREVIOUS_REVISION}" ]]; then
  echo "Current release has no valid trusted revision manifest; refusing deployment." >&2
  exit 1
fi

# An existing installation keeps its database port in ${DB_ENV_FILE}. Read
# only that one key (never source the file) unless CYMPHO_DB_PORT is set.
if [[ "${PROVISION}" != "1" && -z "${DB_PORT_EXPLICIT}" ]]; then
  DB_PORT=""
  db_port_status=0
  run_remote_script_capture DB_PORT <<EOF || db_port_status=$?
_sudo test ! -L ${DB_ENV_FILE}
_sudo test -f ${DB_ENV_FILE}
_sudo awk 'index(\$0, "DB_PUBLISH_PORT=") == 1 { n++; v = substr(\$0, 17) } END { if (n != 1 || v !~ /^[0-9]+\$/) exit 1; print v }' ${DB_ENV_FILE}
EOF
  [[ "${db_port_status}" == 0 ]] && valid_port "${DB_PORT}" || {
    echo "${DB_ENV_FILE} must set DB_PUBLISH_PORT exactly once to a port; or set CYMPHO_DB_PORT." >&2
    exit 1
  }
fi

step "Building native release (deps + assets + release; first run is slow)"
run_remote_script <<EOF
# The build runs from the sealed read-only source as a transient dynamic user
# with no application environment; only the release tar stream leaves it, and
# the deploy operator (never root) extracts it into a fresh private _rel.
umask 077
[ "\$EUID" -ne 0 ] || { echo "refusing to extract the release as root" >&2; exit 1; }
_sudo mkdir -m 0700 ${SOURCE_DIR}/_rel
_sudo install -d -m 0700 -o ${DEPLOY_USER} -g ${DEPLOY_USER} ${SOURCE_DIR}/_rel
_sudo systemd-run --wait --pipe --quiet --collect \
  --unit=cympho-build-${DEPLOY_NONCE} \
  --property=DynamicUser=yes \
  --property=PrivateTmp=yes \
  --property=ProtectSystem=strict \
  --property=ProtectHome=yes \
  --property=NoNewPrivileges=yes \
  --property=RuntimeMaxSec=3600s \
  --property=CPUWeight=20 \
  --property=CPUQuota=200% \
  --working-directory=${SOURCE_DIR} \
  /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
  /bin/bash deploy/build-native.sh '${BUILD_REVISION}' '${WEB_ONLY}' < /dev/null \
  | tar -C ${SOURCE_DIR}/_rel -xf -
symlink=\$(_sudo find ${SOURCE_DIR}/_rel -type l -print -quit)
[ -z "\$symlink" ] || { echo "release payload contains a forbidden symlink: \$symlink" >&2; exit 1; }
_sudo test ! -L ${SOURCE_DIR}/_rel/releases/COOKIE
_sudo test -f ${SOURCE_DIR}/_rel/releases/COOKIE
_sudo chown -R root:${APP_USER} ${SOURCE_DIR}/_rel
_sudo chmod -R u=rX,g=rX,o= ${SOURCE_DIR}/_rel
_sudo chmod 0440 ${SOURCE_DIR}/_rel/releases/COOKIE
_sudo test "\$(_sudo readlink -f -- ${SOURCE_DIR}/_rel)" = ${SOURCE_DIR}/_rel
_sudo test -z "\$(_sudo find ${SOURCE_DIR}/_rel \\( ! -user root -o -perm /022 \\) -print -quit)"
_sudo test -x ${SOURCE_DIR}/_rel/bin/${APP_NAME} || { echo "release binary missing" >&2; exit 1; }
_sudo test -x ${SOURCE_DIR}/_rel/bin/cymphoctl || { echo "operator CLI missing" >&2; exit 1; }
manifest_revision=\$(_sudo python3 '${SOURCE_DIR}/bin/cympho-health-validator' release-revision '${SOURCE_DIR}/_rel/release-info.json')
[ "\$manifest_revision" = "${BUILD_REVISION}" ] || {
  echo "trusted release manifest revision does not match the requested build revision" >&2
  exit 1
}
echo "Release built and sealed."
EOF

if [[ "${PROVISION}" == "1" ]]; then
step "Snapshotting runtime environment"
snapshot_runtime_env

step "Ensuring secrets (${ENV_FILE}, ${DB_ENV_FILE}) and non-secret runtime paths"
run_remote_script <<EOF
snapshot=${ENV_SNAPSHOT_DIR}
env_candidate=\$(mktemp)
db_candidate=\$(mktemp)
db_exists=0
cleanup_candidates() { rm -f "\$env_candidate" "\$db_candidate"; }
trap cleanup_candidates EXIT
validate_live_snapshot() {
  path="\$1"; key="\$2"
  if _sudo test -f "\$snapshot/\$key.present"; then
    _sudo test ! -L "\$path" && _sudo test -f "\$path" || {
      echo "Refusing to overwrite externally changed runtime environment file \$path." >&2
      return 1
    }
    _sudo cmp -s "\$path" "\$snapshot/\$key" || {
      echo "Refusing to overwrite externally changed runtime environment file \$path." >&2
      return 1
    }
    live_meta=\$(_sudo stat -c '%a %u %g' -- "\$path")
    expected_meta=\$(_sudo cat "\$snapshot/\$key.meta")
    [ "\$live_meta" = "\$expected_meta" ] || {
      echo "Refusing to overwrite externally changed runtime environment file \$path." >&2
      return 1
    }
  else
    _sudo test ! -e "\$path" && _sudo test ! -L "\$path" || {
      echo "Refusing to overwrite externally created runtime environment file \$path." >&2
      return 1
    }
  fi
}
validate_live_snapshot '${ENV_FILE}' env-file
validate_live_snapshot '${DB_ENV_FILE}' db-env-file

if _sudo test -f ${ENV_FILE}; then
  _sudo awk \
    -v app_host='${DOMAIN}' \
    -v port='${APP_PORT}' -v bind_ip='127.0.0.1' \
    -v uploads='${UPLOADS_DIR}' -v spool='${IMPORT_SPOOL_DIR}' \
    -v proxies='127.0.0.1,::1' '
    BEGIN {
      keys[1]="APP_HOST"; vals[1]=app_host
      keys[2]="PORT"; vals[2]=port
      keys[3]="HTTP_BIND_IP"; vals[3]=bind_ip
      keys[4]="CYMPHO_UPLOADS_DIR"; vals[4]=uploads
      keys[5]="CYMPHO_IMPORT_SPOOL_DIR"; vals[5]=spool
      keys[6]="CYMPHO_TRUSTED_PROXY_IPS"; vals[6]=proxies
    }
    {
      if (index(\$0, "PREVIEW_HOST") == 1) next
      matched=0
      for (i=1; i<=6; i++) {
        if (index(\$0, keys[i] "=") == 1) {
          if (!seen[i]) print keys[i] "=" vals[i]
          seen[i]=1; matched=1; break
        }
      }
      if (!matched) print
    }
    END { for (i=1; i<=6; i++) if (!seen[i]) print keys[i] "=" vals[i] }
  ' ${ENV_FILE} > "\$env_candidate"
  if _sudo test -f ${DB_ENV_FILE}; then
    _sudo cat ${DB_ENV_FILE} > "\$db_candidate"
    db_exists=1
  fi
else
  DBPASS=\$(openssl rand -hex 24)
  SKB=\$(openssl rand -hex 64)
  ENC=\$(openssl rand -hex 16)
  UJWT=\$(openssl rand -hex 48)
  AJWT=\$(openssl rand -hex 48)
  LVSALT=\$(openssl rand -hex 16)
  db_exists=1
  cat > "\$db_candidate" <<DBENV
POSTGRES_USER=cympho
POSTGRES_PASSWORD=**********
POSTGRES_DB=cympho
DB_PUBLISH_PORT=${DB_PORT}
DBENV
  cat > "\$env_candidate" <<APPENV
APP_HOST=${DOMAIN}
PORT=${APP_PORT}
HTTP_BIND_IP=127.0.0.1
CYMPHO_TRUSTED_PROXY_IPS=127.0.0.1,::1
CYMPHO_RESOURCE_PROFILE=balanced
CYMPHO_UPLOADS_DIR=${UPLOADS_DIR}
CYMPHO_IMPORT_SPOOL_DIR=${IMPORT_SPOOL_DIR}
DATABASE_URL=ecto://cympho:\${DBPASS}@127.0.0.1:${DB_PORT}/cympho
SECRET_KEY_BASE=\${SKB}
CYMPHO_ENCRYPTION_KEY=\${ENC}
CYMPHO_USER_JWT_SECRET=\${UJWT}
CYMPHO_AGENT_JWT_SECRET=\${AJWT}
LIVE_VIEW_SALT=\${LVSALT}
APPENV
fi

_sudo install -m 0640 -o root -g ${APP_USER} "\$env_candidate" "\$snapshot/env-file.after"
_sudo stat -c '%a %u %g' -- "\$snapshot/env-file.after" |
  _sudo tee "\$snapshot/env-file.after.meta" >/dev/null
if [ "\$db_exists" = 1 ]; then
  _sudo install -m 0600 -o ${DEPLOY_USER} -g ${DEPLOY_USER} "\$db_candidate" "\$snapshot/db-env-file.after"
  _sudo stat -c '%a %u %g' -- "\$snapshot/db-env-file.after" |
    _sudo tee "\$snapshot/db-env-file.after.meta" >/dev/null
else
  _sudo touch "\$snapshot/db-env-file.after-absent"
fi
_sudo touch "\$snapshot/complete"
env_publish=${ENV_FILE}.cympho-activate-${DEPLOY_NONCE}.tmp
validate_live_snapshot '${ENV_FILE}' env-file
_sudo test ! -e "\$env_publish"
_sudo test ! -L "\$env_publish"
_sudo install -m 0640 -o root -g ${APP_USER} "\$env_candidate" "\$env_publish"
validate_live_snapshot '${ENV_FILE}' env-file
_sudo mv -fT -- "\$env_publish" ${ENV_FILE}
_sudo test ! -e "\$snapshot/env-file.published"
_sudo test ! -L "\$snapshot/env-file.published"
_sudo touch "\$snapshot/env-file.published"
_sudo chmod 0600 "\$snapshot/env-file.published"
if [ "\$db_exists" = 1 ]; then
  db_publish=${DB_ENV_FILE}.cympho-activate-${DEPLOY_NONCE}.tmp
  validate_live_snapshot '${DB_ENV_FILE}' db-env-file
  _sudo test ! -e "\$db_publish"
  _sudo test ! -L "\$db_publish"
  _sudo install -m 0600 -o ${DEPLOY_USER} -g ${DEPLOY_USER} "\$db_candidate" "\$db_publish"
  validate_live_snapshot '${DB_ENV_FILE}' db-env-file
  _sudo mv -fT -- "\$db_publish" ${DB_ENV_FILE}
  _sudo test ! -e "\$snapshot/db-env-file.published"
  _sudo test ! -L "\$snapshot/db-env-file.published"
  _sudo touch "\$snapshot/db-env-file.published"
  _sudo chmod 0600 "\$snapshot/db-env-file.published"
fi
EOF
fi

step "Snapshotting installed systemd units"
snapshot_systemd_units

if [[ "${PROVISION}" == "1" ]]; then
step "Installing systemd units"
run_remote_script <<EOF
unit_src=${SOURCE_DIR}/deploy/cympho.service
unit_dst=/etc/systemd/system/${SERVICE_NAME}.service
git_agent_src=${SOURCE_DIR}/deploy/cympho-git-agent.service
git_agent_dst=/etc/systemd/system/cympho-git-agent.service
units_changed=0
install_unit() {
  src="\$1"
  dst="\$2"
  tmp="\$dst.cympho-activate-${DEPLOY_NONCE}.tmp"
  _sudo install -m 0644 -o root -g root "\$src" "\$tmp"
  _sudo mv -fT -- "\$tmp" "\$dst"
}
unit_is_current() {
  src="\$1"
  dst="\$2"
  _sudo test ! -L "\$dst" || return 1
  _sudo test -f "\$dst" || return 1
  _sudo cmp -s "\$src" "\$dst" || return 1
  metadata=\$(_sudo stat -c '%a %u %g' -- "\$dst")
  [ "\$metadata" = "644 0 0" ]
}
_sudo systemd-analyze verify "\$git_agent_src"
# The main unit's ExecStart is the release this deploy builds later, so on a
# first install it does not exist yet and verify would reject the unit. A
# broken unit still fails the deploy (and rolls back) when the service starts.
if _sudo test -x ${CURRENT_LINK}/bin/${APP_NAME}; then
  _sudo systemd-analyze verify "\$unit_src"
else
  echo "No release at ${CURRENT_LINK} yet (first install): skipping main unit verify."
fi
if ! unit_is_current "\$unit_src" "\$unit_dst"; then
  install_unit "\$unit_src" "\$unit_dst"
  units_changed=1
fi
if ! unit_is_current "\$git_agent_src" "\$git_agent_dst"; then
  install_unit "\$git_agent_src" "\$git_agent_dst"
  units_changed=1
fi
if [ "\$units_changed" = "1" ]; then
  _sudo systemctl daemon-reload
fi
atomic_enable_marker() {
  marker="\$1"
  value="\$2"
  tmp="\$marker.cympho-${DEPLOY_NONCE}.tmp"
  _sudo test ! -e "\$tmp"
  _sudo test ! -L "\$tmp"
  printf '%s\\n' "\$value" | _sudo tee "\$tmp" >/dev/null
  _sudo chmod 0600 "\$tmp"
  _sudo sync -f "\$tmp"
  _sudo mv -fT -- "\$tmp" "\$marker"
  _sudo sync -d "\$(dirname -- "\$marker")"
}
atomic_enable_marker '${UNIT_SNAPSHOT_DIR}/main-unit.enable-attempted' attempted
set +e
_sudo systemctl enable ${SERVICE_NAME} >/dev/null
enable_status=\$?
set -e
enabled_after=\$(_sudo systemctl is-enabled ${SERVICE_NAME} 2>/dev/null || true)
if [ "\$enabled_after" = enabled ]; then
  atomic_enable_marker '${UNIT_SNAPSHOT_DIR}/main-unit.expected-enabled' enabled
elif [ "\$enabled_after" = disabled ] || [ "\$enabled_after" = not-found ]; then
  atomic_enable_marker '${UNIT_SNAPSHOT_DIR}/main-unit.expected-enabled' "\$enabled_after"
  echo "systemd enablement did not read back as enabled: \$enabled_after" >&2
  exit 1
else
  atomic_enable_marker '${UNIT_SNAPSHOT_DIR}/main-unit.expected-enabled' ambiguous
  echo "systemd enablement readback was ambiguous: \$enabled_after" >&2
  exit 1
fi
if [ "\$enable_status" != 0 ]; then
  echo "systemd enable command failed after state was recorded." >&2
  exit 1
fi
EOF
fi

step "Verifying Postgres (native, ${DB_PORT})"
run_remote_script <<EOF
# Postgres runs natively under systemd — there is no container to start. We
# only assert the cluster is up and the app's database exists before migrating
# and cutting over, so a dead database fails the deploy early rather than
# after the release symlink has moved.
if ! _sudo -u postgres pg_isready -h 127.0.0.1 -p ${DB_PORT} -q; then
  echo "Postgres is not accepting connections on 127.0.0.1:${DB_PORT}." >&2
  echo "Start it with: sudo systemctl start postgresql" >&2
  exit 1
fi

if ! _sudo -u postgres psql -X -w -p ${DB_PORT} -h /var/run/postgresql -d postgres -tAc "select 1 from pg_database where datname='cympho'" | grep -q 1; then
  echo "Database 'cympho' does not exist on 127.0.0.1:${DB_PORT}." >&2
  echo "On a fresh host, create the role and database once (password must match" >&2
  echo "POSTGRES_PASSWORD in ${DB_ENV_FILE} / DATABASE_URL in ${ENV_FILE}):" >&2
  echo "  sudo -u postgres psql -c \"CREATE ROLE cympho LOGIN PASSWORD '<pass>'\"" >&2
  echo "  sudo -u postgres psql -c 'CREATE DATABASE cympho OWNER cympho'" >&2
  exit 1
fi

echo "Postgres reachable, database present."
EOF

step "Verifying compiled release identity"
run_remote_script <<EOF
manifest_revision=\$(_sudo python3 '${SOURCE_DIR}/bin/cympho-health-validator' release-revision '${SOURCE_DIR}/_rel/release-info.json')
[ "\$manifest_revision" = "${BUILD_REVISION}" ] || {
  echo "trusted release manifest revision does not match the requested build revision" >&2
  exit 1
}
compiled_revision=\$(_sudo systemd-run --wait --pipe --collect --quiet \
  --unit=cympho-identity-${DEPLOY_NONCE} \
  --uid=${APP_USER} --gid=${APP_USER} \
  --property=RuntimeMaxSec=30s \
  --property=EnvironmentFile=${ENV_FILE} \
  --property=PrivateTmp=true \
  --working-directory=${SOURCE_DIR}/_rel \
  ${SOURCE_DIR}/_rel/bin/${APP_NAME} eval 'IO.write(Cympho.BuildInfo.revision())')
[ "\$compiled_revision" = "${BUILD_REVISION}" ] || {
  echo "compiled release identity does not match the requested build revision" >&2
  exit 1
}
[ "\$manifest_revision" = "\$compiled_revision" ] || {
  echo "manifest and compiled release identities disagree" >&2
  exit 1
}
echo "Release identity verified."
EOF

# --- Activate ---------------------------------------------------------------
RELEASE_ID="$(date -u +%Y%m%d%H%M%S)-${BUILD_REVISION:0:12}-${DEPLOY_NONCE}"
RELEASE_DIR="${RELEASES_DIR}/${RELEASE_ID}"

emit_service_diagnostics() {
  local expected_revision="${1:-${BUILD_REVISION:-}}"
  local release_manifest="${RELEASE_DIR}/release-info.json"
  local extra_args=""

  if [[ -z "${SOURCE_DIR}" ]]; then
    return 0
  fi

  # Support callers passing a manifest file path or revision
  if [[ "$expected_revision" == *"/"* || "$expected_revision" == *".json"* ]]; then
    release_manifest="$expected_revision"
    expected_revision="${2:-${BUILD_REVISION:-}}"
  elif [[ -n "${2:-}" ]]; then
    release_manifest="$2"
  fi

  if [[ -n "${expected_revision}" ]]; then
    extra_args="--expect-revision '${expected_revision}'"
  fi

  # Run read-only operator CLI for secret-safe service and readiness diagnostics.
  # Emits only allowlisted operational fields and strictly avoids raw status or
  # journal dumps that could disclose cookies, environment, CLI args, or secrets.
  run_ssh "env CYMPHOCTL_SERVICE_NAME='${SERVICE_NAME}' \
               CYMPHOCTL_HEALTH_PORT='${APP_PORT}' \
               CYMPHOCTL_APP_HOST='${DOMAIN}' \
               CYMPHOCTL_HEALTH_VALIDATOR='${SOURCE_DIR}/bin/cympho-health-validator' \
               CYMPHOCTL_RELEASE_INFO_FILE='${release_manifest}' \
               ${expected_revision:+CYMPHOCTL_EXPECTED_REVISION='${expected_revision}' }'${SOURCE_DIR}/bin/cymphoctl' service status ${extra_args}" || true
}

rollback_release() {
  local rollback_ready=0
  local current_target=""
  local rollback_link_ok=0
  local unit_restore_ok=0
  local env_restore_ok=0
  local prior_active_state=""

  echo "ERROR: $1" >&2
  run_ssh_capture current_target "readlink -f '${CURRENT_LINK}' 2>/dev/null || true" || true

  if [[ -n "${PREVIOUS_RELEASE}" && "${PREVIOUS_RELEASE}" != "${RELEASE_DIR}" ]]; then
    run_ssh_capture prior_active_state "sudo cat '${UNIT_SNAPSHOT_DIR}/main-unit.active' 2>/dev/null || true" || true
    case "${prior_active_state}" in
      active|inactive) ;;
      *) echo "CRITICAL: saved prior service active state is unavailable or invalid." >&2; exit 1 ;;
    esac
    if [[ "${current_target}" == "${RELEASE_DIR}" ]]; then
      echo "Rolling back to ${PREVIOUS_RELEASE}" >&2
      RELEASE_CUTOVER=1
      rollback_link_ok=0
      unit_restore_ok=0
      env_restore_ok=0
      local candidate_stopped=1
      # Web-only: ExecStop resolves current, so the candidate is stopped while
      # current still names it; the synced marker lets EXIT recovery retry, and
      # atomic_current_link rechecks the link before moving it back.
      if [[ "${WEB_ONLY}" == "1" ]] && ! run_remote_script <<EOF
snapshot='${UNIT_SNAPSHOT_DIR}'
_sudo test ! -L "\$snapshot"
_sudo test -d "\$snapshot"
[ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = '${RELEASE_DIR}' ]
_sudo test ! -L "\$snapshot/service-reconcile"
_sudo touch "\$snapshot/service-reconcile"
_sudo sync -d "\$snapshot"
[ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = '${RELEASE_DIR}' ]
_sudo systemctl stop ${SERVICE_NAME}
case "\$(_sudo systemctl is-active ${SERVICE_NAME} 2>/dev/null || true)" in
  inactive|failed) ;;
  *) echo "${SERVICE_NAME} did not stop; refusing the rollback switch." >&2; exit 1 ;;
esac
EOF
      then
        candidate_stopped=0
      fi
      if [[ "${candidate_stopped}" == "1" ]] && restore_runtime_env; then
        env_restore_ok=1
      fi
      if [[ "${env_restore_ok}" == "1" ]] &&
         atomic_current_link "${RELEASE_DIR}" "${PREVIOUS_RELEASE}"; then
        rollback_link_ok=1
      fi
      # Without the old link, a service restore would restart the failed
      # release; the fenced EXIT recovery retries the link and the service.
      if [[ "${rollback_link_ok}" == "1" ]] && restore_systemd_units; then
        unit_restore_ok=1
      fi
      if [[ "${rollback_link_ok}" != "1" || "${unit_restore_ok}" != "1" || "${env_restore_ok}" != "1" ]]; then
        echo "CRITICAL: failed to restore the previous release, systemd units, or runtime environment." >&2
        exit 1
      fi
    elif [[ "${current_target}" == "${PREVIOUS_RELEASE}" ]]; then
      echo "Cutover had not occurred; verifying the unchanged previous release." >&2
      if ! restore_runtime_env; then
        echo "CRITICAL: failed to restore the prior runtime environment." >&2
        exit 1
      fi
      if ! restore_systemd_units; then
        echo "CRITICAL: failed to restore the prior systemd units." >&2
        exit 1
      fi
    else
      echo "CRITICAL: current release changed unexpectedly; refusing to overwrite it during rollback." >&2
      exit 1
    fi

    if [[ "${prior_active_state}" == "inactive" ]]; then
      local observed_active=""
      run_ssh_capture observed_active "sudo systemctl is-active '${SERVICE_NAME}' 2>/dev/null || true" || true
      if [[ "${observed_active}" != "inactive" ]]; then
        echo "CRITICAL: rollback did not restore the previously inactive service state." >&2
      else
        echo "Rollback restored the previously inactive service; readiness probe skipped." >&2
        rollback_ready=1
      fi
    elif [[ -n "${PREVIOUS_REVISION}" ]]; then
      for _ in $(seq 1 15); do
        if run_ssh "env CYMPHOCTL_SERVICE_NAME='${SERVICE_NAME}' CYMPHOCTL_HEALTH_PORT='${APP_PORT}' CYMPHOCTL_APP_HOST='${DOMAIN}' CYMPHOCTL_HEALTH_VALIDATOR='${SOURCE_DIR}/bin/cympho-health-validator' '${SOURCE_DIR}/bin/cymphoctl' readiness --expect-revision '${PREVIOUS_REVISION}' >/dev/null"; then
          rollback_ready=1
          break
        fi
        sleep 2
      done
    else
      echo "CRITICAL: previous release has no valid revision manifest; rollback cannot be attested." >&2
    fi

    if [[ "${rollback_ready}" == "1" && "${prior_active_state}" == "inactive" ]]; then
      echo "Rollback inactive state verified." >&2
    elif [[ "${rollback_ready}" == "1" ]]; then
      echo "Rollback readiness verified at revision ${PREVIOUS_REVISION}." >&2
      echo "This verifies boot compatibility only; database migrations were not reversed." >&2
    else
      echo "CRITICAL: rollback did not become ready at its recorded revision." >&2
      emit_service_diagnostics "${PREVIOUS_REVISION}" "${PREVIOUS_RELEASE}/release-info.json"
    fi
  else
    if [[ "${current_target}" == "${RELEASE_DIR}" ]]; then
      echo "No previous release exists; stopping the failed first deployment." >&2
      if ! run_remote_script <<EOF
_sudo systemctl stop '${SERVICE_NAME}'
EOF
      then
        echo "CRITICAL: Failed to stop first deployment service; preserving recovery evidence." >&2
        exit 1
      fi
      if ! run_remote_script <<EOF
current=\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)
[ "\$current" = '${RELEASE_DIR}' ]
_sudo rm -f -- '${CURRENT_LINK}'
EOF
      then
        echo "CRITICAL: failed to remove first deployment current link; preserving recovery evidence." >&2
        exit 1
      fi
      if ! restore_runtime_env; then
        echo "CRITICAL: failed to restore the prior runtime environment." >&2
        exit 1
      fi
      if ! restore_systemd_units; then
        echo "CRITICAL: failed to restore the prior systemd units." >&2
        exit 1
      fi
      echo "CRITICAL: no previous release was available; service recovery is required." >&2
    elif [[ -n "${current_target}" ]]; then
      echo "CRITICAL: an unexpected current release exists; it was left unchanged." >&2
    else
      echo "Cutover had not occurred and no prior service state was changed." >&2
      if ! restore_runtime_env; then
        echo "CRITICAL: failed to restore the prior runtime environment." >&2
        exit 1
      fi
      if ! restore_systemd_units; then
        echo "CRITICAL: failed to restore the prior systemd units." >&2
        exit 1
      fi
    fi
  fi
  exit 1
}

step "Placing release at ${RELEASE_DIR}"
run_remote_script <<EOF || rollback_release "Failed to place release"
_sudo install -d -m 0700 -o root -g root ${RELEASE_DIR}
_sudo cp -a ${SOURCE_DIR}/_rel/. ${RELEASE_DIR}/
_sudo chown -R root:${APP_USER} ${RELEASE_DIR}
_sudo chmod -R u=rX,g=rX,o= ${RELEASE_DIR}
_sudo test "\$(_sudo readlink -f -- ${RELEASE_DIR})" = ${RELEASE_DIR}
_sudo test -z "\$(_sudo find ${RELEASE_DIR} -type l -print -quit)"
_sudo test -z "\$(_sudo find ${RELEASE_DIR} \\( ! -user root -o -perm /022 \\) -print -quit)"
_sudo test ! -L ${RELEASE_DIR}/releases/COOKIE
_sudo test -f ${RELEASE_DIR}/releases/COOKIE
_sudo chown root:${APP_USER} ${RELEASE_DIR}/releases/COOKIE
_sudo chmod 0440 ${RELEASE_DIR}/releases/COOKIE
EOF

step "Checking local agent isolation in the new release"
run_remote_script <<EOF || rollback_release "Local agent isolation check failed"
# Check the placed release's local agent sandbox before any migration or
# activation, as the service user with the unit's environment files, explicit
# environment and hardening (deploy/cympho.service). Only the check's own
# status lines are shown: other release output, such as a configuration error,
# can quote environment values, so it is dropped. Standard input is /dev/null
# so the check cannot read the rest of this script. A pass needs a zero exit
# and every status line of a passing check.
check_status=0
check_report=\$(_sudo systemd-run --wait --pipe --collect --quiet \
  --unit=cympho-isolation-check-${DEPLOY_NONCE} \
  --uid=${APP_USER} --gid=${APP_USER} \
  --working-directory=${RELEASE_DIR} \
  --property=RuntimeMaxSec=60s \
  --setenv=MIX_ENV=prod \
  --setenv=PORT=4000 \
  --setenv=RELEASE_TMP=/tmp \
  --setenv=HOME=/opt/cympho/claude-home \
  --setenv=CYMPHO_CLAUDE_COMMAND=/opt/cympho/bin/claude \
  --setenv=CYMPHO_CODEX_SSH_AUTH_SOCK=/run/cympho-git-agent/agent.sock \
  --setenv=CYMPHO_CODEX_KNOWN_HOSTS=/opt/cympho/claude-home/.ssh/known_hosts \
  --property=EnvironmentFile=${ENV_FILE} \
  --property=EnvironmentFile=-/etc/cympho-git.env \
  --property=LimitNOFILE=65536 \
  --property=NoNewPrivileges=true \
  --property=PrivateTmp=true \
  --property=ProtectSystem=strict \
  --property=ProtectHome=true \
  '--property=ReadWritePaths=/opt/cympho/data/uploads /opt/cympho/data/import-transfers /opt/cympho/claude-home' \
  ${RELEASE_DIR}/bin/${APP_NAME} eval 'Cympho.Release.check_local_cli_isolation!()' </dev/null 2>/dev/null |
  grep -a -x -E 'local isolation launcher: (ok|failed|bubblewrap not found)|local isolation (descriptors|process view): (ok|failed)|local isolation claude command: (ok|failed|not installed)|local agents: disabled') || check_status=\$?
[ -z "\$check_report" ] || printf '%s\n' "\$check_report"
check_passed='local isolation launcher: ok
local isolation descriptors: ok
local isolation process view: ok
local isolation claude command:'
[ "\$check_status" = 0 ]
# A web-only release must report exactly that its local agents are off; any
# other release must pass every isolation check. Neither admits the other.
if [ '${WEB_ONLY:-0}' = 1 ]; then
  [ "\$check_report" = 'local agents: disabled' ]
else
  [ "\$check_report" = "\$check_passed ok" ] || [ "\$check_report" = "\$check_passed not installed" ]
fi
EOF

step "Running database migrations"
run_remote_script <<EOF || rollback_release "Migrations failed"
# EnvironmentFile is parsed by systemd's non-shell grammar, matching the
# long-running service. No environment-file byte is executed as shell code.
_sudo systemd-run --wait --pipe --collect --quiet \
  --unit=cympho-migrate-${DEPLOY_NONCE} \
  --uid=${APP_USER} --gid=${APP_USER} \
  --property=EnvironmentFile=${ENV_FILE} \
  --property=PrivateTmp=true \
  --working-directory=${RELEASE_DIR} \
  --setenv=RELEASE_TMP=/tmp \
  ${RELEASE_DIR}/bin/${APP_NAME} eval 'Cympho.Release.migrate'
EOF

step "Activating release and restarting service"
run_remote_script <<EOF || rollback_release "Failed to activate/restart"
# readlink -f resolves a missing path to itself, so only resolve one that
# exists (or dangles); a first install has no current release.
observed_current=""
if _sudo test -e '${CURRENT_LINK}' || _sudo test -L '${CURRENT_LINK}'; then
  observed_current=\$(readlink -f ${CURRENT_LINK} 2>/dev/null || true)
fi
if [ "\$observed_current" != "${PREVIOUS_RELEASE}" ]; then
  echo "Current release changed after this deploy began; refusing a stale cutover." >&2
  exit 1
fi
if [ '${WEB_ONLY}' = 1 ]; then
  # ExecStop runs the stop command of the release that current names, and
  # every release has its own cookie, so the prior service is stopped while current still names it. The
  # synced marker makes old-link recovery restore the prior active state.
  snapshot='${UNIT_SNAPSHOT_DIR}'
  _sudo test ! -L "\$snapshot"
  _sudo test -d "\$snapshot"
  _sudo test ! -L "\$snapshot/service-reconcile"
  _sudo touch "\$snapshot/service-reconcile"
  _sudo sync -d "\$snapshot"
  [ "\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)" = "${PREVIOUS_RELEASE}" ] || {
    echo "Current release changed while the marker synced; refusing the switch." >&2
    exit 1
  }
  _sudo systemctl stop ${SERVICE_NAME}
  # An old ExecStop that exits nonzero leaves the stopped unit failed; accept
  # that only when systemd shows no process, job or populated cgroup.
  stop_state=\$(_sudo systemctl is-active ${SERVICE_NAME} 2>/dev/null || true)
  if [ "\$stop_state" != inactive ]; then
    cgroup=/sys/fs/cgroup/system.slice/${SERVICE_NAME}.service
    # Each probe must succeed and print exactly the expected value.
    show_is() { value=\$(_sudo systemctl show ${SERVICE_NAME} -p "\$1" --value) && [ "\$value" = "\$2" ]; }
    [ "\$stop_state" = failed ] &&
      show_is ActiveState failed && show_is SubState failed && show_is Result exit-code &&
      show_is MainPID 0 && show_is ControlPID 0 &&
      pending=\$(_sudo systemctl list-jobs --no-legend ${SERVICE_NAME}.service) && [ -z "\$pending" ] &&
      _sudo test -f /sys/fs/cgroup/system.slice/cgroup.controllers &&
      found=\$(_sudo find /sys/fs/cgroup/system.slice -maxdepth 1 -name ${SERVICE_NAME}.service -print) &&
      { [ -z "\$found" ] ||
        { [ "\$found" = "\$cgroup" ] &&
          events=\$(_sudo grep -x 'populated [01]' "\$cgroup/cgroup.events") && [ "\$events" = 'populated 0' ]; }; } || {
      echo "${SERVICE_NAME} did not stop; refusing the switch." >&2
      exit 1
    }
  fi
  # Inspect the stopped service's writable files by type only.
  _sudo test ! -L '${UPLOADS_DIR}'
  _sudo test -d '${UPLOADS_DIR}'
  odd=\$(_sudo find '${UPLOADS_DIR}' ! -type d ! \( -type f -links 1 \) -print -quit)
  [ -z "\$odd" ] || { echo "Uploads hold an entry that is not a directory or singly linked file." >&2; exit 1; }
  for entry in .cld:f .gitconfig:f .ssh:d .config:d .config/git:d; do
    path='${DEPLOY_ROOT}/claude-home/'"\${entry%:*}"
    if _sudo test -L "\$path"; then
      echo "Service home entry \${entry%:*} is a symlink; refusing the switch." >&2
      exit 1
    elif _sudo test -e "\$path" && ! _sudo test "-\${entry##*:}" "\$path"; then
      echo "Service home entry \${entry%:*} has an unexpected type; refusing the switch." >&2
      exit 1
    fi
  done
  observed_current=\$(readlink -- '${CURRENT_LINK}' 2>/dev/null || true)
  if [ "\$observed_current" != "${PREVIOUS_RELEASE}" ]; then
    echo "Current release changed while the service stopped; refusing the switch." >&2
    exit 1
  fi
fi
_sudo test ! -e '${CURRENT_LINK}.cympho-activate-${DEPLOY_NONCE}.tmp'
_sudo test ! -L '${CURRENT_LINK}.cympho-activate-${DEPLOY_NONCE}.tmp'
_sudo ln -s '${RELEASE_DIR}' '${CURRENT_LINK}.cympho-activate-${DEPLOY_NONCE}.tmp'
_sudo mv -fT -- '${CURRENT_LINK}.cympho-activate-${DEPLOY_NONCE}.tmp' '${CURRENT_LINK}'
if [ '${WEB_ONLY}' = 1 ]; then
  _sudo systemctl start ${SERVICE_NAME}
elif _sudo systemctl is-active --quiet ${SERVICE_NAME}; then
  _sudo systemctl restart ${SERVICE_NAME}
else
  _sudo systemctl start ${SERVICE_NAME}
fi
EOF

step "Attested readiness check (${LOCAL_READINESS_URL})"
deployed_main_pid=""
for _ in $(seq 1 15); do
  run_remote_script_capture deployed_main_pid <<EOF || true
pid_before=\$(_sudo systemctl show '${SERVICE_NAME}' -p MainPID --value)
case "\$pid_before" in ''|*[!0-9]*|0) exit 1 ;; esac
_sudo systemctl is-active --quiet '${SERVICE_NAME}'
sleep 1
pid_after=\$(_sudo systemctl show '${SERVICE_NAME}' -p MainPID --value)
[ "\$pid_after" = "\$pid_before" ]
_sudo systemctl is-active --quiet '${SERVICE_NAME}'
printf '%s' "\$pid_before"
EOF
  if [[ "${deployed_main_pid}" =~ ^[1-9][0-9]*$ ]]; then break; fi
  deployed_main_pid=""
  sleep 1
done
if [[ -z "${deployed_main_pid}" ]]; then
  rollback_release "Service did not establish a stable active MainPID"
fi

local_ok=0
for _ in $(seq 1 15); do
  if run_remote_script <<EOF
pid=\$(_sudo systemctl show '${SERVICE_NAME}' -p MainPID --value)
[ "\$pid" = '${deployed_main_pid}' ]
_sudo systemctl is-active --quiet '${SERVICE_NAME}'
env CYMPHOCTL_SERVICE_NAME='${SERVICE_NAME}' CYMPHOCTL_HEALTH_PORT='${APP_PORT}' CYMPHOCTL_APP_HOST='${DOMAIN}' CYMPHOCTL_HEALTH_VALIDATOR='${SOURCE_DIR}/bin/cympho-health-validator' '${SOURCE_DIR}/bin/cymphoctl' readiness --expect-revision '${BUILD_REVISION}' >/dev/null
_sudo systemctl is-active --quiet '${SERVICE_NAME}'
[ "\$(_sudo systemctl show '${SERVICE_NAME}' -p MainPID --value)" = "\$pid" ]
echo "Readiness accepted only while MainPID remains active: \$pid"
EOF
  then
    local_ok=1
    break
  fi
  sleep 2
done
if [[ "${local_ok}" != "1" ]]; then
  emit_service_diagnostics "${BUILD_REVISION}" "${RELEASE_DIR}/release-info.json"
  rollback_release "Service failed local health check"
fi
echo "Local health OK."

if [[ "${PROVISION}" == "1" ]]; then
step "Configuring nginx site + TLS (certbot) for ${DOMAIN}"
run_remote_script <<EOF || rollback_release "Failed to configure nginx/TLS"
site_avail=/etc/nginx/sites-available/${DOMAIN}
site_enabled=/etc/nginx/sites-enabled/${DOMAIN}

# Preserve any certbot-managed existing vhost. New installs start HTTP-only;
# certbot configures TLS for ${DOMAIN} after nginx accepts the config.
if ! _sudo test -f "\$site_avail"; then
  tmp=\$(mktemp)
  cat > "\$tmp" <<'NGX'
# __HOST__ -> Phoenix on 127.0.0.1:__PORT__ (managed by cympho deploy.sh)
server {
    listen 80;
    listen [::]:80;
    server_name __HOST__;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }

    client_max_body_size 25m;

    location / {
        proxy_pass http://127.0.0.1:__PORT__;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 86400;
        proxy_send_timeout 86400;
        proxy_buffering off;
    }

    access_log /var/log/nginx/cympho-access.log;
    error_log /var/log/nginx/cympho-error.log;
}
NGX
  sed -i "s|__HOST__|${DOMAIN}|g; s|__PORT__|${APP_PORT}|g" "\$tmp"
  _sudo install -m 0644 "\$tmp" "\$site_avail"
  rm -f "\$tmp"
fi

# Clean up legacy preview site symlink if present
_sudo rm -f "/etc/nginx/sites-enabled/preview.${DOMAIN}"

_sudo ln -sfn "\$site_avail" "\$site_enabled"
_sudo nginx -t
_sudo systemctl reload nginx

cert=/etc/letsencrypt/live/${DOMAIN}/fullchain.pem
cert_sans=""
if _sudo test -f "\$cert"; then
  cert_sans=\$(_sudo openssl x509 -in "\$cert" -noout -ext subjectAltName 2>/dev/null | grep -E -o 'DNS:[^, ]+' | sed 's/^DNS://' || true)
fi

if _sudo test -f "\$cert" && [ "\$cert_sans" = "${DOMAIN}" ]; then
  echo "Certificate already covers ${DOMAIN}."
else
  if _sudo test -f "\$cert"; then
    echo "Reconciling certificate to cover only ${DOMAIN}..."
    certbot_args="--cert-name ${DOMAIN}"
  else
    certbot_args=""
  fi

  if _sudo certbot --nginx \$certbot_args -d ${DOMAIN} --non-interactive --agree-tos -m ${CERTBOT_EMAIL} --redirect; then
    echo "Certificate now covers ${DOMAIN}."
  else
    echo "WARNING: certbot failed (DNS name must point here)." >&2
    echo "         Existing primary TLS remains intact; re-run after DNS propagates." >&2
  fi
fi
EOF
fi

step "Remote service status"
emit_service_diagnostics "${BUILD_REVISION}" "${RELEASE_DIR}/release-info.json"

step "Public attested readiness (${PUBLIC_READINESS_URL}) — TLS may take ~30s to settle"
public_ok=0
for _ in 1 2 3 4 5 6; do
  if public_readiness_matches; then public_ok=1; break; fi
  sleep 10
done
if [[ "${public_ok}" != "1" ]]; then
  emit_service_diagnostics "${BUILD_REVISION}" "${RELEASE_DIR}/release-info.json"
fi
if [[ "${public_ok}" == "1" ]]; then
  echo "Public HTTPS readiness verified at revision ${BUILD_REVISION}."
  # Logical commit happens before either best-effort evidence deletion so a
  # lost cleanup ACK cannot trigger rollback of a healthy deployment.
  unit_snapshot_to_delete="${UNIT_SNAPSHOT_ACTIVE}"
  env_snapshot_to_delete="${ENV_SNAPSHOT_ACTIVE}"
  UNIT_SNAPSHOT_ACTIVE=0
  ENV_SNAPSHOT_ACTIVE=0
  if [[ "${unit_snapshot_to_delete}" == "1" ]]; then
    commit_systemd_units force
  fi
  if [[ "${env_snapshot_to_delete}" == "1" ]]; then
    commit_runtime_env force
  fi
else
  rollback_release "Public readiness did not return the exact deployed revision at ${PUBLIC_READINESS_URL}"
fi

step "Pruning old releases (keeping 5 most recent after public validation)"
run_remote_script <<EOF || true
ls -1dt ${RELEASES_DIR}/*/ 2>/dev/null | tail -n +6 | while read -r d; do _sudo rm -rf "\$d"; done
EOF

echo
echo "Deployment complete: ${RELEASE_DIR}"
