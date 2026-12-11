#!/bin/sh
# Build the shipped container, exercise PID-1 orphan reaping, boot its real
# release through the published readiness endpoint, and confirm that local
# agent runs are refused in an image without the sandbox launcher.
set -eu

repo_root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
image_tag="${CYMPHO_DOCKER_TEST_IMAGE:-cympho-container-init-test:local}"
network="cympho-container-test-$$"
database_container="cympho-container-db-$$"
app_container="cympho-container-app-$$"
health_body=""
health_canonical=""
context_dir=""
context_archive=""

cleanup() {
  if [ -n "$health_body" ]; then rm -f "$health_body"; fi
  if [ -n "$health_canonical" ]; then rm -f "$health_canonical"; fi
  if [ -n "$context_archive" ]; then rm -f "$context_archive"; fi
  if [ -n "$context_dir" ]; then rm -rf "$context_dir"; fi
  docker rm -f "$app_container" "$database_container" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  if [ "${CYMPHO_DOCKER_TEST_KEEP_IMAGE:-0}" != "1" ]; then
    docker image rm "$image_tag" >/dev/null 2>&1 || true
  fi
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

command -v git >/dev/null 2>&1 || {
  echo "FAIL: git is required to build an immutable container context" >&2
  exit 1
}

if ! head_revision="$(git -C "$repo_root" rev-parse --verify "HEAD^{commit}" 2>/dev/null)"; then
  echo "FAIL: the container smoke test requires a committed Git HEAD" >&2
  exit 1
fi

if [ "${CYMPHO_BUILD_REVISION+x}" = "x" ] &&
   [ "${CYMPHO_BUILD_REVISION-}" != "$head_revision" ]; then
  echo "FAIL: CYMPHO_BUILD_REVISION does not match checkout HEAD ($head_revision)" >&2
  exit 1
fi
build_revision="$head_revision"

command -v docker >/dev/null 2>&1 || {
  echo "FAIL: docker is required to verify container orphan reaping" >&2
  exit 1
}
command -v curl >/dev/null 2>&1 || {
  echo "FAIL: curl is required to verify the published readiness endpoint" >&2
  exit 1
}
command -v python3 >/dev/null 2>&1 || {
  echo "FAIL: python3 is required to validate the readiness document" >&2
  exit 1
}
command -v tar >/dev/null 2>&1 || {
  echo "FAIL: tar is required to build an immutable container context" >&2
  exit 1
}

# Never label bytes from a mutable working tree as HEAD. Build from an exact
# archive of that commit; tracked, staged, and untracked checkout drift cannot
# enter this context. The archived .dockerignore still removes build-only
# paths before Docker sends the context to the daemon.
context_dir="$(mktemp -d "${TMPDIR:-/tmp}/cympho-docker-context.XXXXXX")"
context_archive="$(mktemp "${TMPDIR:-/tmp}/cympho-docker-archive.XXXXXX")"
git -C "$repo_root" archive \
  --format=tar \
  --output="$context_archive" \
  "$head_revision"
tar -xf "$context_archive" -C "$context_dir"
rm -f "$context_archive"
context_archive=""

docker build \
  --build-arg "CYMPHO_BUILD_REVISION=$build_revision" \
  --tag "$image_tag" \
  "$context_dir"
docker run --rm -i "$image_tag" sh -s \
  < "$context_dir/scripts/assert-orphan-reaping.sh"

# Exercise a real release boot against Postgres, then verify both the CLI's
# exact-revision gate inside the image and the host-published HTTP port. Values
# below are isolated CI fixtures, never production credentials.
docker network create "$network" >/dev/null
docker run -d --name "$database_container" --network "$network" \
  --network-alias database \
  -e POSTGRES_USER=cympho \
  -e POSTGRES_PASSWORD=cympho-container-test \
  -e POSTGRES_DB=cympho \
  postgres:16-alpine >/dev/null

i=0
until docker exec "$database_container" pg_isready -U cympho -d cympho -q; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    echo "FAIL: Postgres did not become ready for the container smoke test" >&2
    exit 1
  fi
  sleep 1
done

set -- \
  -e APP_HOST=localhost \
  -e PREVIEW_HOST=preview.localhost \
  -e CYMPHO_FORCE_SSL=false \
  -e CYMPHO_RESOURCE_PROFILE=low \
  -e CYMPHO_IMPORT_SPOOL_DIR=/data/import-transfers \
  -e CYMPHO_UPLOADS_DIR=/data/uploads \
  -e DATABASE_URL=ecto://cympho:cympho-container-test@database:5432/cympho \
  -e SECRET_KEY_BASE=container_test_secret_key_base_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx \
  -e CYMPHO_ENCRYPTION_KEY=container-test-encryption-key-xx \
  -e CYMPHO_USER_JWT_SECRET=container-test-user-jwt-secret \
  -e CYMPHO_AGENT_JWT_SECRET=container-test-agent-jwt-secret \
  -e LIVE_VIEW_SALT=container-test-live-view-salt

docker run --rm --network "$network" "$@" "$image_tag" \
  bin/cympho eval 'Cympho.Release.migrate'

docker run -d --name "$app_container" --network "$network" \
  -p 127.0.0.1::4000 "$@" "$image_tag" >/dev/null

i=0
until docker exec "$app_container" \
  bin/cymphoctl readiness --expect-revision "$build_revision" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    docker logs "$app_container" >&2 || true
    echo "FAIL: release did not become ready at revision $build_revision" >&2
    exit 1
  fi
  sleep 1
done

published="$(docker port "$app_container" 4000/tcp | head -n 1)"
case "$published" in
  127.0.0.1:*) health_port=${published##*:} ;;
  *)
    echo "FAIL: Docker did not publish the app on loopback: $published" >&2
    exit 1
    ;;
