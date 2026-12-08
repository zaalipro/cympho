#!/usr/bin/env bash
# Check sandbox setup, environment handoff, and process teardown on Linux.
#
# Synthetic: starts no application code. Every check prints one line,
# "ok <name>" or "FAIL <name>: <reason>", and all checks run. Values are
# compared, never printed.
set -u

if [[ $(uname -s) != Linux ]]; then
  printf 'Sandbox mechanism probe needs Linux.\n'
  exit 2
fi

# Read field 22 after the command name, which can itself contain spaces and ')'.
proc_start() {
  local stat
  local -a fields
  stat=$(<"/proc/$1/stat") || return 1
  read -r -a fields <<< "${stat##*) }"
  [[ ${fields[19]:-} =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${fields[19]}"
}

same_process() {
  local start
  start=$(proc_start "$1" 2>/dev/null) && [[ $start == "$2" ]]
}

# One line of "descriptor=target" pairs for a host process, for the report.
fd_summary() {
  local entry target line=
  for entry in "/proc/$1/fd/"*; do
    target=$(readlink "$entry" 2>/dev/null) || continue
    line+="${entry##*/}=${target/#$scratch/<scratch>} "
  done
  printf '%s' "${line:-unreadable}"
}

# Children of every thread of a process, as the application reads them.
proc_children() {
  local task children
  for task in "/proc/$1/task/"*; do
    children=$(<"$task/children") || return 1
    printf '%s ' "$children"
  done
}

# Check a process's initial environment against the launcher's fixed entries.
# Every fixed entry must be present with its exact value. With shell=1 the
# entries Bash adds for its children are allowed too, as long as they hold no
# probe value. Returns 0 on a match, 1 on any other entry or value, 2 when
# the environment could not be read.
env_is_fixed() {
  local pid=$1 shell=$2 entry fixed seen=0
  [[ -r /proc/$pid/environ ]] || return 2
  while IFS= read -r -d '' entry; do
    for fixed in "${launch_pairs[@]}"; do
      if [[ $entry == "$fixed" ]]; then seen=$((seen + 1)); continue 2; fi
    done
    [[ $shell == 1 ]] || return 1
    case $entry in
      PWD=*|OLDPWD=*|SHLVL=*|_=*) ;;
      *) return 1 ;;
    esac
    case $entry in
      *from-run*|*from-provider*|*host-fixture*|*"$startup"*) return 1 ;;
    esac
  done < "/proc/$pid/environ"
  (( seen == 0 )) && return 2
  (( seen == ${#launch_pairs[@]} )) || return 1
}

scratch= launcher_pid= launcher_start= label=unavailable
failed=0
finished=0
setup_error=
launcher_env_visible=unknown
host_env_state=unobserved
command_fds=unobserved direct_fds=unobserved launcher_fds=unobserved bwrap_fds=unobserved
declare -A tree_starts=()

cleanup() {
  local pid children start
  local -a owned=()
  local -A owned_starts=()
  if [[ -n $launcher_pid ]] && same_process "$launcher_pid" "$launcher_start"; then
    # The relay and bubblewrap are direct children of the launcher. Record
    # them first, in case the process tree was never observed.
    if children=$(proc_children "$launcher_pid" 2>/dev/null); then
      read -r -a owned <<< "$children"
      for pid in "${owned[@]}"; do
        if start=$(proc_start "$pid" 2>/dev/null); then owned_starts[$pid]=$start; fi
      done
    fi
    kill -KILL "$launcher_pid" 2>/dev/null || :
  fi
  for pid in "${!owned_starts[@]}"; do
    if same_process "$pid" "${owned_starts[$pid]}"; then kill -KILL "$pid" 2>/dev/null || :; fi
  done
  for pid in "${!tree_starts[@]}"; do
    if same_process "$pid" "${tree_starts[$pid]}"; then
      kill -KILL "$pid" 2>/dev/null || :
    fi
  done
  if [[ -n $scratch ]]; then rm -rf -- "$scratch"; fi
  # Any exit before the last line of this script is a failure.
  if [[ $finished != 1 ]]; then
    printf 'FAIL probe: stopped before every check had run\n'
    exit 1
  fi
}
trap cleanup EXIT

# Start from standard input, output and error only. A caller can leave
# other descriptors open, and bubblewrap passes whatever it inherits on to
# the program it starts; the descriptor check below needs a known start.
# Regular files are left alone: Bash reads this script through one.
inherited_fds=
for entry in /proc/$$/fd/*; do
  fd=${entry##*/}
  if [[ $fd =~ ^[0-9]+$ ]] && (( fd > 2 )) && [[ -e $entry && ! -f $entry ]]; then
    if { exec {fd}<&-; } 2>/dev/null; then inherited_fds+="$fd "; fi
  fi
done

mode=plain
nnp=
while read -r key value _; do
  if [[ $key == NoNewPrivs: ]]; then nnp=$value; break; fi
done < /proc/self/status
if [[ $nnp == 1 ]]; then mode=no-new-privs; fi

# The packaged AppArmor profile attaches to this path only.
bwrap=/usr/bin/bwrap
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
umask 077
scratch=$(mktemp -d /tmp/cympho-isolation-probe.XXXXXXXX 2>/dev/null)
workspace=$scratch/workspace
private_home=$scratch/private-home
provider_home=$scratch/provider-home
control=$workspace/control
payload=$workspace/payload
outside=$scratch/outside
startup=$scratch/bash-startup
marker=$scratch/startup-marker
prompt=$scratch/prompt
run_args=$scratch/run-args
output=$scratch/output

prepare() {
  [[ -x $bwrap && -x /usr/bin/perl && -x /usr/bin/timeout ]] || return 1
  [[ -n $scratch && -n $script_dir ]] || return 1
  mkdir -- "$workspace" "$private_home" "$provider_home" || return 1
  printf 'mounted\n' > "$control" &&
    printf 'outside\n' > "$outside" &&
    printf 'probe-prompt\n' > "$prompt" &&
    printf ': > %q\n' "$marker" > "$startup" &&
    printf '%s\n' 'export ANTHROPIC_PROBE=from-provider' \
      'export ANTHROPIC_DUP=from-provider' 'printf "provider noise\n"' \
      'printf "provider stderr\n" >&2' > "$provider_home/.cld" &&
    printf '%s\0' --setenv PATH /usr/bin:/bin --setenv HOME /home/cympho \
      --setenv RUNVAR from-run --setenv ANTHROPIC_DUP from-run \
      --setenv BASH_ENV "$startup" > "$run_args" || return 1
  # The stand-in program of test/cympho/security_1_proc_environ_test.exs,
  # copied unchanged. It reports whether it finds one named variable in its
  # own environment or in that of a process above it.
  cat > "$payload" <<'PAYLOAD' || return 1
#!/bin/sh
cat > /dev/null
own=$(tr '\0' '\n' < /proc/$$/environ | grep '^BINDIR=' || true)
pid=$$
leak=""
while [ -z "$leak" ] && [ "$pid" -gt 1 ]; do
  pid=$(awk '/^PPid:/ {print $2}' /proc/$pid/status)
  leak=$(tr '\0' '\n' < /proc/$pid/environ 2>/dev/null | grep '^BINDIR=' || true)
done
printf '{"type":"result","result":"own=%s leak=%s"}\n' "$own" "$leak"
PAYLOAD
  chmod 0755 "$payload"
}
prepare 2>/dev/null || setup_error='could not prepare the tools or private fixtures'

sandbox_flags=(--die-with-parent --new-session --unshare-user --unshare-ipc --unshare-pid
  --unshare-uts --unshare-cgroup-try --share-net --cap-drop ALL --clearenv)
mounts=(--ro-bind /usr /usr)
for dir in bin sbin lib lib64; do
  if [[ -d /usr/$dir ]]; then mounts+=(--symlink "usr/$dir" "/$dir"); fi
done
mounts+=(--dev /dev --tmpfs /tmp --tmpfs /home --tmpfs /run --proc /proc --dir /etc --dir /etc/ssl)
for path in /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/passwd /etc/group /etc/ssl/certs \
  /etc/ssl/openssl.cnf /etc/ld.so.cache /etc/localtime /etc/alternatives; do
  if [[ -e $path ]]; then mounts+=(--ro-bind "$path" "$path"); fi
done
mounts+=(--bind "$private_home" /home/cympho --bind "$workspace" "$workspace" --chdir "$workspace")

IFS= read -r -d '' launcher <<'LAUNCHER' || :
bwrap=$1 run_args=$2 prompt_file=$3 relay_argc=$4
shift 4
relay_argv=("${@:1:relay_argc}")
shift "$relay_argc"
exec 4< <(
  { source "$HOME/.cld" >/dev/null || :
    set +x
    for name in "${!ANTHROPIC_@}" "${!CLAUDE_@}" "${!DISABLE_@}"; do
      builtin printf '%s\0' --setenv "$name" "${!name}"
    done
  } 2>/dev/null
) 3<"$run_args"
"$bwrap" --die-with-parent --new-session --unshare-user --unshare-ipc \
  --unshare-pid --unshare-uts --unshare-cgroup-try --share-net --cap-drop ALL \
  --clearenv --args 3 --args 4 "$@" <"$prompt_file" 2>&1 | "${relay_argv[@]}" 3<&- 4<&-
statuses=("${PIPESTATUS[@]}")
if [ "${statuses[1]}" -ne 0 ]; then exit "${statuses[1]}"; fi
exit "${statuses[0]}"
LAUNCHER

# The application's output limiter, as four string literals in its source.
relay_fragments=(
  '$r=shift; while($r>0){$w=$r<65536?$r:65536;'
  '$n=sysread(STDIN,$b,$w); last unless $n; $o=0;'
  'while($o<$n){$x=syswrite(STDOUT,$b,$n-$o,$o); exit 1 unless $x; $o+=$x;}'
  '$r-=$n;}'
)
printf -v relay_program '%s' "${relay_fragments[@]}"
relay=(/usr/bin/perl -e "$relay_program" 65536)
# The launcher's whole environment. A sandboxed program can read the
# environment bubblewrap itself was started with, so it holds nothing else.
launch_pairs=("HOME=$provider_home" PATH=/usr/bin:/bin USER=probe LOGNAME=probe)
launch_env=(/usr/bin/env -i "${launch_pairs[@]}")
launch_shell=(/usr/bin/bash -c "$launcher" launcher "$bwrap" "$run_args" "$prompt")

trim() {
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# True when the limiter in the application source is exactly these four
# literals: complete, adjacent, in this order, opened by "program =" and
# followed by an empty line.
relay_matches_source() {
  local source=$1 index line text expected previous= first=
  local last=$(( ${#relay_fragments[@]} - 1 ))
  for index in "${!relay_fragments[@]}"; do
    expected="\"${relay_fragments[$index]}\""
    line=$(grep -nF -- "$expected" "$source") || return 1
    [[ $line != *$'\n'* ]] || return 1
    text=$(trim "${line#*:}")
    line=${line%%:*}
    if (( index < last )); then expected+=' <>'; fi
    [[ $text == "$expected" ]] || return 1
    if [[ -n $previous ]]; then (( line == previous + 1 )) || return 1; fi
    if [[ -z $first ]]; then first=$line; fi
    previous=$line
  done
  (( first > 1 )) || return 1
  [[ $(trim "$(sed -n "$((first - 1))p" "$source")") == 'program =' ]] || return 1
  [[ -z $(trim "$(sed -n "$((previous + 1))p" "$source")") ]]
}

bounded() {
  /usr/bin/timeout --kill-after=1s 5s "$@"
}

sandbox() {
  bounded "$bwrap" "${sandbox_flags[@]}" "${mounts[@]}" -- "$@"
}

handoff() {
  bounded "${launch_env[@]}" "${launch_shell[@]}" \
    "${#relay[@]}" "${relay[@]}" "${mounts[@]}" -- "$@"
}

run_check() {
  local name=$1 reason='check did not complete'
  shift
  if [[ -n $setup_error ]]; then
    reason=$setup_error
  elif "$@" >/dev/null 2>&1; then
    printf 'ok %s\n' "$name"
    return
  fi
  printf 'FAIL %s: %s\n' "$name" "$reason"
  failed=1
}

check_mode() {
  reason='could not read NoNewPrivs from procfs'
  [[ $nnp == 0 || $nnp == 1 ]] || return 1
  reason='sandbox did not run true successfully'
  sandbox /usr/bin/true
}

check_apparmor() {
  local current
  reason='could not read the sandbox AppArmor label'
  current=$(sandbox /usr/bin/bash -c '
    if ! { IFS= read -r label || [[ -n $label ]]; } < /proc/self/attr/apparmor/current; then
      { IFS= read -r label || [[ -n $label ]]; } < /proc/self/attr/current || exit 1
    fi
    printf "%s\n" "$label"
  ') || return 1
  label=$current
  # The packaged policy stacks unpriv_bwrap onto the bwrap profile.
  reason='sandbox label is not unpriv_bwrap in enforce mode'
  [[ $label == 'bwrap//&unpriv_bwrap (enforce)' || $label == 'unpriv_bwrap (enforce)' ]]
}

check_private_proc() {
  local status=0
  reason='host process control is not readable'
  (( $$ > 8 )) && proc_start "$$" >/dev/null || return 1
  sandbox /usr/bin/bash -c '
    IFS= read -r value < "$2" && [[ $value == mounted ]] || exit 21
    set -- "$1" /proc/[0-9]*
    (( $# >= 3 && $# <= 9 )) || exit 22
    [[ ! -e /proc/$1 && $PPID == 1 ]] || exit 22
    IFS= read -r init_name < /proc/1/comm && [[ $init_name == bwrap ]] || exit 22
  ' probe "$$" "$control" || status=$?
  case $status in
    21) reason='mounted control file is not readable in the sandbox' ;;
    22) reason='sandbox did not show a private PID 1 and a small, separate process list' ;;
    *) reason='the sandbox could not start the process check' ;;
  esac
  [[ $status == 0 ]]
}

check_outside_bind() {
  reason='host file controls are not readable'
  local value
  IFS= read -r value < "$control" && [[ $value == mounted ]] || return 1
  IFS= read -r value < "$outside" && [[ $value == outside ]] || return 1
  local status=0
  sandbox /usr/bin/bash -c '
    IFS= read -r value < "$1" && [[ $value == mounted ]] || exit 21
    [[ ! -e $2 ]] || exit 22
  ' probe "$control" "$outside" || status=$?
  case $status in
    21) reason='mounted control file is not readable in the sandbox' ;;
    22) reason='the outside file is visible in the sandbox' ;;
    *) reason='the sandbox could not start the outside file check' ;;
  esac
  [[ $status == 0 ]]
}

check_ancestor_env() {
  local status=0 observed=0 host_parent inside
  # The host parent holds one variable and confirms it is in its own initial
  # environment before it starts bubblewrap.
  host_parent='
    (( $$ > 8 )) && [[ -r /proc/$$/stat ]] || exit 21
    found=0
    while IFS= read -r -d "" entry; do
      if [[ $entry == ISOLATION_PROBE_ANCESTOR=host-fixture ]]; then found=1; break; fi
    done < /proc/self/environ
    [[ $found == 1 ]] || exit 21
    "$@" "$$"
    exit "$?"
  '
  # The sandboxed program reads every process environment it can. It must
  # find its own variable (so the scan is known to work) and must not find
  # the host parent variable anywhere.
  inside='
    IFS= read -r value < "$1" && [[ $value == mounted ]] || exit 22
    [[ ! -e /proc/$2 && ! -v ISOLATION_PROBE_ANCESTOR ]] || exit 23
    own=0
    for file in /proc/[0-9]*/environ; do
      while IFS= read -r -d "" entry; do
        case $entry in
          ISOLATION_PROBE_ANCESTOR=*) exit 25 ;;
          ISOLATION_PROBE_SELF=sandbox-fixture) own=1 ;;
        esac
      done < "$file" 2>/dev/null
    done
    [[ $own == 1 ]] || exit 24
  '
  local -a inner=("$bwrap" "${sandbox_flags[@]}" --setenv ISOLATION_PROBE_SELF sandbox-fixture
    "${mounts[@]}" -- /usr/bin/bash -c "$inside" probe "$control")

  # Observation only: without a cleared environment in between, is the
  # environment bubblewrap was started with readable from the sandbox?
  bounded /usr/bin/env -i ISOLATION_PROBE_ANCESTOR=host-fixture /usr/bin/bash -c "$host_parent" \
    host-parent "${inner[@]}" || observed=$?
  case $observed in
    25) launcher_env_visible=yes ;;
    0) launcher_env_visible=no ;;
  esac

  # The check: bubblewrap is started with a cleared environment, as the
  # launcher is.
  bounded /usr/bin/env -i ISOLATION_PROBE_ANCESTOR=host-fixture /usr/bin/bash -c "$host_parent" \
    host-parent /usr/bin/env -i PATH=/usr/bin:/bin "${inner[@]}" || status=$?
  case $status in
    21) reason='host parent fixture was not present or readable' ;;
    22) reason='mounted control file is not readable in the sandbox' ;;
    23) reason='the host parent PID or its variable was visible in the sandbox' ;;
    24) reason='the sandbox could not read its own process environment' ;;
    25) reason='a process environment readable in the sandbox held the host parent variable' ;;
    *) reason='the sandbox could not start the environment check' ;;
  esac
  [[ $status == 0 ]]
}

