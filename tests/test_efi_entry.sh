#!/usr/bin/env bash
# tests/test_efi_entry.sh — The entry in the firmware leads to the loader
#
# Found on 31.12.2026 with FreeBSD 15.1: made from inside the chroot it said
# \freebsd\loader.efi, and the firmware answered "Not Found".
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 DRY_RUN=0 LIB_DIR="${SCRIPT_DIR}/lib"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
# shellcheck disable=SC1090
for _m in constants logging utils config resume hardware bsdinstall chroot system; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

# efibootmgr as it is: the path without as many characters as the mount point has. In the
# chroot it is given /boot/efi/…, and the mount table says ${MOUNTPOINT}/boot/efi.
_mountpoint="${MOUNTPOINT}/boot/efi"
efibootmgr() {
    local loader=""
    if [[ "$*" == "-v" ]]; then cat "${T}/entries"; return 0; fi
    if [[ -n "${REFUSES:-}" ]]; then return 1; fi
    while [[ $# -gt 0 ]]; do if [[ "$1" == --loader ]]; then loader="$2"; fi; shift; done
    printf ' Boot0006* FreeBSD HD(1,GPT,5b62,0x28,0x82000)/File(x)\n                      %s:%s (null)\n' "${PART:-nda0p1}" "${loader:${#_mountpoint}}" >> "${T}/entries"
}
chroot() { shift; if [[ "$*" == *efibootmgr* ]]; then eval "$(sed 's/.*\(efibootmgr[^2]*\).*/\1/' <<< "$*")"; fi; }
gpart() { echo "40 532480 ${PART:-nda0p1} efi (260M)"; }
is_efi() { [[ -z "${BIOS:-}" ]]; }
TARGET_DISK=nda0

# _entry — the files the entries lead to
_entry() { _system_reassert_efi_entry > "${T}/out" 2>&1; echo "$? $(sed -n 's/^ *nda0p1:\([^ ]*\) .*/\1/p' "${T}/entries" | paste -sd' ' -)"; }
_reset() { : > "${T}/entries"; rm -rf "${MOUNTPOINT}"; mkdir -p "${_mountpoint}/efi/boot"; touch "${_mountpoint}/efi/boot/bootx64.efi"; if [[ -z "${1:-}" ]]; then mkdir "${_mountpoint}/efi/freebsd"; touch "${_mountpoint}/efi/freebsd/loader.efi"; fi; }

echo "=== The entry in the firmware ==="
_reset
assert_eq "it leads to the loader" "0 /efi/freebsd/loader.efi" "$(_entry)"
assert_eq "…a file that is there" "yes" "$([[ -f "${_mountpoint}$(sed -n 's/^ *nda0p1:\([^ ]*\) .*/\1/p' "${T}/entries")" ]] && echo yes || echo no)"
assert_eq "once more (--resume): no second one" "0 /efi/freebsd/loader.efi" "$(_entry)"
_reset; printf ' Boot0001* FreeBSD\n                      nda0p1:/freebsd/loader.efi (null)\n Boot0002* FreeBSD\n                      nda1p1:/efi/freebsd/loader.efi (null)\n' > "${T}/entries"
assert_eq "a dead one of an older version and one of another disk do not count" "0 /freebsd/loader.efi /efi/freebsd/loader.efi" "$(_entry)"
# da0p1 is also the end of nda0p1
_reset; printf ' Boot0002* FreeBSD\n                      nda0p1:/efi/freebsd/loader.efi (null)\n' > "${T}/entries"
assert_eq "one of a disk whose name ends like ours" "0 yes" "$(PART=da0p1 _entry | cut -d' ' -f1) $(grep -q ' da0p1:/efi/freebsd/loader.efi' "${T}/entries" && echo yes || echo no)"
_reset; printf ' Boot0006  FreeBSD\n                      nda0p1:/efi/freebsd/loader.efi (null)\n' > "${T}/entries"
assert_eq "ours, but switched off: a new one" "0 /efi/freebsd/loader.efi /efi/freebsd/loader.efi" "$(_entry)"
_reset; printf ' Boot0002* Windows\n\nUnreferenced Variables:\n Boot0006* FreeBSD\n                      nda0p1:/efi/freebsd/loader.efi (null)\n' > "${T}/before"; cp "${T}/before" "${T}/entries"
assert_eq "ours, but not in the boot order: a new one" "0 /efi/freebsd/loader.efi /efi/freebsd/loader.efi" "$(_entry)"
_reset only-the-fallback
assert_eq "no loader of its own on the ESP: the fallback" "0 /efi/boot/bootx64.efi" "$(_entry)"
_reset; rm -rf "${_mountpoint}/efi"
assert_eq "none at all: no entry" "0 " "$(_entry)"
_reset
assert_eq "the firmware refuses: said, and the installation goes on" "0  yes" "$(REFUSES=1 _entry) $(grep -q 'took no entry' "${T}/out" && echo yes)"
assert_eq "BIOS: nothing" "0 " "$(BIOS=1 _entry)"
assert_eq "a dry run: nothing" "0 " "$(DRY_RUN=1 _entry)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