esac

health_body="$(mktemp)"
health_canonical="$(mktemp)"
rm -f "$health_canonical"
curl --disable --silent --show-error --fail --max-time 10 \
  --header 'Accept: application/json' \
  --output "$health_body" \
  "http://127.0.0.1:$health_port/api/health"
python3 "$context_dir/bin/cympho-health-validator" health \
  "$health_body" "$health_canonical" "$build_revision"
echo "PASS: published container readiness matches revision $build_revision"

# The image ships without bubblewrap, the sandbox launcher that local agent
# CLIs need on Linux, so every local agent run must be refused here and nothing
# may start. One stand-in command serves all four local adapters (Codex finds
# it by name on PATH); it writes a marker file whenever it runs.
if ! docker exec "$app_container" sh -c '
  mkdir /tmp/cympho-image-check &&
  printf "#!/bin/sh\n: > /tmp/cympho-image-check/ran\n" > /tmp/cympho-image-check/codex &&
  chmod 755 /tmp/cympho-image-check/codex &&
  [ -x /tmp/cympho-image-check/codex ] && [ -x /bin/sh ]'; then
  echo "FAIL: could not create the local agent fixture in the container" >&2
  exit 1
fi

# The release's own isolation check must fail and name the missing launcher.
if isolation_report="$(docker exec "$app_container" \
  bin/cympho eval 'Cympho.Release.check_local_cli_isolation!()' 2>&1)"; then
  echo "FAIL: the local isolation check passed in an image without bubblewrap" >&2
  exit 1
fi
if ! printf '%s\n' "$isolation_report" |
  grep -Fqx 'local isolation launcher: bubblewrap not found'; then
  printf '%s\n' "$isolation_report" |
    grep -x -E 'local isolation launcher: (ok|failed)' >&2 || true
  echo "FAIL: the local isolation check did not report the missing launcher" >&2
  exit 1
fi

# Each local adapter must be refused for the missing launcher alone: with
# synthetic settings and the stand-in it reports that reason, and once a
# launcher path is configured (the stand-in again; a file lookup only, nothing
# is started) the same settings are reported available. This runs in a fresh
# eval VM, never in the running application.
adapter_check='
command = "/tmp/cympho-image-check/codex"
local_reason = "bubblewrap binary not found; local agent runs require OS-level containment"
codex_reason = "bubblewrap binary not found; Codex runs require OS-level containment"

