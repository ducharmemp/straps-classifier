#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${STRAPS_ROOT:?set STRAPS_ROOT to a straps checkout}"
straps=$(cd "$STRAPS_ROOT" && pwd -P)
for tool in bwrap nvim busted nlua bash env git jj date systemd-run systemctl timeout; do
  path=$(command -v "$tool") || { echo "sandbox.sh: $tool is not on PATH" >&2; exit 1; }
  case "$(readlink -f "$path")" in
    /nix/store/*) ;;
    *) echo "sandbox.sh: $tool resolves outside /nix/store, which the sandbox does not mount; run inside nix develop" >&2; exit 1 ;;
  esac
done

fail() { echo "sandbox.sh: $*" >&2; exit 1; }
launcher_start() {
  local stat fields
  [[ $1 =~ ^[1-9][0-9]*$ ]] && read -r stat < "/proc/$1/stat" || return 1
  read -ra fields <<< "${stat##*) }"
  [[ ${fields[0]} != Z && ${fields[0]} != X && ${fields[19]} =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${fields[19]}"
}

unit="${CLASSIFIER_SANDBOX_UNIT:-classifier-test-sandbox-$$-$(date +%s).service}"
[[ $unit =~ ^classifier-test-sandbox-[a-zA-Z0-9-]+\.service$ ]] || fail "invalid unit name: $unit"
if [ "${CLASSIFIER_SANDBOX_INNER:-}" = 1 ]; then
  cgline=$(</proc/self/cgroup)
  [[ $cgline = 0::* ]] || fail "cgroup v2 required: $cgline"
  cg=${cgline#0::}
  [[ ${cg##*/} = "$unit" ]] || fail "not running in systemd unit $unit (cgroup: $cg)"
  dir=/sys/fs/cgroup$cg
  for file in memory.max memory.swap.max pids.max cpu.max; do
    [ -r "$dir/$file" ] || fail "cannot read $dir/$file; containment unverified"
  done
  mem=$(<"$dir/memory.max")
  pids=$(<"$dir/pids.max")
  read -r quota period < "$dir/cpu.max"
  [[ $mem =~ ^[0-9]{1,10}$ ]] && (( mem > 0 && mem <= 8589934592 )) || fail "invalid memory.max: $mem"
  [[ $(<"$dir/memory.swap.max") = 0 ]] || fail "memory.swap.max must be zero"
  [[ $pids =~ ^[0-9]{1,3}$ ]] && (( pids > 0 && pids <= 512 )) || fail "invalid pids.max: $pids"
  [[ $quota =~ ^[0-9]{1,7}$ && $period =~ ^[0-9]{1,6}$ ]] && (( quota > 0 && period > 0 && quota <= 4 * period )) || fail "invalid cpu.max: $quota $period"
  settings=$(timeout -k 1 3 systemctl --user show "$unit" -p Transient -p KillMode -p OOMPolicy -p RuntimeMaxUSec -p NoNewPrivileges) || fail "cannot verify service settings"
  for setting in Transient=yes KillMode=control-group OOMPolicy=kill NoNewPrivileges=yes; do
    [[ $'\n'$settings$'\n' = *$'\n'"$setting"$'\n'* ]] || fail "missing service setting: $setting"
  done
  [[ $settings = *RuntimeMaxUSec=* && $settings != *RuntimeMaxUSec=infinity* ]] || fail "missing service runtime limit"
  birth=$(launcher_start "${CLASSIFIER_SANDBOX_LAUNCHER_PID:-}") || fail "launcher is gone"
  [[ $birth = "${CLASSIFIER_SANDBOX_LAUNCHER_START:-}" ]] || fail "launcher identity changed"
