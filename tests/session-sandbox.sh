#!/bin/bash -p
set -euo pipefail
if (( $# == 0 )); then
  printf 'usage: bash tests/session-sandbox.sh /nix/store/...-session-sandbox [CASE ARM | --check-launcher | --pairs-dev | --pairs-final]\n' >&2
  exit 2
fi
runtime=$1
shift
if [[ ! $runtime =~ ^/nix/store/[a-z0-9]{32}-session-sandbox$ || -L $runtime || ! -x $runtime/bin/session-sandbox ]]; then
  printf 'session-sandbox: expected an installed, absolute session-sandbox store path\n' >&2
  exit 2
fi
exec "$runtime/bin/session-sandbox" "$@"