checks = [
  {:claude_code, Cympho.Adapters.ClaudeCodeAdapter, %{"command" => command}, local_reason},
  {:cursor, Cympho.Adapters.CursorAdapter, %{"command" => command}, local_reason},
  {:process, Cympho.Adapters.ProcessAdapter, %{"command" => command}, local_reason},
  {:codex, Cympho.Adapters.CodexAdapter, %{"api_key" => "image-check-key"}, codex_reason}
]

refused =
  for {type, module, config, reason} <- checks do
    Cympho.Adapters.Registry.check_selected(type, module, config, true) ==
      {:error, {:no_adapter_available, [{type, reason}]}}
  end

Application.put_env(:cympho, :codex_bwrap_path, command)

accepted =
  for {type, module, config, _reason} <- checks do
    Cympho.Adapters.Registry.check_selected(type, module, config, true) == {:ok, module, config}
  end

for {{type, _module, _config, _reason}, refused?, accepted?} <- Enum.zip([checks, refused, accepted]) do
  status = if refused? and accepted?, do: "unavailable only for bubblewrap", else: "failed"
  IO.puts("local adapter #{type}: #{status}")
end

Enum.all?(refused ++ accepted) or raise("local adapter check failed")
'
adapter_status=0
adapter_report="$(docker exec "$app_container" sh -c \
  'export PATH="/tmp/cympho-image-check:$PATH"; exec bin/cympho eval "$1"' \
  adapter-check "$adapter_check" 2>&1)" || adapter_status=$?
for adapter in claude_code cursor process codex; do
  if ! printf '%s\n' "$adapter_report" |
    grep -Fqx "local adapter $adapter: unavailable only for bubblewrap"; then
    echo "FAIL: local adapter $adapter was not refused for the missing launcher alone" >&2
    adapter_status=1
  fi
done
if [ "$adapter_status" -ne 0 ]; then
  echo "FAIL: the local adapter check did not pass" >&2
  exit 1
fi

# A direct Claude Code run in the running application must be refused for
# missing isolation before any process starts.
direct_run='
dir = "/tmp/cympho-image-check"

session =
  Cympho.AgentRunner.run(%{id: "image-check"}, "image-check", self(),
    cwd: dir,
    command: dir <> "/codex",
    budgeted_prompt: "image check",
    stall_timeout: 5_000,
    max_run_ms: 5_000
  )

result =
  receive do
    {:session_started, ^session} ->
      "started a process"

    {:turn_ended_with_error, ^session, :local_isolation_unavailable} ->
      "refused for missing isolation"

    {:turn_ended_with_error, ^session, _reason} ->
      "refused for another reason"

    {:turn_completed, ^session, _result} ->
      "completed"
  after
    10_000 -> "no result"
  end

IO.puts("local run: " <> result)
result == "refused for missing isolation" or raise("local run check failed")
'
if ! run_report="$(docker exec "$app_container" bin/cympho rpc "$direct_run" 2>&1)" ||
  ! printf '%s\n' "$run_report" |
  grep -Fqx 'local run: refused for missing isolation'; then
  if ! printf '%s\n' "$run_report" | grep -Fx \
    -e 'local run: started a process' \
    -e 'local run: refused for another reason' \
    -e 'local run: completed' \
    -e 'local run: no result' >&2; then
    echo "FAIL: the direct run check reported no recognized result" >&2
    exit 1
  fi
  echo "FAIL: a direct local agent run was not refused for missing isolation" >&2
  exit 1
fi

# The stand-in writes its marker whenever it runs, so the marker's absence
# shows that nothing in this block ran it.
if ! marker_state="$(docker exec "$app_container" sh -c \
  'if [ -e /tmp/cympho-image-check/ran ]; then echo present; else echo absent; fi')" ||
  [ "$marker_state" != absent ]; then
  echo "FAIL: could not confirm that the refused run started nothing" >&2
  exit 1
fi
echo "PASS: the image refuses local agent runs without the sandbox launcher"