else
  runtime=${CLASSIFIER_SANDBOX_RUNTIME_MAX_SEC:-5400}
  stop=${CLASSIFIER_SANDBOX_TIMEOUT_STOP_SEC:-10}
  [[ $runtime =~ ^[1-9][0-9]{0,3}$ ]] && (( runtime <= 5400 )) || fail "runtime must be 1–5400 seconds"
  [[ $stop =~ ^([1-9]|10)$ ]] || fail "stop timeout must be 1–10 seconds"
  [[ ${CLASSIFIER_SANDBOX_MEMORY_SWAP_MAX:-0} = 0 ]] || fail "swap limit must be zero"
  birth=$(launcher_start "$$") || fail "cannot identify launcher"
  envargs=("PATH=$PATH" "STRAPS_ROOT=$straps" "CLASSIFIER_SANDBOX_UNIT=$unit" "CLASSIFIER_SANDBOX_INNER=1"
    "CLASSIFIER_SANDBOX_LAUNCHER_PID=$$" "CLASSIFIER_SANDBOX_LAUNCHER_START=$birth")
  if [ -n "${CLASSIFIER_TEST_TIMEOUT:-}" ]; then envargs+=("CLASSIFIER_TEST_TIMEOUT=$CLASSIFIER_TEST_TIMEOUT"); fi
  while IFS= read -r name; do
    case "$name" in *_MUTATION|*_MUTANT|*_COUNTERFACTUAL) envargs+=("$name=${!name}") ;; esac
  done < <(compgen -e)
  exec systemd-run --user --wait --pipe --collect --unit="$unit" \
    -p Type=exec -p TimeoutStartSec=10 \
    -p "MemoryMax=${CLASSIFIER_SANDBOX_MEMORY_MAX:-8G}" -p MemorySwapMax=0 \
    -p "CPUQuota=${CLASSIFIER_SANDBOX_CPU_QUOTA:-400%}" \
    -p "TasksMax=${CLASSIFIER_SANDBOX_TASKS_MAX:-512}" \
    -p "RuntimeMaxSec=$runtime" -p "TimeoutStopSec=$stop" \
    -p KillMode=control-group -p OOMPolicy=kill -p NoNewPrivileges=yes \
    -- "$(command -v env)" "${envargs[@]}" "$(command -v bash)" "$here/tests/sandbox.sh" "$@"
fi

binds=(--ro-bind "$here" "$here")
switches=()
while IFS= read -r name; do
  case "$name" in *_MUTATION|*_MUTANT|*_COUNTERFACTUAL) switches+=(--setenv "$name" "${!name}") ;; esac
done < <(compgen -e)
[ "$straps" = "$here" ] || binds+=(--ro-bind "$straps" "$straps")

command=(bash "$here/tests/run.sh" "$@")
if [[ $# = 1 && $1 = --check-containment ]]; then
  printf 'memory.max=%s memory.swap.max=0 cpu.max=%s/%s pids.max=%s\n%s\n' "$mem" "$quota" "$period" "$pids" "$settings"
  command=(bash -ec '
    [[ ! -e /nix/var/nix/daemon-socket/socket ]]
    IFS= read -r header < /proc/net/route
    [[ $(< /proc/net/route) = "$header" ]]
    awk -v root="$1" -v straps="$STRAPS_ROOT" '\''
      $5 == root || $5 == straps || $5 == "/nix" { ro[$5] = ($6 ~ /^ro(,|$)/) }
      $5 == "/tmp" && $0 ~ / - tmpfs / { tmp = 1 }
      END { exit !(ro[root] && ro[straps] && ro["/nix"] && tmp) }
    '\'' /proc/self/mountinfo
    printf "bwrap mount and network checks passed\n"
  ' bash "$here")
fi

exec bwrap --unshare-all --die-with-parent --new-session --clearenv \
  --setenv PATH "$PATH" --setenv TERM dumb --setenv STRAPS_ROOT "$straps" --setenv TMPDIR /tmp --setenv CLASSIFIER_TEST_NO_NETWORK 1 \
  --setenv CLASSIFIER_TEST_TIMEOUT "${CLASSIFIER_TEST_TIMEOUT:-600}" \
  --ro-bind /nix /nix --tmpfs /nix/var --proc /proc --dev /dev --tmpfs /tmp \
  --ro-bind "$(readlink -f "$(command -v bash)")" /bin/sh --ro-bind "$(readlink -f "$(command -v env)")" /usr/bin/env \
  --ro-bind-try /etc/passwd /etc/passwd --ro-bind-try /etc/group /etc/group \
  "${binds[@]}" "${switches[@]}" --chdir "$here" \
  "${command[@]}"