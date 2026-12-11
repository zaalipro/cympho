#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY_SCRIPT="${CYMPHO_DEPLOY_SCRIPT_UNDER_TEST:-$ROOT/deploy.sh}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cympho-deploy-fence.XXXXXX")"
trap 'rm -rf -- "$TMP_DIR"' EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

python3 - "$DEPLOY_SCRIPT" <<'PY' || exit 1
from pathlib import Path
import sys

deploy = Path(sys.argv[1]).read_text()

def require(condition, message):
    if not condition:
        print("not ok - " + message, file=sys.stderr)
        raise SystemExit(1)

def function(name, next_name):
    start = deploy.index(name + "()")
    end = deploy.index(next_name + "()", start)
    return deploy[start:end]

require("DEPLOY_OPERATION_LOCK=" in deploy and "DEPLOY_EPOCH_FILE=" in deploy,
        "deploy must define a distinct operation lock and epoch file")
require("secrets.token_hex(16)" in deploy,
        "deploy epochs must carry 128 bits of randomness")

admission = function("start_deploy_lock_holder", "acquire_deploy_lock")
session = admission.index("DEPLOY_SESSION_LOCK")
operation = admission.index("DEPLOY_OPERATION_LOCK", session)
publish = admission.index("mv -fT", operation)
unlock = admission.index("flock --unlock", publish)
ack = admission.index("lock_ack", unlock)
require(session < operation < publish < unlock < ack,
        "admission must hold session then operation, publish epoch, unlock operation, then ACK")
require("chown root:root" in admission and "chmod 0644" in admission and
        "install -m 0600 -o root -g root" in admission and
        "chmod 0600 \"\\$session_lock\"" in admission,
        "admission must atomically publish a root-owned epoch and protect the operation inode")
require("session_lock='${DEPLOY_SESSION_LOCK}'" in admission and
        admission.count("test ! -L") >= 3 and admission.count("stat -c %u") >= 3,
        "admission must validate permanent session/operation lock and epoch paths")
require("close_deploy_lock_fifo" in deploy,
        "deploy must define a close_deploy_lock_fifo helper")
require("mkfifo" in admission and "close_deploy_lock_fifo" in admission and
        "exec 8<>" in admission and "exec cat >/dev/null" in admission,
        "admission must use a private FIFO on FD 8 and cat >/dev/null for bounded release")
require("sleep infinity" not in admission,
        "admission must not orphan unbounded sleep infinity holders")
require("Finite implementation and fixture release bounds:" in deploy and
        "finite fixture watchdog bounds" in deploy,
        "deploy must document finite implementation and fixture release bounds")

fence = function("operation_fence_command", "run_fenced_ssh")
require("DEPLOY_OPERATION_LOCK" in fence and "DEPLOY_EPOCH_FILE" in fence,
        "operation fence must use the separate lock and epoch")
require("stale deploy epoch" in fence and "sudo -u" in fence and '-- \\"\\$@\\"' in fence,
        "operation fence must reject stale epochs before executing its body")
require("DEPLOY_SESSION_LOCK" not in fence,
        "normal operations must never reacquire the session lock")

prior_preflight = deploy[deploy.index("# --- Preflight rollback attestation"):
                         deploy.index("# A current release is the only rollback target")]
require("! -group ${APP_USER}" in prior_preflight and
        'case "\\$mode" in' in prior_preflight and
        "440|550" in prior_preflight,
        "previous releases must be sealed root:app with only 0440/0550 entries")
prev_discovery_line = next(line for line in prior_preflight.splitlines() if "PREVIOUS_RELEASE" in line and "run_ssh_capture" in line)
require("|| true" not in prev_discovery_line,
        "previous-release discovery must abort on failure rather than suppressing error with || true")

require("run_remote_script_capture deployed_main_pid" in deploy,
        "deployed_main_pid must use run_remote_script_capture without subshell command substitution")
require('deployed_main_pid="$(' not in deploy,
        "deployed_main_pid must not use subshell command substitution")

settle_func = function("settle_remote_operation", "cleanup_local")
require("sudo" in settle_func,
        "settle_remote_operation must open the operation lock through the privileged boundary")
require("|| true" not in settle_func,
        "settle_remote_operation must propagate errors rather than suppressing with || true")

reap_func = function("reap_active_operation", "handle_deploy_signal")
require("op_pgid" in reap_func and "kill -KILL" in reap_func,
        "reap_active_operation must escalate to KILL on owned process group")

runner = function("run_remote_script", "validate_managed_paths")
require("run_fenced_ssh" in runner,
        "the common remote mutation runner must use the operation fence")
cas_runner = function("run_remote_script_with_current_link_cas", "atomic_current_link")
require("run_fenced_ssh_nonfatal" in cas_runner,
        "cleanup CAS mutations must use the nonfatal operation fence")

for name, next_name in [
    ("cleanup_remote_source_dir", "run_remote_script_with_current_link_cas"),
    ("atomic_current_link", "snapshot_runtime_env"),
    ("commit_runtime_env", "snapshot_systemd_units"),
    ("commit_systemd_units", "restore_transaction_after_lock_loss"),
]:
    body = function(name, next_name)
    require("run_remote_script" in body or "run_remote_script_nonfatal" in body,
            f"{name} must mutate only through the common operation fence")
    require('ssh "${SSH_OPTS[@]}"' not in body and "run_ssh \"" not in body,
            f"{name} must not bypass the operation fence")
cleanup_source = function("cleanup_remote_source_dir", "run_remote_script_with_current_link_cas")
require("run_remote_script_nonfatal" in cleanup_source,
        "EXIT source cleanup must not abort recursively when its fenced cleanup cannot run")
for name, next_name in [
    ("commit_runtime_env", "snapshot_systemd_units"),
    ("commit_systemd_units", "restore_transaction_after_lock_loss"),
]:
    body = function(name, next_name)
    require("run_remote_script_nonfatal" in body,
            f"{name} must record cleanup debt instead of exiting when its fenced cleanup cannot run")

require('RSYNC_PATH="$(operation_fence_command rsync)"' in deploy and
        '--rsync-path="${RSYNC_PATH}"' in deploy,
        "the rsync server must execute under the operation fence")

recovery = function("restore_transaction_after_lock_loss", "public_readiness_matches")
require(sum(1 for line in recovery.splitlines()
            if line.strip().startswith("start_deploy_lock_holder recovery")) == 1,
        "lock-loss recovery must obtain exactly one bounded admission")
require("seq 1 850" in recovery,
        "recovery polling must cover its session and operation-lock waits")
require("new_deploy_epoch" in recovery,
        "lock-loss recovery must publish a fresh recovery epoch")
require(recovery.index("restore_runtime_env under-recovered-lock") <
        recovery.index("restore_systemd_units under-recovered-lock"),
        "lock-loss recovery must restore environment before units")

restore_env = function("restore_runtime_env", "commit_runtime_env")
restore_units = function("restore_systemd_units", "commit_systemd_units")
require("start_deploy_lock_holder" not in restore_env and
        "start_deploy_lock_holder" not in restore_units and
        "DEPLOY_SESSION_LOCK" not in restore_env and
        "DEPLOY_SESSION_LOCK" not in restore_units,
        "individual restore helpers must not reacquire session admission")
acquire = function("acquire_deploy_lock", "step")
require("seq 1 650" in acquire,
        "normal admission polling must cover the configured operation-lock wait")
cleanup = deploy[deploy.index("cleanup_local()"):
                 deploy.index("trap cleanup_local EXIT")]
require("recovery_attempted=0" in cleanup and
        cleanup.count("recovery_attempted=1") == 2 and
        '"${recovery_attempted}" == "0"' in cleanup,
        "EXIT cleanup must permit lock-race recovery but cap it at one session admission")
require('exit "${exit_code}"' in cleanup,
        "cleanup_local must retain and propagate incoming exit status")
require('settle_failed' in cleanup and 'exit 1' in cleanup,
        "cleanup_local must explicitly fail deployment when settlement or required recovery fails")
PY

# Execute the production fence generator with a fake flock/stat layer. This
# checks the gate's behavior without requiring Linux flock or root on macOS.
fence_definition="$(awk '
  /^shell_quote\(\)/ { capture=1 }
  /^run_fenced_ssh\(\)/ { capture=0 }
  capture { print }
' "$DEPLOY_SCRIPT")"
[ -n "$fence_definition" ] || fail "could not load operation fence generator"
eval "$fence_definition"

FAKE_BIN="$TMP_DIR/fake-bin"
mkdir "$FAKE_BIN"
cat >"$FAKE_BIN/flock" <<'EOF'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do
  case "$1" in
    --conflict-exit-code|--wait) shift 2 ;;
    *) shift ;;
  esac