check_args_fd() {
  local status=0
  # Write the listing from an external command so the inspected shell does
  # not hold an extra command-substitution pipe while it is being inspected.
  local -a relay=(/usr/bin/bash -c '
    /usr/bin/ls -1 "/proc/$$/fd" > "$1" && [[ -s $1 ]] || exit 24
    while IFS= read -r fd; do
      [[ $fd != 3 && $fd != 4 ]] || exit 24
    done < "$1"
    exec /usr/bin/cat
  ' relay "$scratch/relay-fds")
  reason='the relay descriptor control did not notice open descriptors'
  bounded "${relay[@]}" 3<"$run_args" 4<"$run_args" < /dev/null || status=$?
  [[ $status == 24 ]] || return 1
  # The program reads its own initial environment, entry by entry, so that a
  # name Bash would not list as a variable is seen too.
  local program='
    [[ ${RUNVAR:-} == from-run && ${ANTHROPIC_PROBE:-} == from-provider &&
       ${ANTHROPIC_DUP:-} == from-provider && ${BASH_ENV:-} == "$1" &&
       ${HOME:-} == /home/cympho && ${PATH:-} == /usr/bin:/bin ]] || exit 21
    count=0
    while IFS= read -r -d "" entry; do
      count=$((count + 1))
      case ${entry%%=*} in
        ANTHROPIC_DUP|ANTHROPIC_PROBE|BASH_ENV|HOME|PATH|PWD|RUNVAR) ;;
        *) exit 22 ;;
      esac
    done < "/proc/$$/environ"
    (( count >= 6 )) || exit 22
    /usr/bin/ls -1 "/proc/$$/fd" > "$2" || exit 23
    while IFS= read -r fd; do
      printf "%s=%s " "$fd" "$(readlink "/proc/$$/fd/$fd")"
    done < "$2" > "$2.detail"
    [[ $(<"$2") == $'\''0\n1\n2'\'' ]] || exit 23
  '
  # Control: one extra entry in the run options must be noticed.
  reason='the environment control did not notice an extra entry'
  { cat "$run_args" && printf '%s\0' --setenv EXTRA-FIXTURE extra; } > "$scratch/run-args-extra" || return 1
  status=0
  (
    launch_shell=(/usr/bin/bash -c "$launcher" launcher "$bwrap" "$scratch/run-args-extra" "$prompt")
    handoff /usr/bin/bash -c "$program" probe "$startup" "$workspace/command-fds" > "$output"
  ) || status=$?
  [[ $status == 22 ]] || return 1
  status=0
  handoff /usr/bin/bash -c "$program" probe "$startup" "$workspace/command-fds" > "$output" || status=$?
  # For the report: the descriptors the program held, and the same listing
  # for a program that bubblewrap starts without the launcher.
  if [[ -s $workspace/command-fds.detail ]]; then
    command_fds=$(<"$workspace/command-fds.detail")
    command_fds=${command_fds//$scratch/<scratch>}
  fi
  if sandbox /usr/bin/bash -c '
    /usr/bin/ls -1 "/proc/$$/fd" > "$1" || exit 1
    while IFS= read -r fd; do
      printf "%s=%s " "$fd" "$(readlink "/proc/$$/fd/$fd")"
    done < "$1" > "$1.detail"
  ' probe "$workspace/direct-fds" < /dev/null > /dev/null 2>&1 && [[ -s $workspace/direct-fds.detail ]]; then
    direct_fds=$(<"$workspace/direct-fds.detail")
    direct_fds=${direct_fds//$scratch/<scratch>}
  fi
  case $status in
    21) reason='run or provider variables were missing or had the wrong precedence' ;;
    22) reason='the command received an unexpected environment variable' ;;
    23) reason='the command descriptor list was not exactly 0, 1, 2' ;;
    24) reason='the relay descriptor list was unreadable or included a handoff descriptor' ;;
    *) reason='the launcher did not complete the handoff' ;;
  esac
  [[ $status == 0 ]]
}

