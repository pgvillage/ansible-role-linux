#!/bin/bash
# Tests the overcommit tasks with linux_overcommit_apply: true, which Molecule can't: a container shares the kernel of
# its host. This limits the memory of the machine it runs on, so only run it on a throwaway VM, such as a GitHub runner.
set -euo pipefail

if [ "${CI:-}" != true ]; then
  echo "This changes kernel settings. Run it on a throwaway VM only, with CI=true." >&2
  exit 1
fi

cd "$(dirname "$0")/../.."
workdir=$(mktemp -d)
holder=""
cleanup() {
  [ -z "${holder}" ] || kill "${holder}" 2>/dev/null || true
  # Back to the kernel default, so the rest of the CI job isn't limited
  sudo sysctl -q -w vm.overcommit_memory=0 || true
  rm -rf "${workdir}"
}
trap cleanup EXIT
mkdir "${workdir}/roles"
ln -s "${PWD}" "${workdir}/roles/pgvillage.linux"
export ANSIBLE_ROLES_PATH="${workdir}/roles"

conf=/etc/sysctl.d/pgvillage-overcommit.conf
nr_hugepages=16
reserve_mb=2048

# play <enabled> <reserve in MB, or default> [ansible-playbook options]
play() {
  local reserve=""
  [ "$2" = default ] || reserve="\"linux_overcommit_reserve_mb\": $2,"
  local vars="{\"linux_overcommit_enabled\": $1, ${reserve} \"linux_overcommit_apply\": true,
    \"linux_hugepages_enabled\": true, \"linux_nr_hugepages\": ${nr_hugepages}}"
  ansible-playbook -i localhost, tests/overcommit-live/playbook.yml -e "${vars}" "${@:3}" | tee "${workdir}/play.log"
}
# check <description> <expected> <actual>
check() {
  if [ "$2" != "$3" ]; then
    echo "::error::$1: expected '$2', got '$3'"
    exit 1
  fi
  echo "ok: $1 ($3)"
}
unchanged() { check "$1" 1 "$(grep -c 'changed=0 ' "${workdir}/play.log")"; }
# refused <description> <reserve in MB> <text in the error>: the role must stop with this error, and change nothing
refused() {
  if play true "$2"; then
    echo "::error::$1: the role should have stopped"
    exit 1
  fi
  check "$1: the error explains why" yes "$(if grep -q "$3" "${workdir}/play.log"; then echo yes; else echo no; fi)"
  untouched "$1"
}
untouched() {
  check "$1: overcommit_memory" 0 "$(overcommit memory)"
  check "$1: sysctl file exists" no "$(exists "${conf}")"
}
overcommit() { cat "/proc/sys/vm/overcommit_$1"; }
meminfo() { awk -v key="$1:" '$1 == key { print $2 }' /proc/meminfo; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }
# allocate <kB>: ask the kernel for memory without using it
allocate() {
  python3 - "$1" <<'PY'
import errno, mmap, sys
try:
    mmap.mmap(-1, int(sys.argv[1]) * 1024, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    print("granted")
except OSError as error:
    print("refused" if error.errno == errno.ENOMEM else error)
PY
}

mem_total=$(meminfo MemTotal)
swap_total=$(meminfo SwapTotal)
# The kernel doesn't subtract huge pages from vm.overcommit_kbytes, so the role must. It does add swap by itself.
expected=$((mem_total - nr_hugepages * $(meminfo Hugepagesize) - reserve_mb * 1024))

echo "=== Start: RAM ${mem_total} kB, swap ${swap_total} kB, committed $(meminfo Committed_AS) kB"
check "overcommit_memory at the start" 0 "$(overcommit memory)"
check "without a limit, the kernel promises more than is safe" granted "$(allocate $((expected + swap_total)))"

echo "=== Switched off, the role changes nothing"
play false "${reserve_mb}"
unchanged "switched off"
untouched "switched off"

echo "=== A dry run works, and changes nothing"
play true "${reserve_mb}" --check
untouched "dry run"

echo "=== A reserve larger than the RAM is refused"
refused "reserve too large" $((mem_total / 1024 + 1024)) linux_overcommit_reserve_mb

echo "=== A limit below what is already committed is refused: every program would get errors right away"
python3 - "${workdir}/ready" $((swap_total + 2 * 1024 * 1024)) <<'PY' &
import mmap, sys, time
memory = mmap.mmap(-1, int(sys.argv[2]) * 1024, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
open(sys.argv[1], "w").close()
time.sleep(600)
PY
holder=$!
for _ in $(seq 1 20); do [ -e "${workdir}/ready" ] && break; sleep 0.5; done
check "the process holds its memory" yes "$(exists "${workdir}/ready")"
refused "limit below the committed memory" $((mem_total / 1024 - 1024)) Committed_AS
kill "${holder}"
wait "${holder}" || true
holder=""

echo "=== Switch on"
play true "${reserve_mb}"
check "overcommit_memory" 2 "$(overcommit memory)"
check "overcommit_kbytes" "${expected}" "$(overcommit kbytes)"
check "CommitLimit is our limit plus swap" $((expected + swap_total)) "$(meminfo CommitLimit)"
# The limit comes first: with overcommit_memory=2 and no limit of its own, the kernel uses 50% of the RAM
check "sysctl file" "vm.overcommit_kbytes = ${expected} vm.overcommit_memory = 2" "$(grep -v '^#' "${conf}" | xargs)"

echo "=== The kernel now refuses what it can't promise, and still grants normal requests"
check "too much memory" refused "$(allocate $((expected + swap_total)))"
check "a normal amount of memory" granted "$(allocate $((100 * 1024)))"

echo "=== A second run changes nothing"
play true "${reserve_mb}"
unchanged "second run without changes"

echo "=== The default reserve: 10% of the RAM, and at least 1 GB"
default_mb=$((mem_total / 1024 / 10))
[ "${default_mb}" -ge 1024 ] || default_mb=1024
play true default
check "overcommit_kbytes" $((expected + (reserve_mb - default_mb) * 1024)) "$(overcommit kbytes)"

echo "=== Switch off: the config is removed, the running kernel isn't touched"
play false "${reserve_mb}"
check "sysctl file exists" no "$(exists "${conf}")"
check "overcommit_memory" 2 "$(overcommit memory)"
play false "${reserve_mb}"
unchanged "second run without changes, switched off"

echo "=== All checks passed"
