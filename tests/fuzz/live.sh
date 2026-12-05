#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
: "${STRAPS_ROOT:?set STRAPS_ROOT to a straps checkout}"
straps=$(cd "$STRAPS_ROOT" && pwd -P)
for tool in bwrap nvim bash env git jj curl; do
  path=$(command -v "$tool") || { echo "live.sh: $tool is not on PATH" >&2; exit 1; }
  case "$path" in
    /nix/store/*) ;;
    *) echo "live.sh: $tool resolves outside /nix/store, which the sandbox does not mount; run inside nix develop" >&2; exit 1 ;;
  esac
done

ca=${FUZZ_CA_BUNDLE:-$(readlink -f /etc/ssl/certs/ca-certificates.crt 2>/dev/null || true)}
case "$ca" in
  /nix/store/*) [ -r "$ca" ] || { echo "live.sh: CA bundle $ca is not readable" >&2; exit 1; } ;;
  *)
    echo "live.sh: /etc/ssl/certs/ca-certificates.crt does not resolve under /nix/store; set FUZZ_CA_BUNDLE to one that does" >&2
    exit 1 ;;
esac
[ -r /etc/resolv.conf ] || { echo "live.sh: /etc/resolv.conf is not readable" >&2; exit 1; }

out=${FUZZ_OUT:-${XDG_CACHE_HOME:-$HOME/.cache}/straps-classifier-fuzz}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
[ "$out" != / ] || { echo "live.sh: FUZZ_OUT may not be /" >&2; exit 1; }
for protected in "$here" "$straps"; do
  case "$protected/" in
    "$out"/*) echo "live.sh: FUZZ_OUT $out contains $protected, which must stay read-only" >&2; exit 1 ;;
  esac
done
echo "live.sh: $out is writable inside the sandbox; write --out and --record there" >&2

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/home" "$root/config/straps" "$root/data" "$root/state" "$root/cache"
key_file="${XDG_CONFIG_HOME:-$HOME/.config}/straps/typesafe_api_key"
(
  umask 077
  if [ -n "${TYPESAFE_API_KEY:-}" ]; then
    printf '%s' "$TYPESAFE_API_KEY" > "$root/config/straps/typesafe_api_key"
  elif [ -r "$key_file" ]; then
    cat "$key_file" > "$root/config/straps/typesafe_api_key"
  else
    echo "live.sh: no TYPESAFE_API_KEY and no $key_file" >&2
    exit 1
  fi
)
chmod 600 "$root/config/straps/typesafe_api_key"

binds=(--ro-bind "$here" "$here")
[ "$straps" = "$here" ] || binds+=(--ro-bind "$straps" "$straps")
binds+=(--bind "$out" "$out" --bind "$root" "$root")

bwrap --unshare-all --share-net --die-with-parent --new-session --clearenv \
  --setenv PATH "$PATH" --setenv TERM dumb --setenv STRAPS_ROOT "$straps" --setenv TMPDIR /tmp \
  --setenv HOME "$root/home" --setenv XDG_CONFIG_HOME "$root/config" --setenv XDG_DATA_HOME "$root/data" \
  --setenv XDG_STATE_HOME "$root/state" --setenv XDG_CACHE_HOME "$root/cache" --setenv SSL_CERT_FILE "$ca" \
  --ro-bind /nix /nix --tmpfs /nix/var --proc /proc --dev /dev --tmpfs /tmp \
  --ro-bind /etc/resolv.conf /etc/resolv.conf \
  --ro-bind "$(readlink -f "$(command -v bash)")" /bin/sh --ro-bind "$(readlink -f "$(command -v env)")" /usr/bin/env \
  --ro-bind-try /etc/passwd /etc/passwd --ro-bind-try /etc/group /etc/group \
  "${binds[@]}" --chdir "$here" \
  nvim --headless -l "$here/tests/fuzz/cli.lua" "$@"
