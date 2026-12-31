#!/usr/bin/env bash
# tests/test_refusal.sh — When the installer has to stop before it touches a disk
#
# Found on 31.12.2026 with the real bsdinstall of FreeBSD 15.1 in a virtual machine:
#   - next to a disk with FreeBSD, zfsboot formats the boot partition of THAT disk: it goes
#     by the label efiboot0, and every disk made by it has one
#   - PARTITION_SCHEME=dual-boot passed the check, and the whole disk was erased
#   - --install erased whatever disk has the name from the file, without a question
#   - the medium the installer runs from was on the list of disks to install to
# Until each of these is put right, the installer refuses.
#
# The disks are files, and the commands answer as the real ones did there.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

mkdir -p "${T}/bin" "${T}/tmp"
export CALLS="${T}/calls" D="${T}/disks" ROOT_IS="${T}/root-is"
# shellcheck disable=SC2016  # expanded when they run
{
    # Partitions with their types, or with -l with their labels
    printf '%s\n' '#!/bin/sh' 'echo "gpart $*" >> "${CALLS}"' 'if [ "$1" != show ]; then exit 0; fi' 'shift; f=table' \
        'while [ "${1#-}" != "$1" ]; do case "$1" in *l*) f=labels ;; esac; shift; done' \
        'for d in ${1:-$(ls "${D}")}; do' '  [ -s "${D}/${d#/dev/}/${f}" ] || { echo "gpart: No such geom: ${d}." >&2; [ $# -eq 0 ] || exit 1; continue; }' \
        '  cat "${D}/${d#/dev/}/${f}"' 'done' > "${T}/bin/gpart"
    printf '%s\n' '#!/bin/sh' 'case "$*" in *kern.disks*) echo $(ls "${D}") ;; *bootmethod*) echo UEFI ;; *) exit 1 ;; esac' > "${T}/bin/sysctl"
    printf '%s\n' '#!/bin/sh' 'echo "mount $*" >> "${CALLS}"' 'if [ "$*" = -p ]; then printf "%s\t/\tufs\tro\t1 1\n" "$(cat "${ROOT_IS}")"; fi' > "${T}/bin/mount"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "  msdosfs/EFISYS  N/A  da0s1" "  ufs/FreeBSD_Install  N/A  da0s2a"' > "${T}/bin/glabel"
    # zroot is what the machine runs from in one of the cases
    printf '%s\n' '#!/bin/sh' 'echo "zpool $*" >> "${CALLS}"' 'if [ "$1 $2" = "list -v" ]; then printf "zroot\t19G\n\t/dev/nda0p4\t19G\n"; fi' > "${T}/bin/zpool"
    # The start of a disk: nothing but zeros, or something
    printf '%s\n' '#!/bin/sh' 'for a; do case "$a" in if=/dev/*) d="${a#if=/dev/}" ;; esac; done' \
        'if [ -e "${D}/${d}/unreadable" ]; then exit 1; fi' 'head -c 1048576 /dev/zero' 'if [ -e "${D}/${d}/data" ]; then echo data; fi' > "${T}/bin/dd"
    printf '%s\n' '#!/bin/sh' 'printf "Geom name: %s\n1. Name: %s\n   Mediasize: 2000398934016 (1.8T)\n   descr: Samsung SSD 990 PRO\n   ident: S-%s\n" "$3" "$3" "$3"' > "${T}/bin/geom"
}
for _cmd in zfs umount swapoff swapinfo geli bsdinstall chroot reboot kenv pciconf; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $*" >> "${CALLS}"\n' "${_cmd}" > "${T}/bin/${_cmd}"
done
chmod +x "${T}/bin/"*
export PATH="${T}/bin:${PATH}" TMPDIR="${T}/tmp" GUM_BACKEND=0
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" INSTALLER_PID_FILE="${T}/installer.pid"
unset ZFS_POOL_NAME BSDINSTALL_SCRIPT