check_security_1_payload() {
  local text status=0
  # Control: without a sandbox, the program finds the variable its parent holds.
  reason='the unsandboxed control did not report the parent variable'
  text=$(bounded /usr/bin/env -i PATH=/usr/bin:/bin BINDIR=host-fixture /usr/bin/bash -c \
    '"$@" < /dev/null; exit "$?"' holder "$payload") || return 1
  [[ $text == *'leak=BINDIR='* ]] || return 1
  # Sandboxed: the same variable is held one level above the launcher, as the
  # server holds its own. The program must print its one result line with
  # both fields empty. It also needs awk, which the mounts must resolve.
  reason='the launcher did not complete the sandboxed run'
  bounded /usr/bin/env -i BINDIR=host-fixture /usr/bin/bash -c '"$@"; exit "$?"' holder \
    "${launch_env[@]}" "${launch_shell[@]}" "${#relay[@]}" "${relay[@]}" "${mounts[@]}" -- \
    "$payload" > "$output" 2>&1 || status=$?
  [[ $status == 0 ]] || return 1
  reason='the sandboxed program did not print exactly its result line with both fields empty'
  cmp -s "$output" <(printf '%s\n' '{"type":"result","result":"own= leak="}')
}

check_exit_status() {
  local status=0
  reason='the Perl relay differs from the application'
  relay_matches_source "$script_dir/../lib/cympho/adapters/output_limit.ex" || return 1
  reason='successful relay did not preserve command exit 7'
  handoff /usr/bin/bash -c 'printf "finished\n"; exit 7' > "$output" || status=$?
  [[ $status == 7 ]] && cmp -s "$output" <(printf 'finished\n') || return 1
  reason='relay write failure did not override command exit 0'
  status=0
  handoff /usr/bin/printf 'output\n' > /dev/full || status=$?
  [[ $status == 1 ]] || return 1
  reason='relay write failure did not override command exit 7'
  status=0
  handoff /usr/bin/bash -c 'printf "output\n"; exit 7' > /dev/full || status=$?
  [[ $status == 1 ]] || return 1
  reason='relay did not stop at the requested byte limit'
  local -a relay=(/usr/bin/perl -e "$relay_program" 16)
  handoff /usr/bin/printf '%032d' 0 > "$output" &&
    cmp -s "$output" <(printf '%016d' 0)
}