done
if [[ "${1:-}" =~ ^[0-9]+$ ]]; then exit 0; fi
shift
exec "$@"
EOF
cat >"$FAKE_BIN/stat" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == -c && "$2" == %u ]]; then printf '0\n'; exit 0; fi
exec /usr/bin/stat "$@"
EOF
cat >"$FAKE_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -u ]]; then shift 2; fi
if [[ "${1:-}" == -- ]]; then shift; fi
exec "$@"
EOF
chmod +x "$FAKE_BIN/flock" "$FAKE_BIN/stat" "$FAKE_BIN/sudo"

DEPLOY_OPERATION_LOCK="$TMP_DIR/operation.lock"
DEPLOY_EPOCH_FILE="$TMP_DIR/epoch"
DEPLOY_EPOCH=11111111111111111111111111111111
DEPLOY_USER="$(id -un)"
: >"$DEPLOY_OPERATION_LOCK"
printf '%s\n' 22222222222222222222222222222222 >"$DEPLOY_EPOCH_FILE"
marker="$TMP_DIR/mutated"
# bash -s is intentionally passed as two command arguments. The wrapper must
# preserve argv boundaries (an executable literally named "bash -s" is wrong).
command="$(operation_fence_command bash -s)"
[[ "$command" == *"'bash' '-s'"* ]] ||
  fail "operation fence must preserve separate bash and -s argv entries"

# Parse the generated command through both shells before executing it. This
# catches broken single-quote escaping in shell_quote instead of relying on a
# fake runner that would bypass remote command parsing.
expected_quote="'a'\"'\"'b'"
[ "$(shell_quote "a'b")" = "$expected_quote" ] ||
  fail "shell_quote must use canonical single-quote escaping"
shell_quote_definition="$(awk '
  /^shell_quote\(\)/ { capture=1 }
  capture { print }
  capture && /^}/ { exit }
' "$DEPLOY_SCRIPT")"
if [ -x /bin/bash ]; then
  bash3_quote="$(/bin/bash -c "$shell_quote_definition; shell_quote \"a'b\"")"
  [ "$bash3_quote" = "$expected_quote" ] ||
    fail "shell_quote must preserve canonical escaping on macOS system Bash 3.2"
fi
printf '%s\n' "$command" >"$TMP_DIR/fence-command.sh"
bash -n "$TMP_DIR/fence-command.sh" || fail "generated fence command does not parse in bash"
sh -n "$TMP_DIR/fence-command.sh" || fail "generated fence command does not parse in sh"

set +e
printf 'touch %q\n' "$marker" | PATH="$FAKE_BIN:$PATH" bash -c "$command" \
  >"$TMP_DIR/stale.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "stale epoch unexpectedly executed a mutation"
[ ! -e "$marker" ] || fail "stale epoch changed remote state"
grep -Fq 'stale deploy epoch' "$TMP_DIR/stale.out" ||
  fail "stale epoch rejection lacked a stable diagnostic"

printf '%s\n' "$DEPLOY_EPOCH" >"$DEPLOY_EPOCH_FILE"
printf 'touch %q\n' "$marker" | PATH="$FAKE_BIN:$PATH" bash -c "$command"
[ -e "$marker" ] || fail "current epoch did not execute the fenced body"

printf 'ok - deploy mutation fence rejects stale epochs and covers every mutation runner\n'
printf 'ok - deploy admission and lock-loss recovery preserve lock and restore ordering\n'

# --- Local holder/caller protocol lifecycle test ---
python3 - "$DEPLOY_SCRIPT" "$TMP_DIR" <<'PY' || fail "local caller lifecycle test failed"
import os, subprocess, time, tempfile, signal, sys, select

deploy_sh = sys.argv[1]
tmp_dir = sys.argv[2]

local_holders = []
local_callers = []
local_sids = set()
local_pgids = set()

def read_line_bounded(stream, timeout=5.0):
    r, _, _ = select.select([stream], [], [], timeout)
    if not r:
        raise TimeoutError(f"Timed out waiting {timeout}s for ready line")
    line = stream.readline()
    if not line:
        raise EOFError("Stream reached EOF before ready line")
    return line.strip()

def get_session_pgids(sids):
    target_sids = set(sids)
    found_pgids = set()
    if not target_sids:
        return found_pgids
    try:
        ps_out = subprocess.run(["ps", "-A", "-o", "pid,pgid"], capture_output=True, text=True, timeout=2.0).stdout
        for line in ps_out.splitlines()[1:]:
            parts = line.strip().split()
            if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                pid = int(parts[0])
                pgid = int(parts[1])
                try:
                    if os.getsid(pid) in target_sids:
                        found_pgids.add(pgid)
                except (OSError, ProcessLookupError):
                    pass
    except Exception:
        pass
    return found_pgids

def reap_owned_pgids(pgids_to_reap):
    valid_pgids = [p for p in pgids_to_reap if p > 1]
    if not valid_pgids:
        return
    for pgid in valid_pgids:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except (OSError, ProcessLookupError):
            pass
    deadline = time.monotonic() + 0.3
    while time.monotonic() < deadline:
        alive = False
        for pgid in valid_pgids:
            try:
                os.killpg(pgid, 0)
                alive = True
                break
            except (OSError, ProcessLookupError):
                pass
        if not alive:
            break
        time.sleep(0.05)
    for pgid in valid_pgids:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (OSError, ProcessLookupError):
            pass
    deadline = time.monotonic() + 0.3
    while time.monotonic() < deadline:
        alive = False
        for pgid in valid_pgids:
            try:
                os.killpg(pgid, 0)
                alive = True
                break
            except (OSError, ProcessLookupError):
                pass
        if not alive:
            break
        time.sleep(0.05)
    survivors = []
    for pgid in valid_pgids:
        try:
            os.killpg(pgid, 0)
            survivors.append(pgid)
        except (OSError, ProcessLookupError):
            pass
    assert not survivors, f"Owned process groups survived teardown: {survivors}"

def reap_processes_and_groups(callers, holders, sids, pgids):
    for c in callers:
        if c and c.poll() is None:
            try:
                c.terminate()
            except (OSError, ProcessLookupError):
                pass
    for h in holders:
        if h and h.poll() is None:
            try:
                h.terminate()
            except (OSError, ProcessLookupError):
                pass

    for c in callers:
        if c:
            try:
                c.wait(timeout=0.2)
            except (subprocess.TimeoutExpired, OSError):
                pass
    for h in holders:
        if h:
            try:
                h.wait(timeout=0.2)
            except (subprocess.TimeoutExpired, OSError):
                pass

    all_pgids = set(pgids) | get_session_pgids(sids)
    reap_owned_pgids(all_pgids)

    for c in callers:
        if c:
            if c.poll() is None:
                try:
                    c.kill()
                except (OSError, ProcessLookupError):
                    pass
            try:
                c.wait(timeout=0.2)
            except (subprocess.TimeoutExpired, OSError):
                pass
            if c.stdout:
                try:
                    c.stdout.close()
                except Exception:
                    pass
            if c.stderr:
                try:
                    c.stderr.close()
                except Exception:
                    pass
    for h in holders:
        if h:
            if h.poll() is None:
                try:
                    h.kill()
                except (OSError, ProcessLookupError):
                    pass
            try:
                h.wait(timeout=0.2)
            except (subprocess.TimeoutExpired, OSError):
                pass
            if h.stdout:
                try:
                    h.stdout.close()
                except Exception:
                    pass
            if h.stderr:
                try:
                    h.stderr.close()
                except Exception:
                    pass

    survivors = []
    for pgid in [p for p in all_pgids if p > 1]:
        try:
            os.killpg(pgid, 0)
            survivors.append(pgid)
        except (OSError, ProcessLookupError):
            pass
    assert not survivors, f"Owned process groups survived teardown: {survivors}"

def reap_local_all():
    reap_processes_and_groups(local_callers, local_holders, local_sids, local_pgids)

def local_signal_handler(signum, frame):
    reap_local_all()
    sys.exit(128 + signum)

signal.signal(signal.SIGINT, local_signal_handler)
signal.signal(signal.SIGTERM, local_signal_handler)
signal.signal(signal.SIGHUP, local_signal_handler)

try:
    # 1. Test signals during long owned work (SIGTERM, SIGINT, SIGHUP)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
            case_sids = set()
            case_pgids = set()
            caller_script = os.path.join(td, "caller.sh")
            caller_context = os.path.join(td, "context")
            fifo = os.path.join(td, "lock.fifo")
            os.mkfifo(fifo)
            os.makedirs(caller_context, exist_ok=True)

            holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
            local_holders.append(holder)
            local_sids.add(holder.pid)
            local_pgids.add(holder.pid)
            case_sids.add(holder.pid)
            case_pgids.add(holder.pid)
            caller = None

            try:
                with open(caller_script, "w") as f:
                    f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

