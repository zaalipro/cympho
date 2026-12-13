#!/bin/bash
#
# Builds a self-contained Cympho release (bundled ERTS) natively on the host.
#
# Usage (from the read-only source snapshot as the working directory):
#   /bin/bash deploy/build-native.sh <git-revision> [web-only: 0|1]
#
# web-only 1 builds a release whose local agents are switched off
# (config/prod.exs reads CYMPHO_WEB_ONLY at build time only). Default 0.
#
# The source tree is never written: the allowlisted build inputs are copied
# into a private scratch directory, built there, and only the release is
# written to stdout as a tar stream. All build output goes to stderr. The
# toolchain must match .tool-versions exactly: if the one on PATH does not, the
# pinned OTP and Elixir builds for Ubuntu 24.04 x86_64 are downloaded into the
# scratch directory, checked against hardcoded SHA256 digests and used instead.
set -euo pipefail
umask 077

revision="${1:-}"
if ! [[ "$revision" =~ ^[0-9a-fA-F]{7,64}$ ]]; then
  echo "invalid build revision" >&2
  exit 1
fi

web_only="${2-0}"
if ! [[ "$web_only" =~ ^[01]$ ]]; then
  echo "invalid web-only mode" >&2
  exit 1
fi

src="$PWD"
scratch="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$scratch" 2>/dev/null || true
  rm -rf "$scratch"
}
trap cleanup EXIT

app="$scratch/app"
otp_url="https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-28.4.3.tar.gz"
otp_sha256="5c81918766976859ee668e10b13291fe42934b9a607dc8d7873a069203876d91"
elixir_url="https://builds.hex.pm/builds/elixir/v1.19.5-otp-28.zip"
elixir_sha256="ca481510feb6dabc875bba43e44b25c7abafa53bd7a103639851b7aeace8a022"

refuse() {
  echo "$1" >&2
  exit 1
}

toolchain_matches() {
  toolchain="$(elixir -e 'IO.write([System.version(), "-otp-", System.build_info()[:otp_release], " ", String.trim(File.read!(Path.join([:code.root_dir(), "releases", System.otp_release(), "OTP_VERSION"])))])')" || return 1
  [ "$toolchain" = "$elixir_pin $erlang_pin" ]
}

# Downloads one pinned package to $scratch/$1 and verifies its digest.
fetch_verified() {
  curl --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
    --connect-timeout 30 --max-time 900 --output "$scratch/$1" "$2"
  printf '%s  %s\n' "$3" "$scratch/$1" | sha256sum -c -
}

fetch_pinned_toolchain() {
  [ "$elixir_pin $erlang_pin" = "1.19.5-otp-28 28.4.3" ] ||
    refuse "no pinned compiler download for .tool-versions ($elixir_pin $erlang_pin)"
  if ! { [ "$(uname -m)" = x86_64 ] && grep -qx 'ID=ubuntu' /etc/os-release &&
    grep -qx 'VERSION_ID="24.04"' /etc/os-release; }; then
    refuse "no pinned compiler download for this platform (Ubuntu 24.04 x86_64 only)"
  fi
  fetch_verified otp.tar.gz "$otp_url" "$otp_sha256"
  fetch_verified elixir.zip "$elixir_url" "$elixir_sha256"
  mkdir "$scratch/otp" "$scratch/elixir"
  tar -xzf "$scratch/otp.tar.gz" -C "$scratch/otp" --strip-components=1
  "$scratch/otp/Install" -sasl "$scratch/otp"
  python3 -I -m zipfile -e "$scratch/elixir.zip" "$scratch/elixir"
  chmod u+x "$scratch"/elixir/bin/{elixir,elixirc,iex,mix}
  export PATH="$scratch/elixir/bin:$scratch/otp/bin:$PATH"
}
release_root="$app/_build/prod/rel/cympho"

{
  elixir_pin="$(awk '$1 == "elixir" { print $2 }' "$src/.tool-versions")"
  erlang_pin="$(awk '$1 == "erlang" { print $2 }' "$src/.tool-versions")"

  mkdir "$app" "$scratch/home"
  cp -R mix.exs mix.lock config priv assets lib bin "$app/"
  chmod -R u+w "$app"
  cd "$app"

  export HOME="$scratch/home"
  export TMPDIR="$scratch"
  export MIX_ENV=prod
  export CYMPHO_BUILD_REVISION="$revision"
  export CYMPHO_WEB_ONLY="$web_only"
  export ELIXIR_ERL_OPTIONS="+S 2:2"

  if ! toolchain_matches; then
    fetch_pinned_toolchain
    toolchain_matches || refuse "toolchain ${toolchain:-unavailable} does not match .tool-versions ($elixir_pin $erlang_pin)"
  fi

  mix local.hex --force
  mix local.rebar --force
  mix deps.get --only prod --check-locked
  mix deps.compile
  mix assets.setup
  mix assets.deploy
  mix release --overwrite

  app_version="$(awk -F'"' '/version: "/ { print $2; exit }' mix.exs)"
  test -n "$app_version"
  install -m 0755 bin/cymphoctl "$release_root/bin/cymphoctl"
  install -m 0755 bin/cympho-health-validator "$release_root/bin/cympho-health-validator"
  printf '{"schema_version":1,"service":"cympho","release":{"version":"%s","revision":"%s"}}\n' \
    "$app_version" "$revision" > "$release_root/release-info.json"
} >&2

tar -C "$release_root" -cf - .