# Record host process identities and verify the shell, child shell, sleep chain.
walk_tree() {
  local pid=$1 ancestors=$2 start name children child
  local -a child_pids
  start=$(proc_start "$pid") && IFS= read -r name < "/proc/$pid/comm" || return 1
  tree_starts[$pid]=$start
  if [[ $ancestors == */bash/bash && $name == sleep ]]; then saw_grandchild=1; fi
  children=$(proc_children "$pid") || return 1
  read -r -a child_pids <<< "$children"
  for child in "${child_pids[@]}"; do
    [[ $child =~ ^[0-9]+$ ]] && walk_tree "$child" "$ancestors/$name" || return 1
  done
}

# While the tree is held: the launcher, bubblewrap and the relay were all
# started with the launcher's fixed variables and nothing else.
observe_host_env() {
  local root=$1 pid name relay_pid= children
  local -a child_pids
  host_env_state=unreadable
  launcher_fds=$(fd_summary "$launcher_pid")
  bwrap_fds=$(fd_summary "$root")
  children=$(proc_children "$launcher_pid") || return
  read -r -a child_pids <<< "$children"
  for pid in "${child_pids[@]}"; do
    if IFS= read -r name < "/proc/$pid/comm" && [[ $name == perl ]]; then relay_pid=$pid; fi
  done
  [[ -n $relay_pid ]] || return
  env_is_fixed "$launcher_pid" 0
  case $? in 1) host_env_state=unexpected; return ;; 2) return ;; esac
  for pid in "$root" "$relay_pid"; do
    env_is_fixed "$pid" 1
    case $? in 1) host_env_state=unexpected; return ;; 2) return ;; esac
  done
  host_env_state=clean
}