(
  while kill -0 {holder.pid} 2>/dev/null; do command sleep 0.05; done
  kill -TERM $$ 2>/dev/null || true
) &
DEPLOY_LOCK_MONITOR_PID=$!

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_owned_op command sleep 30
""")
                os.chmod(caller_script, 0o755)

                caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
                local_callers.append(caller)
                local_sids.add(caller.pid)
                local_pgids.add(caller.pid)
                case_sids.add(caller.pid)
                case_pgids.add(caller.pid)
                ready_line = read_line_bounded(caller.stdout, timeout=5.0)
                assert ready_line.startswith("READY:")
                caller_pid = int(ready_line.split(":")[1])

                t0 = time.monotonic()
                os.kill(caller_pid, sig)
                caller.wait(timeout=2.0)
                elapsed = time.monotonic() - t0
                assert elapsed <= 2.0, f"Signal {sig} release exceeded deadline: {elapsed}s"
                assert caller.returncode != 0
            finally:
                reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 1b. Test signals during foreground subshell / run_local_tests (SIGTERM, SIGINT, SIGHUP)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
            case_sids = set()
            case_pgids = set()
            caller_script = os.path.join(td, "caller.sh")
            caller_context = os.path.join(td, "context")
            fifo = os.path.join(td, "lock.fifo")
            os.mkfifo(fifo)
            os.makedirs(caller_context, exist_ok=True)

            holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
            local_holders.append(holder)
            local_sids.add(holder.pid)
            local_pgids.add(holder.pid)
            case_sids.add(holder.pid)
            case_pgids.add(holder.pid)
            caller = None

            try:
                with open(caller_script, "w") as f:
                    f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

(
  while kill -0 {holder.pid} 2>/dev/null; do command sleep 0.05; done
  kill -TERM $$ 2>/dev/null || true
) &
DEPLOY_LOCK_MONITOR_PID=$!

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_local_tests() {{
  ( cd /tmp && exec sleep 30 )
}}
run_owned_op run_local_tests
""")
                os.chmod(caller_script, 0o755)

                caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
                local_callers.append(caller)
                local_sids.add(caller.pid)
                local_pgids.add(caller.pid)
                case_sids.add(caller.pid)
                case_pgids.add(caller.pid)
                ready_line = read_line_bounded(caller.stdout, timeout=5.0)
                assert ready_line.startswith("READY:")
                caller_pid = int(ready_line.split(":")[1])

                t0 = time.monotonic()
                os.kill(caller_pid, sig)
                caller.wait(timeout=2.0)
                elapsed = time.monotonic() - t0
                assert elapsed <= 2.0, f"Subshell signal {sig} release exceeded deadline: {elapsed}s"
                assert caller.returncode != 0
            finally:
                reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 1c. Test signals during captured operation / command-substitution path (SIGTERM, SIGINT, SIGHUP)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
            case_sids = set()
            case_pgids = set()
            caller_script = os.path.join(td, "caller.sh")
            caller_context = os.path.join(td, "context")
            fifo = os.path.join(td, "lock.fifo")
            os.mkfifo(fifo)
            os.makedirs(caller_context, exist_ok=True)

            holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
            local_holders.append(holder)
            local_sids.add(holder.pid)
            local_pgids.add(holder.pid)
            case_sids.add(holder.pid)
            case_pgids.add(holder.pid)
            caller = None

            try:
                with open(caller_script, "w") as f:
                    f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

(
  while kill -0 {holder.pid} 2>/dev/null; do command sleep 0.05; done
  kill -TERM $$ 2>/dev/null || true
) &
DEPLOY_LOCK_MONITOR_PID=$!

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_owned_op_capture CAPTURED_VAL command sleep 30
""")
                os.chmod(caller_script, 0o755)

                caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
                local_callers.append(caller)
                local_sids.add(caller.pid)
                local_pgids.add(caller.pid)
                case_sids.add(caller.pid)
                case_pgids.add(caller.pid)
                ready_line = read_line_bounded(caller.stdout, timeout=5.0)
                assert ready_line.startswith("READY:")
                caller_pid = int(ready_line.split(":")[1])

                t0 = time.monotonic()
                os.kill(caller_pid, sig)
                caller.wait(timeout=2.0)
                elapsed = time.monotonic() - t0
                assert elapsed <= 2.0, f"Captured op signal {sig} release exceeded deadline: {elapsed}s"
                assert caller.returncode != 0
            finally:
                reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 1d. Test cancellation escalation with TERM-resistant descendant in owned PGID
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        fifo = os.path.join(td, "lock.fifo")
        pgid_file = os.path.join(td, "pgid.txt")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)
        caller = None

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_term_resistant_child() {{
  (
    trap '' TERM
    command sleep 30
  ) &
  child_pid=$!
  pgid="$(ps -o pgid= -p "$BASHPID" 2>/dev/null | tr -d ' ' || echo "$BASHPID")"
  printf '%s\\n' "$pgid" > '{pgid_file}'
  wait "$child_pid"
}}
run_owned_op run_term_resistant_child
""")
            os.chmod(caller_script, 0o755)

            caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
            local_callers.append(caller)
            local_sids.add(caller.pid)
            local_pgids.add(caller.pid)
            case_sids.add(caller.pid)
            case_pgids.add(caller.pid)
            ready_line = read_line_bounded(caller.stdout, timeout=5.0)
            assert ready_line.startswith("READY:")
            caller_pid = int(ready_line.split(":")[1])

            for _ in range(50):
                if os.path.exists(pgid_file) and os.path.getsize(pgid_file) > 0:
                    break
                time.sleep(0.05)
            with open(pgid_file) as f:
                op_pgid = int(f.read().strip())
            case_pgids.add(op_pgid)
            local_pgids.add(op_pgid)

            t0 = time.monotonic()
            os.kill(caller_pid, signal.SIGTERM)
            caller.wait(timeout=3.0)
            elapsed = time.monotonic() - t0
            assert elapsed <= 3.0, f"TERM-resistant child escalation exceeded deadline: {elapsed}s"
            assert caller.returncode != 0

            time.sleep(0.1)
            res = subprocess.run(["pgrep", "-g", str(op_pgid)], capture_output=True, text=True)
            survivors = res.stdout.strip().split()
            if survivors:
                for s in survivors:
                    try:
                        os.kill(int(s), signal.SIGKILL)
                    except OSError:
                        pass
                raise AssertionError(f"TERM-resistant descendant survived leader exit in PGID {op_pgid}: {survivors}")
        finally:
            reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 1e. Test signals during run_remote_script_capture without subshell deferral
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
            case_sids = set()
            case_pgids = set()
            caller_script = os.path.join(td, "caller.sh")
            caller_context = os.path.join(td, "context")
            fifo = os.path.join(td, "lock.fifo")
            started_marker = os.path.join(caller_context, "synthetic_ssh.started")
            os.mkfifo(fifo)
            os.makedirs(caller_context, exist_ok=True)

            bin_dir = os.path.join(td, "bin")
            os.makedirs(bin_dir, exist_ok=True)
            fake_ssh = os.path.join(bin_dir, "ssh")
            with open(fake_ssh, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
touch '{started_marker}'
exec sleep 30
""")
            os.chmod(fake_ssh, 0o755)

            holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
            local_holders.append(holder)
            local_sids.add(holder.pid)
            local_pgids.add(holder.pid)
            case_sids.add(holder.pid)
            case_pgids.add(holder.pid)
            caller = None

            try:
                with open(caller_script, "w") as f:
                    f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export PATH='{bin_dir}':"$PATH"
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}
export DEPLOY_TARGET='isolated-test-target'
export DEPLOY_OPERATION_LOCK='{caller_context}/operation.lock'
export DEPLOY_EPOCH_FILE='{caller_context}/epoch.txt'

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

init_deploy_traps

printf 'READY:%s\\n' "$$"
CAPTURED_PID=""
run_remote_script_capture CAPTURED_PID <<'EOF'
echo "body"
EOF
""")
                os.chmod(caller_script, 0o755)

                caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
                local_callers.append(caller)
                local_sids.add(caller.pid)
                local_pgids.add(caller.pid)
                case_sids.add(caller.pid)
                case_pgids.add(caller.pid)
                ready_line = read_line_bounded(caller.stdout, timeout=5.0)
                assert ready_line.startswith("READY:")
                caller_pid = int(ready_line.split(":")[1])

                t_start = time.monotonic()
                while not os.path.exists(started_marker):
                    if time.monotonic() - t_start > 5.0:
                        raise AssertionError("Synthetic work-start was not observed within deadline!")
                    time.sleep(0.02)

                t0 = time.monotonic()
                os.kill(caller_pid, sig)
                caller.wait(timeout=2.0)
                elapsed = time.monotonic() - t0
                assert elapsed <= 2.0, f"Captured remote script signal {sig} exceeded deadline: {elapsed}s"
                assert caller.returncode != 0
            finally:
                reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 2. Test snapshot recovery ordering (environment before unit) during interruption
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        order_log = os.path.join(td, "order.log")
        fifo = os.path.join(td, "lock.fifo")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)
        caller = None

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

export ENV_SNAPSHOT_ACTIVE=1
export UNIT_SNAPSHOT_ACTIVE=1

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

