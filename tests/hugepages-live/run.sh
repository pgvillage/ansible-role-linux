#!/bin/bash
# Tests the huge pages tasks with linux_hugepages_apply: true, which Molecule can't: a container shares the kernel of
# its host. This changes the kernel settings of the machine it runs on, so only run it on a throwaway VM, such as a
# GitHub runner.
set -euo pipefail

if [ "${CI:-}" != true ]; then
  echo "This changes kernel settings. Run it on a throwaway VM only, with CI=true." >&2
  exit 1
fi

cd "$(dirname "$0")/../.."
workdir=$(mktemp -d)
holder=""
trap '[ -z "${holder}" ] || kill "${holder}" 2>/dev/null || true; rm -rf "${workdir}"' EXIT
mkdir "${workdir}/roles"
ln -s "${PWD}" "${workdir}/roles/pgvillage.linux"
export ANSIBLE_ROLES_PATH="${workdir}/roles"

conf=/etc/sysctl.d/pgvillage-hugepages.conf
unit=pgvillage-transparent-hugepages.service
thp=/sys/kernel/mm/transparent_hugepage

# play <enabled> <number of pages> [ansible-playbook options]
play() {
  local vars="{\"linux_hugepages_enabled\": $1, \"linux_nr_hugepages\": $2, \"linux_hugepages_apply\": true}"
  ansible-playbook -i localhost, tests/hugepages-live/playbook.yml -e "${vars}" "${@:3}" | tee "${workdir}/play.log"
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
nr_hugepages() { cat /proc/sys/vm/nr_hugepages; }
meminfo() { awk -v key="$1:" '$1 == key { print $2 }' /proc/meminfo; }
selected() { sed 's/.*\[\(.*\)\].*/\1/' "$1"; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }

echo "=== Start: nr_hugepages $(nr_hugepages), THP $(selected "${thp}/enabled")"
check "no huge pages reserved at the start" 0 "$(nr_hugepages)"

echo "=== A dry run on a new host works, and changes nothing"
play true 16 --check
check "nr_hugepages" 0 "$(nr_hugepages)"
check "sysctl file exists" no "$(exists "${conf}")"

echo "=== Switch on"
play true 16
check "nr_hugepages" 16 "$(nr_hugepages)"
check "sysctl file" "vm.nr_hugepages = 16" "$(grep -v '^#' "${conf}")"
check "THP enabled" never "$(selected "${thp}/enabled")"
check "THP defrag" never "$(selected "${thp}/defrag")"
check "THP unit is active" active "$(systemctl is-active "${unit}")"
check "THP unit is enabled" enabled "$(systemctl is-enabled "${unit}")"

echo "=== A second run changes nothing"
play true 16
unchanged "second run without changes"

echo "=== Lower the number while a process uses all pages (like PostgreSQL with huge_pages=on)"
python3 - "${workdir}/ready" <<'PY' &
import mmap, sys, time
MAP_HUGETLB = 0x40000
size = 16 * 2 * 1024 * 1024
memory = mmap.mmap(-1, size, flags=mmap.MAP_SHARED | mmap.MAP_ANONYMOUS | MAP_HUGETLB)
for offset in range(0, size, 2 * 1024 * 1024):
    memory[offset] = 1
open(sys.argv[1], "w").close()
time.sleep(600)
PY
holder=$!
for _ in $(seq 1 20); do [ -e "${workdir}/ready" ] && break; sleep 0.5; done
check "the process uses the huge pages" yes "$(exists "${workdir}/ready")"
play true 8
check "nr_hugepages" 8 "$(nr_hugepages)"
check "HugePages_Total (8 reserved, 8 surplus)" 16 "$(meminfo HugePages_Total)"
check "HugePages_Surp" 8 "$(meminfo HugePages_Surp)"
play true 8
unchanged "second run without changes, with surplus pages"
kill "${holder}"
wait "${holder}" || true
holder=""
check "HugePages_Total after the process stopped" 8 "$(meminfo HugePages_Total)"

echo "=== Switch off: the config is removed, the running kernel isn't touched"
play false 0
check "sysctl file exists" no "$(exists "${conf}")"
check "THP unit exists" no "$(exists "/etc/systemd/system/${unit}")"
check "nr_hugepages" 8 "$(nr_hugepages)"
play false 0
unchanged "second run without changes, switched off"

echo "=== All checks passed"
