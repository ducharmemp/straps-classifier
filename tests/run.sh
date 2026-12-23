#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${STRAPS_ROOT:?set STRAPS_ROOT to a straps checkout}"
[ -f "$STRAPS_ROOT/lua/straps/init.lua" ] || { echo "run.sh: $STRAPS_ROOT is not a straps checkout" >&2; exit 1; }
if [ "${CLASSIFIER_TEST_NO_NETWORK:-}" != 1 ] && [ "${CLASSIFIER_TEST_UNSANDBOXED:-}" != 1 ]; then
  echo "run.sh: run through tests/sandbox.sh, or set CLASSIFIER_TEST_UNSANDBOXED=1 to run without network isolation" >&2
  exit 1
fi
for tool in nvim busted nlua bash date timeout find grep tee awk; do
  command -v "$tool" >/dev/null || { echo "run.sh: $tool is not on PATH" >&2; exit 1; }
done

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
if [[ ${1:-} == --jobs ]]; then
  jobs=${2:-}
  [[ $jobs =~ ^[1-9][0-9]?$ ]] || exit 2
  shift 2
  flags=()
  if [[ ${1:-} == --inventory ]]; then flags=(--inventory); shift; fi
  (($#)) || exit 2
  failed=0
  declare -A active=()
  collect() {
    local pid
    wait -n -p pid "${!active[@]}" || failed=1
    cat "$root/${active[$pid]}"
    unset 'active[$pid]'
  }
  index=0
  for spec in "$@"; do
    [[ $spec == tests/* && -f $spec ]] || exit 2
    if ((${#active[@]} == jobs)); then collect; fi
    index=$((index + 1))
    bash "$here/tests/run.sh" "${flags[@]}" "$spec" > "$root/$index" 2>&1 &
    active[$!]=$index
  done
  while ((${#active[@]})); do collect; done
  exit "$failed"
fi
mkdir -p "$root/home" "$root/config" "$root/data" "$root/state" "$root/cache" "$root/bin" "$root/curl/requests"
printf 'test sandbox CA\n' > "$root/ca.pem"

bash_path=$(command -v bash)
nvim_path=$(command -v nvim)
coreutils_dir=$(dirname "$(readlink -f "$(command -v date)")")
{
  printf '#!%s\nset -u\n' "$bash_path"
  printf 'export PATH=%q\n' "$coreutils_dir"
  printf 'dir=%q\nhome=%q\nnvim=%q\n' "$root/curl" "$root/home" "$nvim_path"
  cat <<'CURL'
id=$(date +%s%N)-$$
pending=$dir/pending/$id
req=$dir/requests/$id
mkdir -p "$pending" "$dir/requests"
printf '%s\0' "$(basename "$0")" "$@" > "$pending/argv"
for arg in "$@"; do
  if [ "$arg" = "@-" ]; then cat > "$pending/stdin"; break; fi
done
mv "$pending" "$req"
if [ ! -f "$dir/responder.lua" ]; then
  echo "curl: (7) the test sandbox has no network" >&2
  exit 7
fi
HOME=$home timeout --foreground 30 "$nvim" --clean --headless -l "$dir/responder.lua" "$req" "$$" > "$req/responder.log" 2>&1
status=$?
if [ "$status" != 0 ]; then
  if [ "$status" = 124 ]; then echo "test responder did not answer within 30 s" >> "$req/responder.log"; fi
  touch "$req/failed"
  echo "curl: test responder failed" >&2
  cat "$req/responder.log" >&2
  exit 99
fi
[ -f "$req/stdout" ] && cat "$req/stdout"
[ -f "$req/stderr" ] && cat "$req/stderr" >&2
if [ -f "$req/signal" ]; then kill -s "$(cat "$req/signal")" $$; fi
exit "$(cat "$req/code" 2>/dev/null || echo 0)"
CURL
} > "$root/bin/curl"
chmod 755 "$root/bin/curl"

export HOME="$root/home"
export XDG_CONFIG_HOME="$root/config" XDG_DATA_HOME="$root/data" XDG_STATE_HOME="$root/state" XDG_CACHE_HOME="$root/cache"
export PATH="$root/bin:$PATH"
export SSL_CERT_FILE="$root/ca.pem"
export CLASSIFIER_TEST_CURL_DIR="$root/curl"
export STRAPS_ROOT
unset TYPESAFE_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY LLAMACPP_API_KEY LLAMA_API_KEY DISPLAY WAYLAND_DISPLAY \
  DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR SSH_AUTH_SOCK
cd "$here"

inventory=false
if [[ ${1:-} == --inventory ]]; then inventory=true; shift; fi
if [ "$#" -gt 0 ]; then specs=("$@"); else specs=(tests/*_spec.lua); fi
failed=()
for spec in "${specs[@]}"; do
  echo "== $spec"
  rm -rf "$root/curl/requests" "$root/curl/pending" "$root/curl/responder.lua"
  mkdir -p "$root/curl/requests"
  reason=
  summary=
  if $inventory; then
    timeout "${CLASSIFIER_TEST_TIMEOUT:-600}" busted --list "$spec" </dev/null || failed+=("$spec")
    continue
  fi
  if ! timeout "${CLASSIFIER_TEST_TIMEOUT:-600}" busted "$spec" < /dev/null 2>&1 | tee "$root/output"; then
    reason="busted failed"
  elif ! summary=$(grep -E "^[0-9]+ success(es)? / [0-9]+ failures? / [0-9]+ errors? / [0-9]+ pending" "$root/output" | tail -n 1) || [ -z "$summary" ]; then
    reason="busted exited without its summary"
  elif [ "$(echo "$summary" | awk '{print $1 + $4 + $7 + $10}')" = 0 ]; then
    reason="no test ran"
  fi
  if [ -z "$reason" ] && [ -n "$(find "$root/curl/requests" -name failed -print -quit)" ]; then
    reason="a scripted curl responder failed"
  fi
  if [ -n "$reason" ]; then
    echo "$spec: $reason" >&2
    failed+=("$spec")
  fi
done
if [ "${#failed[@]}" -gt 0 ]; then
  echo "failed: ${failed[*]}" >&2
  exit 1
fi