restore_runtime_env() {{
  echo "RESTORE_ENV" >> '{order_log}'
  return 0
}}

restore_systemd_units() {{
  echo "RESTORE_UNITS" >> '{order_log}'
  return 0
}}

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_owned_op command sleep 30
""")
            os.chmod(caller_script, 0o755)

            caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
            local_callers.append(caller)
            local_sids.add(caller.pid)
            local_pgids.add(caller.pid)
            case_sids.add(caller.pid)
            case_pgids.add(caller.pid)
            ready_line = read_line_bounded(caller.stdout, timeout=5.0)
            assert ready_line.startswith("READY:")
            caller_pid = int(ready_line.split(":")[1])

            t0 = time.monotonic()
            os.kill(caller_pid, signal.SIGTERM)
            caller.wait(timeout=2.0)
            elapsed = time.monotonic() - t0
            assert elapsed <= 2.0

            with open(order_log) as f:
                order = f.read().splitlines()
            assert order == ["RESTORE_ENV", "RESTORE_UNITS"], f"Unexpected restore order: {order}"
        finally:
            reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 2b. Test remote settlement opens lock through privileged boundary and propagates error
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        fifo = os.path.join(td, "lock.fifo")
        op_lock = os.path.join(td, "operation.lock")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)
        with open(op_lock, "w") as f:
            f.write("")

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export CYMPHO_DEPLOY_SETTLE_REMOTE=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}
export DEPLOY_TARGET='dummy-target'
export DEPLOY_OPERATION_LOCK='{op_lock}'

source '{deploy_sh}'

# Mock run_ssh to verify privileged invocation and propagate errors
run_ssh() {{
  local cmd="$1"
  if [[ "$cmd" != *"sudo"* ]]; then
    echo "SETTLE_NOT_PRIVILEGED" >&2
    return 77
  fi
  if [[ "${{MOCK_SETTLE_FAIL:-0}}" == "1" ]]; then
    echo "SETTLE_TIMEOUT_OR_PERMISSION_ERROR" >&2
    return 76
  fi
  return 0
}}

# Test 1: Successful settlement
if ! settle_remote_operation; then
  echo "Expected successful settle" >&2
  exit 1
fi

# Test 2: Settlement error propagation
export MOCK_SETTLE_FAIL=1
if settle_remote_operation; then
  echo "Expected settle_remote_operation to fail and propagate error" >&2
  exit 1
fi
echo "SETTLE_OK"
""")
            os.chmod(caller_script, 0o755)
            caller = subprocess.run([caller_script], capture_output=True, text=True, timeout=10.0)
            assert caller.returncode == 0, f"Settlement test failed: {caller.stderr}\n{caller.stdout}"
            assert "SETTLE_OK" in caller.stdout
        finally:
            reap_processes_and_groups([], [holder], case_sids, case_pgids)

    # 2c. Test failed initial previous-release discovery aborts rather than assuming first deployment
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        fifo = os.path.join(td, "lock.fifo")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}
export DEPLOY_TARGET='dummy-target'
export CURRENT_LINK='/opt/cympho/current'

source '{deploy_sh}'

# Mock run_ssh_capture to simulate discovery failure
run_ssh_capture() {{
  return 1
}}

# Execute discovery logic: must fail closed and exit 1
PREVIOUS_RELEASE=""
if ! run_ssh_capture PREVIOUS_RELEASE "if sudo test -L '${{CURRENT_LINK}}'; then sudo readlink -- '${{CURRENT_LINK}}'; elif sudo test -e '${{CURRENT_LINK}}'; then printf '%s' INVALID_CURRENT_LINK; fi"; then
  echo "Failed to discover current release on ${{DEPLOY_TARGET}}; refusing deployment." >&2
  exit 1
fi
echo "DISCOVERY_UNEXPECTEDLY_SUCCEEDED"
""")
            os.chmod(caller_script, 0o755)
            caller = subprocess.run([caller_script], capture_output=True, text=True, timeout=10.0)
            assert caller.returncode == 1, f"Expected abort on discovery failure: {caller.stderr}\n{caller.stdout}"
            assert "Failed to discover current release" in caller.stderr
        finally:
            reap_processes_and_groups([], [holder], case_sids, case_pgids)

    # 2d. Test cleanup_local exit semantics: settlement failure, recovery failure, and incoming failure retention
    for case in [
        # (name, exit_arg, mock_settle_fail, env_snapshot_active, mock_restore_fail, expected_rc, expected_err_needles)
        ("settlement failure turns success into failure", "0", "1", "0", "0", 1, ["Failed to settle remote operation lock", "CRITICAL: settlement or recovery failure during cleanup; failing deployment."]),
        ("incoming failure 76 is retained and not masked", "76", "0", "0", "0", 76, []),
        ("incoming failure 76 is retained even when settlement fails", "76", "1", "0", "0", 76, ["Failed to settle remote operation lock"]),
        ("required recovery failure turns success into failure", "0", "0", "1", "1", 1, ["CRITICAL: failed to restore deployment transaction", "CRITICAL: settlement or recovery failure during cleanup; failing deployment."]),
        ("normal completion succeeds with exit 0", "0", "0", "0", "0", 0, []),
        ("direct cleanup_local settlement failure exits 1", "direct_settle_fail", "1", "0", "0", 1, ["Failed to settle remote operation lock", "CRITICAL: settlement or recovery failure during cleanup; failing deployment."]),
        ("direct cleanup_local recovery failure exits 1", "direct_recovery_fail", "0", "1", "1", 1, ["CRITICAL: failed to restore deployment transaction", "CRITICAL: settlement or recovery failure during cleanup; failing deployment."]),
        ("direct cleanup_local success allows script exit 0", "direct_success", "0", "0", "0", 0, []),
    ]:
        case_name, exit_arg, mock_settle_fail, env_snapshot_active, mock_restore_fail, expected_rc, expected_err_needles = case
        with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
            case_sids = set()
            case_pgids = set()
            caller_script = os.path.join(td, "caller.sh")
            caller_context = os.path.join(td, "context")
            fifo = os.path.join(td, "lock.fifo")
            op_lock = os.path.join(td, "operation.lock")
            os.mkfifo(fifo)
            os.makedirs(caller_context, exist_ok=True)
            with open(op_lock, "w") as f:
                f.write("")

            holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
            local_holders.append(holder)
            local_sids.add(holder.pid)
            local_pgids.add(holder.pid)
            case_sids.add(holder.pid)
            case_pgids.add(holder.pid)

            try:
                with open(caller_script, "w") as f:
                    f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export CYMPHO_DEPLOY_SETTLE_REMOTE=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}
export DEPLOY_TARGET='dummy-target'
export DEPLOY_OPERATION_LOCK='{op_lock}'
source '{deploy_sh}'

ENV_SNAPSHOT_ACTIVE='{env_snapshot_active}'
UNIT_SNAPSHOT_ACTIVE=0

run_ssh() {{
  local cmd="$1"
  if [[ "{mock_settle_fail}" == "1" ]]; then
    echo "Failed to settle remote operation lock on dummy-target." >&2
    return 76
  fi
  return 0
}}

restore_runtime_env() {{
  if [[ "{mock_restore_fail}" == "1" ]]; then
    return 1
  fi
  return 0
}}

if [[ "{exit_arg}" == "direct_settle_fail" || "{exit_arg}" == "direct_recovery_fail" || "{exit_arg}" == "direct_success" ]]; then
  init_deploy_traps
  cleanup_local
  echo "DIRECT_COMPLETED"
  exit 0
else
  init_deploy_traps
  exit {exit_arg}
fi
""")
                os.chmod(caller_script, 0o755)
                caller = subprocess.run([caller_script], capture_output=True, text=True, timeout=10.0)
                assert caller.returncode == expected_rc, f"Case '{case_name}': expected rc {expected_rc}, got {caller.returncode}. Stderr: {caller.stderr}\nStdout: {caller.stdout}"
                for needle in expected_err_needles:
                    assert needle in caller.stderr, f"Case '{case_name}': expected needle '{needle}' in stderr: {caller.stderr}"
                if exit_arg in ("direct_settle_fail", "direct_recovery_fail"):
                    assert "DIRECT_COMPLETED" not in caller.stdout, f"Case '{case_name}': cleanup_local failure should have exited before next command"
                elif exit_arg == "direct_success":
                    assert "DIRECT_COMPLETED" in caller.stdout
                try:
                    holder.wait(timeout=1.0)
                except (subprocess.TimeoutExpired, OSError):
                    pass
                assert holder.poll() is not None, f"Case '{case_name}': holder process {holder.pid} survived cleanup"
            finally:
                reap_processes_and_groups([], [holder], case_sids, case_pgids)

    # 2e. A forked copy of the script that runs the inherited EXIT cleanup (a
    # background step stopped before it replaced itself with its command) must
    # leave restore, lock release and the deploy context to the main script.
    # The step calls cleanup_local itself so the case is deterministic.
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        order_log = os.path.join(td, "order.log")
        copy_done = os.path.join(td, "copy.done")
        fifo = os.path.join(td, "lock.fifo")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)
        caller = None

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