saw_grandchild=0
tree_ready=0
check_host_children() {
  local deadline children pid name root
  local -a child_pids
  # The sleep is far longer than every deadline below, so the tree can end
  # early only by being killed. The exit trap removes it in every case.
  "${launch_env[@]}" "${launch_shell[@]}" "${#relay[@]}" "${relay[@]}" "${mounts[@]}" -- \
    /usr/bin/bash -c '
      /usr/bin/bash -c '\''/usr/bin/sleep 300 & wait "$!"'\'' &
      wait "$!"
    ' > "$output" 2>&1 &
  launcher_pid=$!
  reason='could not identify the host launcher'
  launcher_start=$(proc_start "$launcher_pid") || return 1

  # The tree is ready only after the host has observed all three processes.
  deadline=$((SECONDS + 5))
  while same_process "$launcher_pid" "$launcher_start"; do
    root=
    reason='could not read the launcher children before the deadline'
    if children=$(proc_children "$launcher_pid"); then
      reason='could not find bubblewrap among the launcher children before the deadline'
      read -r -a child_pids <<< "$children"
      for pid in "${child_pids[@]}"; do
        if IFS= read -r name < "/proc/$pid/comm" && [[ $name == bwrap ]]; then
          root=$pid
          break
        fi
      done
    fi
    if [[ -n $root ]]; then
      saw_grandchild=0
      reason='could not read the host process tree before the deadline'
      if walk_tree "$root" ''; then
        reason='host process tree did not contain the child and grandchild before the deadline'
        if [[ $saw_grandchild == 1 ]]; then
          tree_ready=1
          # A process that has only just been started can show an empty
          # environment for a moment; look again until the deadline.
          observe_host_env "$root"
          while [[ $host_env_state == unreadable ]] && (( SECONDS < deadline )); do
            /usr/bin/sleep 0.05
            observe_host_env "$root"
          done
          return 0
        fi
      fi
    fi
    if (( SECONDS >= deadline )); then return 1; fi
    /usr/bin/sleep 0.05
  done
  reason='the launcher exited before the host process tree was established'
  return 1
}