# _disk <name> [<partition> <type> <label>]... — "-" for no label
_disk() {
    local name="$1"; shift
    mkdir -p "${D}/${name}"
    if [[ $# -eq 0 ]]; then return 0; fi
    touch "${D}/${name}/data"
    local file
    for file in table labels; do printf '=>      40  41942960    %s  GPT  (20G)\n' "${name}" > "${D}/${name}/${file}"; done
    while [[ $# -gt 0 ]]; do
        printf '        40    532480  %s  %s  (260M)\n' "$1" "$2" >> "${D}/${name}/table"
        printf '        40    532480  %s  %s  (260M)\n' "$1" "$([[ "$3" == "-" ]] && echo '(null)' || echo "$3")" >> "${D}/${name}/labels"
        shift 3
    done
    printf '  41940992      2008  - free -  (1004K)\n' >> "${D}/${name}/table"
}
# The medium of FreeBSD 15.1 as it is: MBR, and in the second slice a table of its own
_medium() { _disk da0 da0s1 efi - da0s2 freebsd -; echo /dev/ufs/FreeBSD_Install > "${ROOT_IS}"; }
_reset() { rm -rf "${D}" "${CHECKPOINT_DIR}"; mkdir -p "${D}"; }
_freebsd() { _disk "$1" "$1p1" efi efiboot0 "$1p2" freebsd-boot gptboot0 "$1p3" freebsd-swap swap0 "$1p4" freebsd-zfs zfs0; }
_windows() { _disk "$1" "$1p1" efi "EFI" "$1p2" ms-reserved - "$1p3" ms-basic-data "Basic"; }

SETTINGS="FS_PROFILE=zfs HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='\$6\$a\$b'"
# _install <disk> [commands] — the phases of install.sh as they are, up to the point where the
# disk would be erased. Prints "erased" or "refused". ANSWER is typed when it asks.
_install() {
    : > "${CALLS}"; : > "${T}/asked"; rm -rf "${CHECKPOINT_DIR}"
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"
      echo "${SETTINGS}; TARGET_DISK='$1'"
      echo 'preflight_checks() { :; }; validate_config() { :; }
            bsdinstall_run() { echo ERASED >> "${CALLS}"; exit 0; }
            dialog_msgbox() { echo "$1|$2" >> "'"${T}"'/asked"; }
            dialog_yesno() { echo "$1|$2" >> "'"${T}"'/asked"; return "${YESNO:-0}"; }
            dialog_inputbox() { echo "$1|$2" >> "'"${T}"'/asked"; echo "${ANSWER:-}"; }'
      echo "${2:-}"
      echo 'screen_progress'; } > "${T}/installer.sh"
    bash "${T}/installer.sh" ${UNATTENDED:+--non-interactive} > "${T}/out" 2>&1 < /dev/null || true
    if grep -q '^ERASED' "${CALLS}"; then echo erased; else echo refused; fi
}
_says() { if grep -qE -- "$1" "${T}/out"; then echo yes; else echo no; fi; }
_changed() { grep -cE '^(gpart (destroy|create|add|modify)|zpool (export|labelclear|destroy)|geli (clear|detach)|bsdinstall|swapoff|umount)' "${CALLS}" || true; }

echo "=== (a) FreeBSD on another disk ==="
_reset; _medium; _freebsd nda0; _disk nda1
assert_eq "FreeBSD on nda0, a new disk nda1: refused" "refused" "$(ANSWER=YES _install nda1)"
assert_eq "…it names the other disk" "yes" "$(_says 'nda0')"
assert_eq "…and says that nothing was changed" "yes" "$(_says 'Nothing was changed')"
assert_eq "…which is true" "0" "$(_changed)"
assert_eq "…nobody is asked to type YES first" "0" "$(grep -c YES "${T}/asked" || true)"
_reset; _medium; _freebsd nda1; _disk nda0
assert_eq "the other way round: refused as well" "refused" "$(ANSWER=YES _install nda0)"
_reset; _medium; _disk nda0 nda0p1 efi efiboot0 nda0p2 linux-data -; _disk nda1
assert_eq "no FreeBSD, but a boot partition of that label" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk nda0 nda0p1 freebsd-ufs -; _disk nda1
assert_eq "FreeBSD on UFS" "refused" "$(ANSWER=YES _install nda1)"
_reset; _disk da0 da0p1 efi efiboot0 da0p2 freebsd-ufs rootfs; echo /dev/da0p2 > "${ROOT_IS}"; _disk nda1
assert_eq "the installer runs from an installed FreeBSD with that label" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _windows nda0; _disk nda1
assert_eq "Windows on the other disk: goes on" "erased" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk nda1
assert_eq "the medium itself does not count as a FreeBSD on another disk" "erased" "$(ANSWER=YES _install nda1)"
_reset; _medium; _freebsd nda1
assert_eq "FreeBSD on the chosen disk only: goes on once YES is typed" "erased" "$(ANSWER=YES _install nda1)"

echo "=== (b) Only the whole disk ==="
_scheme() {
    # shellcheck disable=SC1090,SC2034  # read by validate_config
    ( export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DRY_RUN=1 PARTITION_SCHEME="$1"
      TARGET_DISK=nda0 FS_PROFILE=zfs HOSTNAME=box TIMEZONE=UTC LOCALE=en_US.UTF-8 USERNAME=jan ROOT_PASSWORD_HASH=x USER_PASSWORD_HASH=x ESP_PARTITION=nda0p1
      for _m in constants logging utils config; do source "${LIB_DIR}/${_m}.sh"; done
      validate_config 2>/dev/null && echo fine ) || true
}
assert_eq "auto" "fine" "$(_scheme auto)"
assert_eq "not set" "fine" "$(_scheme '')"
for _s in dual-boot manual; do
    assert_eq "${_s}: an error" "yes" "$([[ "$(_scheme "${_s}")" == *PARTITION_SCHEME* ]] && echo yes || echo no)"
    assert_eq "${_s}: it says that the whole disk would be erased" "yes" "$([[ "$(_scheme "${_s}")" == *"whole disk"* ]] && echo yes || echo no)"
done
assert_eq "the first screen does not promise otherwise" "0" "$(grep -c 'preserve other partitions' "${SCRIPT_DIR}/tui/welcome.sh" || true)"

echo "=== (c) A disk with something on it ==="
_reset; _medium; _windows nda0
assert_eq "--install, YES typed" "erased" "$(ANSWER=YES _install nda0)"
assert_eq "…the question names the disk, its size, model and serial number" "yes" "$(grep -q 'nda0' "${T}/asked" && grep -q '1.8T' "${T}/asked" && grep -q '990 PRO' "${T}/asked" && grep -q 'S-nda0' "${T}/asked" && echo yes || echo no)"
assert_eq "…and what is on it" "yes" "$(grep -q 'ms-basic-data' "${T}/asked" && echo yes || echo no)"
assert_eq "--install, something else typed" "refused 0" "$(ANSWER=yes _install nda0) $(_changed)"
assert_eq "--install, nothing typed" "refused 0" "$(ANSWER='' _install nda0) $(_changed)"
assert_eq "unattended: refused, there is nobody to ask" "refused 0" "$(UNATTENDED=1 ANSWER=YES _install nda0) $(_changed)"
assert_eq "…and it asks nothing" "" "$(cat "${T}/asked")"
assert_eq "going on after a run that stopped before the disk: asked as well" "refused" "$(ANSWER='' _install nda0 'checkpoint_set preflight')"
assert_eq "typed in the wizard a moment ago: not asked again" "erased 0" "$(ANSWER='' _install nda0 '_ERASE_CONFIRMED=nda0') $(grep -c YES "${T}/asked" || true)"
assert_eq "…for that disk only" "refused" "$(ANSWER='' _install nda0 '_ERASE_CONFIRMED=nda1')"
_ERASE_CONFIRMED=nda0; export _ERASE_CONFIRMED
assert_eq "…and not from the environment" "refused" "$(ANSWER='' _install nda0)"
unset _ERASE_CONFIRMED
_reset; _medium; _disk nda0
assert_eq "an empty disk: no question" "erased 0" "$(ANSWER='' _install nda0) $(grep -c YES "${T}/asked" || true)"
assert_eq "…unattended as well" "erased" "$(UNATTENDED=1 _install nda0)"
touch "${D}/nda0/data"
assert_eq "no partitions, but it does not start with zeros (LUKS, LVM, ZFS on the disk itself)" "refused" "$(UNATTENDED=1 _install nda0)"
rm "${D}/nda0/data"; touch "${D}/nda0/unreadable"
assert_eq "a disk that cannot be read is not an empty one" "refused" "$(UNATTENDED=1 _install nda0)"

echo "=== (d) The medium the installer runs from ==="
_list() {
    # shellcheck disable=SC1090
    ( export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib"
      for _m in constants logging utils resume hardware; do source "${LIB_DIR}/${_m}.sh"; done
      detect_disks 2>/dev/null || true; get_disk_list_for_dialog | grep '^/dev/' | paste -sd' ' - || true )
}
_reset; _medium; _disk nda0
assert_eq "the medium of 15.1 (da0s2a) is not on the list" "/dev/nda0" "$(_list)"
assert_eq "--install to it: refused" "refused 0" "$(ANSWER=YES _install da0) $(_changed)"
assert_eq "…it says why" "yes" "$(_says 'da0.*runs from')"
echo /dev/da0p2 > "${ROOT_IS}"
assert_eq "a partition" "/dev/nda0" "$(_list)"
echo zroot/ROOT/default > "${ROOT_IS}"; _disk nda10; _disk nda1
assert_eq "a pool: the disks it is made of, and only those" "/dev/da0 /dev/nda1 /dev/nda10" "$(_list)"
assert_eq "…--install to it: refused" "refused 0" "$(ANSWER=YES _install nda0) $(_changed)"
echo /dev/nda0p3.eli > "${ROOT_IS}"
assert_eq "an encrypted partition" "/dev/da0 /dev/nda1 /dev/nda10" "$(_list)"
echo /dev/iso9660/15_1_RELEASE > "${ROOT_IS}"
assert_eq "a CD: every disk is on the list" "/dev/da0 /dev/nda0 /dev/nda1 /dev/nda10" "$(_list)"

echo "=== The wizard ==="
# _screen <function> <commands before> <commands after> — with everybody typing what ANSWER says
_screen() {
    # shellcheck disable=SC1090,SC2034
    ( export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data" COUNTDOWN_DEFAULT=0
      for _m in constants logging utils dialog config resume hardware bsdinstall; do source "${LIB_DIR}/${_m}.sh"; done
      for _m in disk_select summary progress; do source "${TUI_DIR}/${_m}.sh"; done
      validate_config() { :; }; sleep() { :; }; dialog_gauge() { cat > /dev/null; }; dialog_yesno() { return 0; }
      dialog_msgbox() { echo "$1|$2" >> "${T}/asked"; }; dialog_inputbox() { echo "${ANSWER:-}"; }
      dialog_menu() { echo "/dev/${CHOICE}"; }; AVAILABLE_DISKS=("${CHOICE}|1T|x|nvme")
      unset TARGET_DISK; eval "$2"; rc=0; "$1" 2>/dev/null || rc=$?; echo "${rc} $(eval "$3")" )
}
_reset; _medium; _freebsd nda0; _disk nda1; : > "${T}/asked"
assert_eq "a disk next to a FreeBSD is refused where it is chosen" "1 " "$(CHOICE=nda1 ANSWER=ERASE _screen screen_disk_select : 'echo "${TARGET_DISK:-}"')"
assert_eq "…with the reason in a window" "yes" "$(grep -q 'nda0.*efiboot0' "${T}/asked" && echo yes || echo no)"
_reset; _medium; _windows nda0; _disk nda1
assert_eq "next to Windows it is taken" "0 nda1" "$(CHOICE=nda1 ANSWER=ERASE _screen screen_disk_select : 'echo "${TARGET_DISK:-}"')"
assert_eq "YES in the summary counts for the disk shown there" "0 nda1" "$(CHOICE=nda1 ANSWER=YES _screen screen_summary 'TARGET_DISK=nda1' 'echo "${_ERASE_CONFIRMED}"')"
assert_eq "…anything else does not" "1 " "$(CHOICE=nda1 ANSWER=yes _screen screen_summary 'TARGET_DISK=nda1' 'echo "${_ERASE_CONFIRMED}"')"

echo "=== Not the name of a whole disk ==="
_reset; _medium; _windows nda0
for _n in nda0p3 /dev/nda0 nvd0 gpt/efiboot0; do
    assert_eq "${_n}: refused" "refused 0" "$(ANSWER=YES _install "${_n}") $(_changed)"
done

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