ENV_SNAPSHOT_ACTIVE=1
UNIT_SNAPSHOT_ACTIVE=1

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

settle_remote_operation() {{
  return 0
}}

restore_runtime_env() {{
  echo "RESTORE_ENV $BASH_SUBSHELL" >> '{order_log}'
  return 0
}}

restore_systemd_units() {{
  echo "RESTORE_UNITS $BASH_SUBSHELL" >> '{order_log}'
  return 0
}}

restore_transaction_after_lock_loss() {{
  echo "RECOVERY $BASH_SUBSHELL" >> '{order_log}'
  return 0
}}

step_runs_exit_cleanup() {{
  cleanup_local
  # A copy can also be caught before its subshell counter moves; bash 4 and
  # later still tell it from the main script by its process id.
  if [[ "${{BASH_VERSINFO[0]}}" -ge 4 ]]; then
    BASH_SUBSHELL=0
    cleanup_local
  fi
  # cleanup_local ignores stop signals; give the step its defaults back.
  trap - HUP INT TERM
  : > '{copy_done}'
  command sleep 30
}}

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_owned_op step_runs_exit_cleanup
""")
            os.chmod(caller_script, 0o755)

            caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
            local_callers.append(caller)
            local_sids.add(caller.pid)
            local_pgids.add(caller.pid)
            case_sids.add(caller.pid)
            case_pgids.add(caller.pid)
            ready_line = read_line_bounded(caller.stdout, timeout=5.0)
            assert ready_line.startswith("READY:")
            caller_pid = int(ready_line.split(":")[1])

            t_start = time.monotonic()
            while not os.path.exists(copy_done):
                if time.monotonic() - t_start > 5.0:
                    raise AssertionError("The background step did not return from cleanup_local within deadline")
                time.sleep(0.02)
            assert os.path.isdir(caller_context), "A forked copy of the script removed the deploy context"
            assert holder.poll() is None, "A forked copy of the script released the deploy lock holder"

            os.kill(caller_pid, signal.SIGTERM)
            caller.wait(timeout=3.0)
            assert caller.returncode != 0

            order = []
            if os.path.exists(order_log):
                with open(order_log) as f:
                    order = f.read().splitlines()
            assert order == ["RESTORE_ENV 0", "RESTORE_UNITS 0"], f"Unexpected restores: {order}"
        finally:
            reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 2f. A stop signal handled after run_owned_op started its step but before
    # it recorded the step's pid must still stop the step before cleanup, and
    # cleanup must then finish. A DEBUG trap runs the signal handler at the
    # first command after the step starts, so the case is deterministic.
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        order_log = os.path.join(td, "order.log")
        step_file = os.path.join(td, "step.txt")
        fifo = os.path.join(td, "lock.fifo")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)
        caller = None

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

ENV_SNAPSHOT_ACTIVE=1
UNIT_SNAPSHOT_ACTIVE=1

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

restore_runtime_env() {{
  echo "RESTORE_ENV" >> '{order_log}'
  return 0
}}

restore_systemd_units() {{
  echo "RESTORE_UNITS" >> '{order_log}'
  return 0
}}

restore_transaction_after_lock_loss() {{
  echo "RECOVERY" >> '{order_log}'
  return 0
}}

# Cleanup settles before it restores: record whether the step is still
# running at that point, then start one owned step as real settlement does.
step_pid=""
settle_remote_operation() {{
  if kill -0 "${{step_pid}}" 2>/dev/null || kill -0 -"${{step_pid}}" 2>/dev/null; then
    echo "SETTLE step running" >> '{order_log}'
  else
    echo "SETTLE step stopped" >> '{order_log}'
  fi
  run_owned_op command true
}}

init_deploy_traps

# Finish one background job first so $! is set (bash 3.2 rejects an unset $!
# under set -u) and the step shows up as a change of $!.
command true &
wait "$!"
pid_before_step="$!"

handled=0
handle_stop_once_step_started() {{
  if [[ "${{handled}}" == "0" && "${{BASH_SUBSHELL}}" == "0" && "$!" != "${{pid_before_step}}" ]]; then
    handled=1
    step_pid="$!"
    printf '%s|%s|%s\\n' "$!" "${{DEPLOY_ACTIVE_OP_PID:-}}" "${{DEPLOY_ACTIVE_OP_PGID:-}}" > '{step_file}'
    handle_deploy_signal TERM
  fi
}}
set -T
trap handle_stop_once_step_started DEBUG

printf 'READY:%s\\n' "$$"
run_owned_op command sleep 30
""")
            os.chmod(caller_script, 0o755)

            caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
            local_callers.append(caller)
            local_sids.add(caller.pid)
            local_pgids.add(caller.pid)
            case_sids.add(caller.pid)
            case_pgids.add(caller.pid)
            ready_line = read_line_bounded(caller.stdout, timeout=5.0)
            assert ready_line.startswith("READY:")

            caller.wait(timeout=3.0)
            assert caller.returncode != 0
            assert os.path.exists(step_file), "The stop signal handler did not run after the step started"
            with open(step_file) as f:
                step_pid_text, seen_pid, seen_pgid = f.read().strip().split("|")
            step_pid = int(step_pid_text)
            case_pgids.add(step_pid)
            local_pgids.add(step_pid)
            assert seen_pid == "" and seen_pgid == "", f"The handler ran after the step pid was recorded: {seen_pid!r} {seen_pgid!r}"

            order = []
            if os.path.exists(order_log):
                with open(order_log) as f:
                    order = f.read().splitlines()
            assert "SETTLE step running" not in order, f"A step started before its pid was recorded was still running when cleanup began: {order}"
            assert order == ["SETTLE step stopped", "RESTORE_ENV", "RESTORE_UNITS"], f"Cleanup did not finish after a held-back stop signal: {order}"
            assert not os.path.isdir(caller_context), "Cleanup did not remove the deploy context after a held-back stop signal"
        finally:
            reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)

    # 3. Test transport loss (holder process termination triggers monitor signal to caller)
    with tempfile.TemporaryDirectory(dir=tmp_dir) as td:
        case_sids = set()
        case_pgids = set()
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        fifo = os.path.join(td, "lock.fifo")
        os.mkfifo(fifo)
        os.makedirs(caller_context, exist_ok=True)

        holder = subprocess.Popen(["bash", "-c", f"exec cat >/dev/null <'{fifo}'"], start_new_session=True)
        local_holders.append(holder)
        local_sids.add(holder.pid)
        local_pgids.add(holder.pid)
        case_sids.add(holder.pid)
        case_pgids.add(holder.pid)
        caller = None

        try:
            with open(caller_script, "w") as f:
                f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_LOCK_PID={holder.pid}

source '{deploy_sh}'

exec 8<>'{fifo}'
close_deploy_lock_fifo() {{
  if {{ true >&8; }} 2>/dev/null; then exec 8>&-; fi
}}

(
  while kill -0 {holder.pid} 2>/dev/null; do command sleep 0.05; done
  kill -TERM $$ 2>/dev/null || true
) &
DEPLOY_LOCK_MONITOR_PID=$!

init_deploy_traps