check_host_startup_env() {
  reason='Bash startup marker control did not work'
  bounded /usr/bin/env -i "BASH_ENV=$startup" /usr/bin/bash -c ':' &&
    [[ -f $marker ]] && rm -- "$marker" || return 1
  local -a relay=(/usr/bin/bash -c '
    [[ ! -v RUNVAR && ! -v ANTHROPIC_PROBE && ! -v ANTHROPIC_DUP && ! -v BASH_ENV ]] || exit 25
    exec /usr/bin/cat
  ')
  local status=0
  handoff /usr/bin/printf 'command-output\n' > "$output" 2>&1 || status=$?
  reason='a host Bash sourced the sandbox startup file'
  [[ ! -e $marker ]] || return 1
  reason='the relay inherited a handoff variable or the launcher failed'
  [[ $status == 0 ]] || return 1
  reason='the command output was missing or included provider noise'
  cmp -s "$output" <(printf 'command-output\n') || return 1
  case $host_env_state in
    unobserved) reason='the held process tree was not available to observe' ;;
    unreadable) reason='could not read the start environment of the held launcher, bubblewrap or relay' ;;
    *) reason='the held launcher, bubblewrap or relay was started with an unexpected variable or value' ;;
  esac
  [[ $host_env_state == clean ]]
}

