#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${STRAPS_ROOT:?set STRAPS_ROOT to a straps checkout}"
straps=$(cd "$STRAPS_ROOT" && pwd -P)
for tool in bwrap nvim busted nlua bash env git jj; do
  path=$(command -v "$tool") || { echo "sandbox.sh: $tool is not on PATH" >&2; exit 1; }
  case "$(readlink -f "$path")" in
    /nix/store/*) ;;
    *) echo "sandbox.sh: $tool resolves outside /nix/store, which the sandbox does not mount; run inside nix develop" >&2; exit 1 ;;
  esac
done

binds=(--ro-bind "$here" "$here")
switches=()
while IFS= read -r name; do
  case "$name" in *_MUTATION|*_MUTANT|*_COUNTERFACTUAL) switches+=(--setenv "$name" "${!name}") ;; esac
done < <(compgen -e)
[ "$straps" = "$here" ] || binds+=(--ro-bind "$straps" "$straps")

exec bwrap --unshare-all --die-with-parent --new-session --clearenv \
  --setenv PATH "$PATH" --setenv TERM dumb --setenv STRAPS_ROOT "$straps" --setenv TMPDIR /tmp --setenv CLASSIFIER_TEST_NO_NETWORK 1 \
  --setenv CLASSIFIER_TEST_TIMEOUT "${CLASSIFIER_TEST_TIMEOUT:-600}" \
  --ro-bind /nix /nix --tmpfs /nix/var --proc /proc --dev /dev --tmpfs /tmp \
  --ro-bind "$(readlink -f "$(command -v bash)")" /bin/sh --ro-bind "$(readlink -f "$(command -v env)")" /usr/bin/env \
  --ro-bind-try /etc/passwd /etc/passwd --ro-bind-try /etc/group /etc/group \
  "${binds[@]}" "${switches[@]}" --chdir "$here" \
  bash "$here/tests/run.sh" "$@"