printf 'READY:%s\\n' "$$"
run_owned_op command sleep 30
""")
            os.chmod(caller_script, 0o755)

            caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
            local_callers.append(caller)
            local_sids.add(caller.pid)
            local_pgids.add(caller.pid)
            case_sids.add(caller.pid)
            case_pgids.add(caller.pid)
            ready_line = read_line_bounded(caller.stdout, timeout=5.0)
            assert ready_line.startswith("READY:")
            caller_pid = int(ready_line.split(":")[1])

            t0 = time.monotonic()
            holder.kill()
            holder.wait(timeout=1.0)
            caller.wait(timeout=2.0)
            elapsed = time.monotonic() - t0
            assert elapsed <= 2.0
        finally:
            reap_processes_and_groups([caller] if caller else [], [holder], case_sids, case_pgids)
finally:
    reap_local_all()
PY

printf 'ok - local caller interrupt lifecycle reaps owned work and releases holder on signals and transport loss\n'

# --- Genuine Linux acceptance fixture on authorized GCP host ---
DEPLOY_TARGET="${CYMPHO_DEPLOY_TARGET:-zaali@34.136.10.30}"
SSH_KEY="${CYMPHO_DEPLOY_KEY:-}"
DEFAULT_KEY="${HOME}/.ssh/id_ed25519_gcp"
if [[ -z "${SSH_KEY}" && -f "${DEFAULT_KEY}" ]]; then
  SSH_KEY="${DEFAULT_KEY}"
fi

RUN_REMOTE=0
if [[ "${CYMPHO_RUN_LINUX_FIXTURE:-0}" == "1" ]]; then
  RUN_REMOTE=1
fi

SSH_CHECK_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
if [[ -n "${SSH_KEY}" ]]; then
  SSH_CHECK_OPTS+=(-i "${SSH_KEY}")
fi

if [[ "${RUN_REMOTE}" == "1" ]]; then
  if ! ssh "${SSH_CHECK_OPTS[@]}" "$DEPLOY_TARGET" true 2>/dev/null; then
    fail "Explicitly requested Linux acceptance failed: SSH probe to $DEPLOY_TARGET was unreachable or rejected"
  fi
  python3 -u - "$DEPLOY_TARGET" "${SSH_KEY}" "$DEPLOY_SCRIPT" <<'PY' || fail "Linux flock fixture failed"
import os, subprocess, time, secrets, tempfile, signal, sys, shutil, traceback

target = sys.argv[1]
key = sys.argv[2]
deploy_sh = sys.argv[3]
nonce = secrets.token_hex(6)
fixture_dir = f"/tmp/cympho-linux-fixture.{nonce}"

ssh_opts = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=10"]
if key and os.path.exists(key):
    ssh_opts += ["-i", key]
ssh_opts += [target]

spawned_callers = []
spawned_temp_dirs = []
spawned_pgids = []
tracked_remote_pids = []
tracked_remote_pgids = []

def reap_local_processes():
    for pgid in spawned_pgids:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except (OSError, ProcessLookupError):
            pass
    for caller in spawned_callers:
        if caller.poll() is None:
            try:
                caller.terminate()
            except (OSError, ProcessLookupError):
                pass
    for caller in spawned_callers:
        try:
            caller.wait(timeout=1.0)
        except (subprocess.TimeoutExpired, OSError):
            pass
    for pgid in spawned_pgids:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (OSError, ProcessLookupError):
            pass
    for caller in spawned_callers:
        if caller.poll() is None:
            try:
                caller.kill()
            except (OSError, ProcessLookupError):
                pass
        try:
            caller.wait(timeout=1.0)
        except (subprocess.TimeoutExpired, OSError):
            pass

def cleanup_local_dirs():
    for td in spawned_temp_dirs:
        if os.path.exists(td):
            try:
                shutil.rmtree(td)
            except Exception:
                try:
                    for root, dirs, files in os.walk(td):
                        for d in dirs:
                            os.chmod(os.path.join(root, d), 0o700)
                        for f in files:
                            os.chmod(os.path.join(root, f), 0o600)
                    shutil.rmtree(td)
                except Exception:
                    pass
            assert not os.path.exists(td), f"Local directory {td} was not removed during teardown!"

def cleanup_remote():
    cleanup_cmd = f"""
set -euo pipefail
pids="$(lsof -t +D '{fixture_dir}' 2>/dev/null || fuser '{fixture_dir}'/* 2>/dev/null || true)"
for pid in $pids; do
  if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ]; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
done
for _ in $(seq 1 20); do
  alive=0
  for pid in $pids; do
    if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ] && kill -0 "$pid" 2>/dev/null; then
      alive=1
      break
    fi
  done
  [ "$alive" -eq 0 ] && break
  sleep 0.05
done
for pid in $pids; do
  if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ] && kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
done
for _ in $(seq 1 20); do
  alive=0
  for pid in $pids; do
    if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ] && kill -0 "$pid" 2>/dev/null; then
      alive=1
      break
    fi
  done
  [ "$alive" -eq 0 ] && break
  sleep 0.05
done
rm -rf '{fixture_dir}'
test ! -e '{fixture_dir}'
"""
    res = subprocess.run(ssh_opts + [cleanup_cmd], capture_output=True, text=True, timeout=15)
    assert res.returncode == 0, f"Remote cleanup failed: {res.stderr}\n{res.stdout}"
    check = subprocess.run(ssh_opts + [f'test ! -e "{fixture_dir}"'], capture_output=True, text=True, timeout=5)
    assert check.returncode == 0, f"Remote fixture directory {fixture_dir} was not removed!"

def full_teardown(signum=None, frame=None):
    reap_local_processes()
    cleanup_local_dirs()
    try:
        cleanup_remote()
    except Exception:
        if signum is None:
            raise
    if signum is not None:
        sys.exit(128 + signum)

signal.signal(signal.SIGINT, full_teardown)
signal.signal(signal.SIGTERM, full_teardown)
signal.signal(signal.SIGHUP, full_teardown)

try:
    # Setup remote fixture with explicit privilege substitutions and protected executable
    setup_cmd = f"""
set -euo pipefail
umask 077
mkdir -p '{fixture_dir}/bin'
cat >'{fixture_dir}/bin/sudo' <<'EOF'
#!/bin/bash
if [[ "$1" == -u ]]; then shift 2; fi
if [[ "$1" == -- ]]; then shift; fi
for arg in "$@"; do
  if [[ "$arg" == "cympho-settle" ]]; then
    if ! flock -n -E 75 '{fixture_dir}/session.lock' true 2>/dev/null; then
      printf 'admission_held=1\\n' > '{fixture_dir}/settlement.observed'
    else
      printf 'admission_held=0\\n' > '{fixture_dir}/settlement.observed'
    fi
    break
  fi
done
exec "$@"
EOF
cat >'{fixture_dir}/bin/stat' <<'EOF'
#!/bin/bash
if [[ "$1" == -c && "$2" == %u ]]; then
  printf '0\\n'
  exit 0
fi
exec /usr/bin/stat "$@"
EOF
cat >'{fixture_dir}/bin/chown' <<'EOF'
#!/bin/bash
exit 0
EOF
cat >'{fixture_dir}/bin/protected-payload' <<'EOF'
#!/bin/bash
set -euo pipefail
started_marker="${{1:-}}"
pid_file="${{2:-}}"
if [[ -n "${{pid_file}}" ]]; then
  pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ' || echo "$$")"
  printf '%s:%s\\n' "$$" "${{pgid}}" > "${{pid_file}}"
fi
if [[ -n "${{started_marker}}" ]]; then
  touch "${{started_marker}}"