check_parent_death() {
  local pid start remaining deadline=$((SECONDS + 5))
  reason='host process tree was not established'
  [[ $tree_ready == 1 ]] || return 1
  reason='could not signal the original launcher'
  same_process "$launcher_pid" "$launcher_start" && kill -KILL "$launcher_pid" || return 1
  while :; do
    remaining=0
    for pid in "${!tree_starts[@]}"; do
      [[ -d /proc/$pid ]] || continue
      reason='could not confirm a recorded process identity after launcher death'
      if ! start=$(proc_start "$pid"); then
        [[ ! -d /proc/$pid ]] && continue
        return 1
      fi
      if [[ $start == "${tree_starts[$pid]}" ]]; then remaining=1; fi
    done
    if [[ $remaining == 0 ]]; then return 0; fi
    reason='a recorded sandbox process remained after the deadline'
    if (( SECONDS >= deadline )); then return 1; fi
    /usr/bin/sleep 0.05
  done
}

run_check "$mode" check_mode
run_check apparmor-label check_apparmor
run_check private-proc check_private_proc
run_check outside-bind check_outside_bind
run_check ancestor-env check_ancestor_env
run_check args-fd check_args_fd
run_check security-1-payload check_security_1_payload
run_check exit-status check_exit_status
# The next three share one held process tree, in this order.
run_check host-children check_host_children
run_check host-startup-env check_host_startup_env
run_check parent-death check_parent_death

version=$(bounded "$bwrap" --version 2>/dev/null) || version=unavailable
printf 'Observations:\n'
printf '  bubblewrap: %s\n  bash: %s\n  kernel: %s\n' "$version" "$BASH_VERSION" "$(uname -r)"
printf '  AppArmor label in the sandbox: %s\n' "$label"
printf '  bubblewrap start environment readable from the sandbox: %s\n' "$launcher_env_visible"
printf '  descriptors the probe inherited and closed at start: %s\n' "${inherited_fds:-none}"
printf '  descriptors of the program started through the launcher: %s\n' "$command_fds"
printf '  descriptors of a program started by bubblewrap directly: %s\n' "$direct_fds"
printf '  descriptors of the held launcher: %s\n' "$launcher_fds"
printf '  descriptors of the held bubblewrap: %s\n' "$bwrap_fds"
finished=1
exit "$failed"