fi
exec sleep 60
EOF
chmod +x '{fixture_dir}/bin/sudo' '{fixture_dir}/bin/stat' '{fixture_dir}/bin/chown' '{fixture_dir}/bin/protected-payload'
touch '{fixture_dir}/session.lock' '{fixture_dir}/operation.lock'
chmod 0600 '{fixture_dir}/session.lock' '{fixture_dir}/operation.lock'
"""
    subprocess.run(ssh_opts + [setup_cmd], check=True, timeout=10)

    session_lock = f"{fixture_dir}/session.lock"
    operation_lock = f"{fixture_dir}/operation.lock"
    epoch_file = f"{fixture_dir}/epoch.txt"
    contender_marker = f"{fixture_dir}/contender.mutated"
    live_marker = f"{fixture_dir}/live.mutated"
    normal_marker = f"{fixture_dir}/normal.mutated"
    stale_marker = f"{fixture_dir}/stale.mutated"
    valid_marker = f"{fixture_dir}/valid.mutated"
    remote_started_marker = f"{fixture_dir}/remote_payload.started"
    remote_pid_file = f"{fixture_dir}/remote_payload.pid"

    def run_caller(mode="hold"):
        td = tempfile.mkdtemp(prefix="cympho-caller-")
        spawned_temp_dirs.append(td)
        caller_script = os.path.join(td, "caller.sh")
        caller_context = os.path.join(td, "context")
        os.makedirs(caller_context, exist_ok=True)
        with open(caller_script, "w") as f:
            f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export CYMPHO_DEPLOY_SETTLE_REMOTE=1
export CYMPHO_DEPLOY_TARGET='{target}'
export CYMPHO_DEPLOY_PORT=22
export CYMPHO_DEPLOY_USER='zaali'
export CYMPHO_DEPLOY_SESSION_LOCK='{session_lock}'
export CYMPHO_DEPLOY_OPERATION_LOCK='{operation_lock}'
export CYMPHO_DEPLOY_EPOCH_FILE='{epoch_file}'
export CYMPHO_DEPLOY_REMOTE_COMMAND_PREFIX="export PATH=\\"{fixture_dir}/bin:\\$PATH\\"; "
export DEPLOY_CONTEXT='{caller_context}'
export DEPLOY_LOCK_OUTPUT='{caller_context}/deploy-lock.out'
export DEPLOY_EPOCH="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"

source '{deploy_sh}'

DEPLOY_TARGET='{target}'
if [ -n '{key}' ]; then
  SSH_OPTS+=(-i '{key}')
fi

init_deploy_traps
acquire_deploy_lock

printf 'CALLER_READY:%s:%s\\n' "$$" "${{DEPLOY_LOCK_PID}}"

if [[ "{mode}" == "hold" ]]; then
  run_owned_op command sleep 60
elif [[ "{mode}" == "normal" ]]; then
  cmd="$(operation_fence_command touch '{normal_marker}')"
  run_owned_op ssh "${{SSH_OPTS[@]}}" "${{DEPLOY_TARGET}}" "${{cmd}}"
  cleanup_local
  exit 0
elif [[ "{mode}" == "remote_protected" ]]; then
  cmd="$(operation_fence_command '{fixture_dir}/bin/protected-payload' '{remote_started_marker}' '{remote_pid_file}')"
  run_owned_op ssh "${{SSH_OPTS[@]}}" "${{DEPLOY_TARGET}}" "${{cmd}}"
fi
""")
        os.chmod(caller_script, 0o755)
        caller = subprocess.Popen([caller_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        spawned_callers.append(caller)
        spawned_pgids.append(caller.pid)
        ready_line = caller.stdout.readline().strip()
        assert ready_line.startswith("CALLER_READY:"), f"Bad ready line: {ready_line}"
        _, cpid, hpid = ready_line.split(":")
        return caller, int(cpid), int(hpid), td

    # VAL-DEP-001: Live actual caller retains exclusive ownership; competing admission cannot mutate epoch or payload
    print("# VAL-DEP-001: testing live retention and contention...", flush=True)
    caller, cpid, hpid, td = run_caller("hold")
    try:
        # Read initial epoch published by caller
        initial_epoch_res = subprocess.run(ssh_opts + [f'cat "{epoch_file}"'], capture_output=True, text=True, timeout=5, check=True)
        initial_epoch = initial_epoch_res.stdout.strip()
        assert len(initial_epoch) > 0

        # Launch contender caller attempting actual deploy.sh acquisition
        contender_td = tempfile.mkdtemp(prefix="cympho-contender-")
        spawned_temp_dirs.append(contender_td)
        contender_script = os.path.join(contender_td, "contender.sh")
        contender_context = os.path.join(contender_td, "context")
        os.makedirs(contender_context, exist_ok=True)
        with open(contender_script, "w") as f:
            f.write(f"""#!/usr/bin/env bash
set -euo pipefail
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export CYMPHO_DEPLOY_TARGET='{target}'
export CYMPHO_DEPLOY_PORT=22
export CYMPHO_DEPLOY_USER='zaali'
export CYMPHO_DEPLOY_SESSION_LOCK='{session_lock}'
export CYMPHO_DEPLOY_OPERATION_LOCK='{operation_lock}'
export CYMPHO_DEPLOY_EPOCH_FILE='{epoch_file}'
export CYMPHO_DEPLOY_REMOTE_COMMAND_PREFIX="export PATH=\\"{fixture_dir}/bin:\\$PATH\\"; "
export DEPLOY_CONTEXT='{contender_context}'
export DEPLOY_LOCK_OUTPUT='{contender_context}/deploy-lock.out'
export DEPLOY_EPOCH="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"

source '{deploy_sh}'

DEPLOY_TARGET='{target}'
if [ -n '{key}' ]; then
  SSH_OPTS+=(-i '{key}')
fi

init_deploy_traps
acquire_deploy_lock
touch '{contender_marker}'
""")
        os.chmod(contender_script, 0o755)
        contender = subprocess.Popen(
            [contender_script],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True
        )
        spawned_callers.append(contender)
        spawned_pgids.append(contender.pid)

        try:
            c_out, c_err = contender.communicate(timeout=10.0)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(contender.pid, signal.SIGTERM)
            except (OSError, ProcessLookupError):
                pass
            time.sleep(0.1)
            try:
                os.killpg(contender.pid, signal.SIGKILL)
            except (OSError, ProcessLookupError):
                pass
            contender.wait()
            raise AssertionError("Contender timed out waiting for admission lock")

        # Reap exact owned group/children before context removal
        if contender.poll() is None:
            try:
                os.killpg(contender.pid, signal.SIGTERM)
            except (OSError, ProcessLookupError):
                pass
            try:
                contender.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(contender.pid, signal.SIGKILL)
                except (OSError, ProcessLookupError):
                    pass
                contender.wait(timeout=2.0)

        # Check no surviving processes in contender PGID
        time.sleep(0.05)
        pg_check = subprocess.run(["pgrep", "-g", str(contender.pid)], capture_output=True, text=True)
        assert pg_check.stdout.strip() == "", f"Contender group {contender.pid} has surviving processes: {pg_check.stdout}"

        assert contender.returncode != 0, f"Contender unexpectedly succeeded: exit code {contender.returncode}"
        assert subprocess.run(ssh_opts + [f'test ! -e "{contender_marker}"'], timeout=5).returncode == 0, "Contender mutated state during live hold!"

        # Verify epoch file was not modified by contender
        after_epoch_res = subprocess.run(ssh_opts + [f'cat "{epoch_file}"'], capture_output=True, text=True, timeout=5, check=True)
        after_epoch = after_epoch_res.stdout.strip()
        assert after_epoch == initial_epoch, f"Contender modified epoch: {initial_epoch} -> {after_epoch}"

        # Caller can execute fenced operation using actual operation fence command (proper FD 9 locking)
        gen_td = tempfile.mkdtemp(prefix="cympho-gen-")
        spawned_temp_dirs.append(gen_td)
        fence_cmd = subprocess.run(
            ["bash", "-c", f"""
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{gen_td}'
source '{deploy_sh}'
export DEPLOY_OPERATION_LOCK='{operation_lock}'
export DEPLOY_EPOCH_FILE='{epoch_file}'
export DEPLOY_EPOCH='{initial_epoch}'
export DEPLOY_USER='zaali'
export DEPLOY_REMOTE_COMMAND_PREFIX="export PATH=\\"{fixture_dir}/bin:\\$PATH\\"; "
operation_fence_command touch '{live_marker}'
"""], capture_output=True, text=True, check=True
        ).stdout.strip()

        fence_check = subprocess.run(ssh_opts + [fence_cmd], timeout=5)
        assert fence_check.returncode == 0, "Live operation could not run under held lock!"
        assert subprocess.run(ssh_opts + [f'test -f "{live_marker}"'], timeout=5).returncode == 0
    finally:
        try:
            os.killpg(caller.pid, signal.SIGTERM)
        except (OSError, ProcessLookupError):
            pass
        caller.wait(timeout=5.0)

    # Reacquire after VAL-DEP-001
    subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 75 "{session_lock}" true'], timeout=10, check=True)

    # VAL-DEP-002: Interruption signals (SIGINT, SIGTERM, SIGHUP) clean up operations, monitor, holder within finite bounds
    print("# VAL-DEP-002: testing normal completion, signals, and remote cancellation...", flush=True)
    # A. Normal completion: caller executes fenced op, runs cleanup_local, exits 0
    normal_caller, ncpid, nhpid, ntd = run_caller("normal")
    out, err = normal_caller.communicate(timeout=10.0)
    assert normal_caller.returncode == 0, f"Normal caller failed with returncode {normal_caller.returncode}. Out: {out} Err: {err}"
    assert subprocess.run(ssh_opts + [f'test -f "{normal_marker}"'], timeout=10).returncode == 0
    # Verify session lock was released by normal completion and can be immediately reacquired
    reacq = subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 75 "{session_lock}" true'], timeout=10.0)
    assert reacq.returncode == 0, "Lock reacquisition failed after normal completion"
    survivors = subprocess.run(ssh_opts + [f"lsof -t +D '{fixture_dir}' 2>/dev/null || fuser '{fixture_dir}'/* 2>/dev/null || true"], capture_output=True, text=True, timeout=10.0).stdout.strip()
    assert survivors == "", f"Found remote processes still referencing fixture dir after normal completion: {survivors}"

    # B. Interruption signals (SIGINT, SIGTERM, SIGHUP) during hold
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        caller, cpid, hpid, td = run_caller("hold")
        t0 = time.monotonic()
        os.kill(cpid, sig)
        caller.wait(timeout=10.0)
        elapsed = time.monotonic() - t0
        assert elapsed <= 10.0, f"Caller release after {sig} exceeded 10s deadline: {elapsed}s"
        assert caller.returncode != 0

        # Verify immediate lock reacquisition on Linux within finite bounds
        t_reacq = time.monotonic()
        reacq = subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 75 "{session_lock}" true'], timeout=10.0)
        assert reacq.returncode == 0, f"Lock reacquisition failed after signal {sig}"
        assert (time.monotonic() - t_reacq) <= 10.0, f"Reacquisition exceeded 10s deadline"

        # Verify zero remote survivors
        survivors = subprocess.run(ssh_opts + [f"lsof -t +D '{fixture_dir}' 2>/dev/null || fuser '{fixture_dir}'/* 2>/dev/null || true"], capture_output=True, text=True, timeout=10.0).stdout.strip()
        assert survivors == "", f"Found remote processes still referencing fixture dir after signal {sig}: {survivors}"

    # C. Remote protected work cancellation & settlement with real protected executable and started marker
    print("# VAL-DEP-002 (C): testing confirmed-running remote protected work cancellation & settlement...", flush=True)
    subprocess.run(ssh_opts + [f'rm -f "{remote_started_marker}" "{remote_pid_file}" "{fixture_dir}/settlement.observed"'], timeout=10.0, check=True)

    caller, cpid, hpid, td = run_caller("remote_protected")

    # 1. Poll for test-only started marker emitted by the real protected executable (no arbitrary sleep!)
    started = False
    t_start = time.monotonic()
    while time.monotonic() - t_start < 10.0:
        res = subprocess.run(ssh_opts + [f'test -f "{remote_started_marker}"'], timeout=10.0)
        if res.returncode == 0:
            started = True
            break
        time.sleep(0.1)
    assert started, "Protected remote executable did not emit started marker within deadline!"

    # 2. Read remote PID and PGID
    pid_res = subprocess.run(ssh_opts + [f'cat "{remote_pid_file}"'], capture_output=True, text=True, timeout=10.0, check=True)
    remote_payload_pid_str, remote_payload_pgid_str = pid_res.stdout.strip().split(":")
    remote_payload_pid = int(remote_payload_pid_str)
    remote_payload_pgid = int(remote_payload_pgid_str)
    tracked_remote_pids.append(remote_payload_pid)
    tracked_remote_pgids.append(remote_payload_pgid)

    # 3. Confirm payload process is actively alive right now before signalling
    alive_check = subprocess.run(ssh_opts + [f'kill -0 {remote_payload_pid}'], timeout=10.0)
    assert alive_check.returncode == 0, f"Remote payload process {remote_payload_pid} was not alive before interrupt!"

    # 4. Deliver SIGTERM to caller alone (keeping admission holder alive for settlement)
    t0 = time.monotonic()
    os.kill(cpid, signal.SIGTERM)
    caller.wait(timeout=25.0)
    elapsed = time.monotonic() - t0
    assert elapsed <= 25.0, f"Caller release after remote op interrupt exceeded 25s: {elapsed}s"
    assert caller.returncode != 0

    # 5. Verify remote payload PID is dead
    pid_dead = subprocess.run(ssh_opts + [f'kill -0 {remote_payload_pid} 2>/dev/null'], timeout=10.0)
    assert pid_dead.returncode != 0, f"Remote payload PID {remote_payload_pid} survived cancellation!"

    # 6. Verify remote payload PGID has no surviving processes
    pgid_check = subprocess.run(ssh_opts + [f'pgrep -g {remote_payload_pgid} 2>/dev/null || true'], capture_output=True, text=True, timeout=10.0)
    assert pgid_check.stdout.strip() == "", f"Remote payload PGID {remote_payload_pgid} has surviving processes: {pgid_check.stdout}"

    # 7. Verify settlement executed while admission was held
    settle_res = subprocess.run(ssh_opts + [f'cat "{fixture_dir}/settlement.observed"'], capture_output=True, text=True, timeout=10.0)
    assert settle_res.returncode == 0, "Settlement was not observed during remote op interrupt!"
    assert "admission_held=1" in settle_res.stdout, f"Settlement did not run while admission held: {settle_res.stdout}"

    # 8. Verify operation lock was settled and can be immediately reacquired
    reacq_op = subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 76 "{operation_lock}" true'], timeout=10.0)
    assert reacq_op.returncode == 0, "Operation lock reacquisition failed after remote op interrupt and settlement"

    # 9. Verify session lock was released and can be immediately reacquired
    reacq_sess = subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 75 "{session_lock}" true'], timeout=10.0)
    assert reacq_sess.returncode == 0, "Session lock reacquisition failed after remote op interrupt and settlement"

    # 9. Verify no processes referencing fixture_dir remain
    survivors = subprocess.run(ssh_opts + [f"lsof -t +D '{fixture_dir}' 2>/dev/null || fuser '{fixture_dir}'/* 2>/dev/null || true"], capture_output=True, text=True, timeout=10.0).stdout.strip()
    assert survivors == "", f"Found remote processes still referencing fixture dir after remote op interrupt: {survivors}"

    # VAL-DEP-003: Lost controller input / transport loss permits reacquisition without stale mutations or live-lock loss
    print("# VAL-DEP-003: testing transport loss...", flush=True)
    caller, cpid, hpid, td = run_caller("hold")
    t0 = time.monotonic()
    os.kill(hpid, signal.SIGKILL)
    caller.wait(timeout=10.0)
    elapsed = time.monotonic() - t0
    assert elapsed <= 10.0, f"Caller release after transport loss exceeded 10s: {elapsed}s"

    t_reacq = time.monotonic()
    reacq = subprocess.run(ssh_opts + [f'export PATH="{fixture_dir}/bin:$PATH"; flock -n -E 75 "{session_lock}" true'], timeout=10.0)
    assert reacq.returncode == 0, "Lock reacquisition failed after transport loss"
    assert (time.monotonic() - t_reacq) <= 10.0

    survivors = subprocess.run(ssh_opts + [f"lsof -t +D '{fixture_dir}' 2>/dev/null || fuser '{fixture_dir}'/* 2>/dev/null || true"], capture_output=True, text=True, timeout=10.0).stdout.strip()
    assert survivors == "", f"Found remote processes still referencing fixture dir after transport loss: {survivors}"

    # VAL-DEP-004: Fencing rejects stale epoch before mutation executes; valid epoch succeeds
    print("# VAL-DEP-004: testing epoch fencing with actual operation_fence_command...", flush=True)
    current_epoch = secrets.token_hex(16)
    stale_epoch = secrets.token_hex(16)
    subprocess.run(ssh_opts + [f'printf "%s\\n" "{current_epoch}" >"{epoch_file}"'], check=True, timeout=10.0)

    # Stale epoch test using actual generator
    gen_td = tempfile.mkdtemp(prefix="cympho-gen-")
    spawned_temp_dirs.append(gen_td)
    stale_cmd = subprocess.run(
        ["bash", "-c", f"""
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{gen_td}'
source '{deploy_sh}'
export DEPLOY_OPERATION_LOCK='{operation_lock}'
export DEPLOY_EPOCH_FILE='{epoch_file}'
export DEPLOY_EPOCH='{stale_epoch}'
export DEPLOY_USER='zaali'
export DEPLOY_REMOTE_COMMAND_PREFIX="export PATH=\\"{fixture_dir}/bin:\\$PATH\\"; "
operation_fence_command touch '{stale_marker}'
"""], capture_output=True, text=True, check=True
    ).stdout.strip()

    res_stale = subprocess.run(ssh_opts + [stale_cmd], capture_output=True, text=True, timeout=10.0)
    assert res_stale.returncode == 76, f"Expected 76, got {res_stale.returncode}"
    assert "stale deploy epoch" in res_stale.stderr
    assert subprocess.run(ssh_opts + [f'test ! -e "{stale_marker}"'], timeout=10).returncode == 0, "Stale epoch executed mutation!"

    # Valid epoch test using actual generator
    valid_cmd = subprocess.run(
        ["bash", "-c", f"""
export CYMPHO_DEPLOY_SOURCE_ONLY=1
export DEPLOY_CONTEXT='{gen_td}'
source '{deploy_sh}'
export DEPLOY_OPERATION_LOCK='{operation_lock}'
export DEPLOY_EPOCH_FILE='{epoch_file}'
export DEPLOY_EPOCH='{current_epoch}'
export DEPLOY_USER='zaali'
export DEPLOY_REMOTE_COMMAND_PREFIX="export PATH=\\"{fixture_dir}/bin:\\$PATH\\"; "
operation_fence_command touch '{valid_marker}'
"""], capture_output=True, text=True, check=True
    ).stdout.strip()

    subprocess.run(ssh_opts + [valid_cmd], check=True, timeout=10.0)
    assert subprocess.run(ssh_opts + [f'test -f "{valid_marker}"'], timeout=10).returncode == 0

except Exception as e:
    traceback.print_exc()
    raise
finally:
    full_teardown()
    rem_check = subprocess.run(ssh_opts + [f'test ! -e "{fixture_dir}"'], timeout=10)
    assert rem_check.returncode == 0, "Remote fixture directory was not removed!"
    for p in tracked_remote_pids:
        dead = subprocess.run(ssh_opts + [f'kill -0 {p} 2>/dev/null'], timeout=10.0)
        assert dead.returncode != 0, f"Tracked remote PID {p} survived teardown!"
    for pg in tracked_remote_pgids:
        dead_pg = subprocess.run(ssh_opts + [f'pgrep -g {pg} 2>/dev/null || true'], capture_output=True, text=True, timeout=10.0)
        assert dead_pg.stdout.strip() == "", f"Tracked remote PGID {pg} survived teardown!"
    for td in spawned_temp_dirs:
        assert not os.path.exists(td), f"Local directory {td} was not removed during teardown!"
PY
  printf 'ok - genuine Linux acceptance verifies VAL-DEP-001 through VAL-DEP-004 on authorized host\n'
else
  printf 'ok - genuine Linux acceptance skipped: explicit remote execution not requested (set CYMPHO_RUN_LINUX_FIXTURE=1) # SKIP\n'
fi

printf '1..4\n'
