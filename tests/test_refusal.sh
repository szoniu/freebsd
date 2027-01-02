#!/usr/bin/env bash
# tests/test_refusal.sh — When the installer has to stop before it touches a disk
#
# Found on 31.12.2026 with the real bsdinstall of FreeBSD 15.1 in a virtual machine:
#   - next to a disk with FreeBSD, zfsboot formatted the boot partition of THAT disk: it goes
#     by the label efiboot0, and every disk made by it has one. Put right for the zfsboot
#     that is known (tests/test_own_names.sh)
#   - PARTITION_SCHEME=dual-boot passed the check, and the whole disk was erased
#   - --install erased whatever disk has the name from the file, without a question
#   - the medium the installer runs from was on the list of disks to install to
# Where that is not put right, the installer refuses.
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
# D: a directory for every disk. G: one for every partition table, by the name gpart has for it
export CALLS="${T}/calls" D="${T}/disks" G="${T}/tables" ROOT_IS="${T}/root-is" POOL_ON="${T}/pool-on" LABELS="${T}/labels"
# The type in the fourth column, or with -l the label; a number in the third, or with -p the name
cat > "${T}/bin/gpart" <<'STUB'
#!/bin/sh
echo "gpart $*" >> "${CALLS}"
if [ "$1" != show ]; then exit 0; fi
shift; f=types names=0
while [ "${1#-}" != "$1" ]; do case "$1" in *l*) f=labels ;; esac; case "$1" in *p*) names=1 ;; esac; shift; done
if [ $# -eq 0 ]; then set -- $(cd "${G}" && find . -name types | sed 's|^\./||; s|/types$||' | sort); fi
for g; do
    if [ ! -s "${G}/${g}/${f}" ]; then echo "gpart: No such geom: ${g}." >&2; exit 1; fi
    if [ ${names} -eq 1 ]; then cat "${G}/${g}/${f}"; else sed "/^=>/!s|  ${g}[ps]*\([0-9a-h]*\)  |  \1  |" "${G}/${g}/${f}"; fi
done
STUB
cat > "${T}/bin/sysctl" <<'STUB'
#!/bin/sh
case "$*" in *kern.disks*) echo $(ls "${D}") ;; *bootmethod*) echo UEFI ;; *) exit 1 ;; esac
STUB
cat > "${T}/bin/mount" <<'STUB'
#!/bin/sh
echo "mount $*" >> "${CALLS}"
if [ "$*" = -p ]; then printf "%s\t/\tufs\tro\t1 1\n" "$(cat "${ROOT_IS}")"; fi
STUB
printf '#!/bin/sh\ncat "${LABELS}"\n' > "${T}/bin/glabel"
cat > "${T}/bin/zpool" <<'STUB'
#!/bin/sh
echo "zpool $*" >> "${CALLS}"
if [ "$*" = "list -H -o name" ] && [ "$(cat "${POOL_ON}")" != none ]; then echo zroot; fi
if [ "$1 $2" = "list -v" ]; then printf "zroot\t19G\n\t/dev/%s\t19G\n" "$(cat "${POOL_ON}")"; fi
STUB
# A disk of 20480 MiB and a half: zeros, and something in one of its MiB (the file "data")
cat > "${T}/bin/dd" <<'STUB'
#!/bin/sh
skip=0 count=1
for a; do case "$a" in if=/dev/*) d="${a#if=/dev/}" ;; skip=*) skip="${a#skip=}" ;; count=*) count="${a#count=}" ;; esac; done
if [ -e "${D}/${d}/unreadable" ]; then exit 1; fi
head -c 1048576 /dev/zero
if [ -s "${D}/${d}/data" ]; then at=$(cat "${D}/${d}/data"); if [ "$at" -ge "$skip" ] && [ "$at" -lt $((skip + count)) ]; then echo data; fi; fi
STUB
cat > "${T}/bin/geom" <<'STUB'
#!/bin/sh
printf "Geom name: %s\n1. Name: %s\n   Mediasize: ${SIZE:-21475360768} (1.8T)\n   descr: Samsung SSD 990 PRO\n   ident: S-%s\n" "$3" "$3" "$3"
STUB
# zdb -l and fstyp as they answer on 15.1: the label of a partition is in the file labels-of-<name>
cat > "${T}/bin/zdb" <<'STUB'
#!/bin/sh
cat "${T}/zfs-on-$(basename "$2")" 2>/dev/null || exit 1
STUB
printf '#!/bin/sh\ncase "$1" in /dev/*) ;; *) echo "fstyp: $1: No such file or directory" >&2; exit 1 ;; esac\ncat "${T}/fs-on-$(basename "$1")" 2>/dev/null\n' > "${T}/bin/fstyp"
export T
for _cmd in zfs umount swapoff swapinfo geli bsdinstall chroot reboot kenv pciconf; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $*" >> "${CALLS}"\n' "${_cmd}" > "${T}/bin/${_cmd}"
done
chmod +x "${T}/bin/"*
export PATH="${T}/bin:${PATH}" TMPDIR="${T}/tmp" GUM_BACKEND=0
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" INSTALLER_PID_FILE="${T}/installer.pid"
unset ZFS_POOL_NAME BSDINSTALL_SCRIPT

# _table <name> <scheme> [<partition> <type> <label>]... — "-" for no label
_table() {
    local name="$1" scheme="$2" file; shift 2
    mkdir -p "${G}/${name}"
    for file in types labels; do printf '=>      40  41942960    %s  %s  (20G)\n' "${name}" "${scheme}" > "${G}/${name}/${file}"; done
    while [[ $# -gt 0 ]]; do
        printf '        40    532480  %s  %s  (260M)\n' "$1" "$2" >> "${G}/${name}/types"
        printf '        40    532480  %s  %s  (260M)\n' "$1" "$([[ "$3" == "-" ]] && echo '(null)' || echo "$3")" >> "${G}/${name}/labels"
        # The first one with a label gets it
        if [[ "$3" != "-" ]] && ! grep -q "gpt/$3 " "${LABELS}"; then echo "  gpt/$3  N/A  $1" >> "${LABELS}"; fi
        shift 3
    done
    printf '  41940992      2008  - free -  (1004K)\n' >> "${G}/${name}/types"
}
# _disk <name> [partitions as above]
_disk() {
    local name="$1"; shift
    mkdir -p "${D}/${name}"; echo "  diskid/DISK-S${name}  N/A  ${name}" >> "${LABELS}"
    if [[ $# -gt 0 ]]; then echo 0 > "${D}/${name}/data"; _table "${name}" GPT "$@"; fi
}
# The medium of FreeBSD 15.1 as it is: MBR, and in the second slice a table of its own
_medium() {
    _disk da0; _table da0 MBR da0s1 efi - da0s2 freebsd -; _table da0s2 BSD da0s2a freebsd-ufs -
    printf '%s\n' "  msdosfs/EFISYS  N/A  da0s1" "  ufs/FreeBSD_Install  N/A  da0s2a" >> "${LABELS}"
    echo /dev/ufs/FreeBSD_Install > "${ROOT_IS}"
}
# _zfs_label <partition> <pool> <vdev_children> <path>... — of its own top-level vdev
_zfs_label() {
    local file="${T}/zfs-on-$1" path; { printf "LABEL 0 \n    name: '%s'\n    hostname: ''\n    vdev_children: %s\n    vdev_tree:\n        type: 'x'\n" "$2" "$3"; shift 3; for path; do printf "            path: '%s'\n" "${path}"; done; echo "    labels = 0 1 2 3 "; } > "${file}"
}
_reset() { rm -f "${T}"/zfs-on-* "${T}"/fs-on-*; rm -rf "${D}" "${G}" "${CHECKPOINT_DIR}"; mkdir -p "${D}" "${G}"; echo nda0p4 > "${POOL_ON}"; echo "  gpt/  N/A  -" > "${LABELS}"; }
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
    bash "${T}/installer.sh" ${UNATTENDED:+--non-interactive} ${ERASE:+--erase "${ERASE}"} > "${T}/out" 2>&1 < /dev/null || true
    if grep -q '^ERASED' "${CALLS}"; then echo erased; else echo refused; fi
}
_says() { if grep -qE -- "$1" "${T}/out"; then echo yes; else echo no; fi; }
_changed() { grep -cE '^(gpart (destroy|create|add|modify)|zpool (export|labelclear|destroy)|geli (clear|detach)|bsdinstall|swapoff|umount)' "${CALLS}" || true; }

echo "=== (a) FreeBSD on another disk ==="
# The lines own_zfsboot goes by (tests/test_own_names.sh), or a zfsboot without them
export ZFSBOOT_PROG="${T}/zfsboot"
_zfsboot() { if [[ "$1" == known ]]; then printf '%s\n' '	"$align_small" efiboot$index efi 260M \' '	efibootpart="/dev/gpt/efiboot$index"' '	"$efibootpart" \' 	'f_dialog_title "$msg_zfs_configuration"' '	">>> $msg_install")' '		break # to success' '	zpool list -Ho name | while read z_name; do' '	geli status | tail -n +2 | while read g_name g_status; do'; else echo "# other"; fi > "${ZFSBOOT_PROG}"; }
_zfsboot known
_reset; _medium; _freebsd nda0; _disk nda1
assert_eq "next to it a new disk gets names of its own: goes on" "erased" "$(_install nda1)"
_zfsboot other
assert_eq "a zfsboot that is written in another way: refused" "refused" "$(ANSWER=YES _install nda1)"
assert_eq "…it names the other disk" "yes" "$(_says 'nda0')"
assert_eq "…and says that nothing was changed" "yes" "$(_says 'Nothing was changed')"
assert_eq "…which is true" "0" "$(_changed)"
assert_eq "…nobody is asked to type YES first" "0" "$(grep -c YES "${T}/asked" || true)"
assert_eq "…UFS does not need it" "erased" "$(_install nda1 'FS_PROFILE=ufs')"
_reset; _medium; _freebsd nda1; _disk nda0
assert_eq "the other way round: refused as well" "refused" "$(ANSWER=YES _install nda0)"
_reset; _medium; _disk nda0 nda0p1 efi efiboot0 nda0p2 linux-data -; _disk nda1
assert_eq "no FreeBSD, but a boot partition of that label" "refused" "$(ANSWER=YES _install nda1)"
_reset; _disk da0 da0p1 efi efiboot0 da0p2 freebsd-ufs rootfs; echo /dev/da0p2 > "${ROOT_IS}"; _disk nda1
assert_eq "the installer runs from an installed FreeBSD with that label" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk nda0 nda0p1 freebsd-ufs -; _disk nda1
assert_eq "a FreeBSD without that label: the unknown one may go by another" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk ada0; _table ada0 MBR ada0s1 ntfs - ada0s2 ebr -; _table ada0s2 EBR ada0s5 freebsd -; _disk nda1
assert_eq "…in an extended partition" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk ada0; _table ada0 BSD ada0a freebsd-ufs -; _disk nda1
assert_eq "…on a disk without MBR or GPT" "refused" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk nda1
assert_eq "the medium itself does not count" "erased" "$(ANSWER=YES _install nda1)"
_reset; _medium; _disk nda0; _table diskid/DISK-Snda0 GPT diskid/DISK-Snda0p1 efi efiboot0 diskid/DISK-Snda0p4 freebsd-zfs zfs0; _disk nda1
assert_eq "the table goes by the serial number of the disk" "refused" "$(ANSWER=YES _install nda1)"
assert_eq "…it names the disk all the same" "yes" "$(_says 'nda0.*efiboot0')"
_reset; _medium; _windows nda0; _disk nda1
assert_eq "Windows on the other disk: goes on" "erased" "$(ANSWER=YES _install nda1)"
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
assert_eq "…but --resume, which erases nothing, goes on with one that was saved" "fine" "$(_KEEP_DISK=1 _scheme manual)"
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
assert_eq "…it tells how to say yes beforehand" "yes" "$(_says '--erase nda0')"
assert_eq "…and does not advise to clear the disk by hand: an old GELI label would stay" "no" "$(_says 'gpart destroy')"
assert_eq "unattended with --erase nda0" "erased" "$(UNATTENDED=1 ERASE=nda0 _install nda0)"
assert_eq "…of another disk" "refused 0" "$(UNATTENDED=1 ERASE=nda1 _install nda0) $(_changed)"
assert_eq "going on after a run that stopped before the disk: asked as well" "refused" "$(ANSWER='' _install nda0 'checkpoint_set preflight')"
assert_eq "typed in the wizard a moment ago: not asked again" "erased 0" "$(ANSWER='' _install nda0 '_ERASE_CONFIRMED=nda0') $(grep -c YES "${T}/asked" || true)"
assert_eq "…for that disk only" "refused" "$(ANSWER='' _install nda0 '_ERASE_CONFIRMED=nda1')"
_ERASE_CONFIRMED=nda0; export _ERASE_CONFIRMED
assert_eq "…and not from the environment" "refused" "$(ANSWER='' _install nda0)"
unset _ERASE_CONFIRMED
_reset; _medium; _disk nda0
assert_eq "an empty disk: no question" "erased 0" "$(ANSWER='' _install nda0) $(grep -c YES "${T}/asked" || true)"
assert_eq "…unattended as well" "erased" "$(UNATTENDED=1 _install nda0)"
for _at in 0 20479 20480; do
    echo "${_at}" > "${D}/nda0/data"
    assert_eq "no partitions, but something in MiB ${_at} of 20480 and a half (LUKS, LVM; RAID, GELI)" "refused" "$(UNATTENDED=1 _install nda0)"
done
rm "${D}/nda0/data"; touch "${D}/nda0/unreadable"
assert_eq "a disk that cannot be read is not an empty one" "refused" "$(UNATTENDED=1 _install nda0)"

# "No" to going on means starting over. The marks are all there is of a base system that was
# never mounted, so they go only when the disk may be erased.
_reset; _medium; _windows nda0
MARKS='for cp in preflight bsdinstall; do checkpoint_set "${cp}"; done'
assert_eq "start over, but YES is not typed" "refused bsdinstall" "$(YESNO=1 ANSWER='' _install nda0 "${MARKS}") $(cd "${CHECKPOINT_DIR}" 2>/dev/null && ls -r | paste -sd' ' -)"
assert_eq "…and with YES: asked once" "erased 1" "$(YESNO=1 ANSWER=YES _install nda0 "${MARKS}") $(grep -c 'Type YES' "${T}/asked" || true)"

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
echo nda10p4 > "${POOL_ON}"
assert_eq "…nda10 is not nda1" "/dev/da0 /dev/nda0 /dev/nda1" "$(_list)"
echo /dev/nda0p3.eli > "${ROOT_IS}"
assert_eq "an encrypted partition" "/dev/da0 /dev/nda1 /dev/nda10" "$(_list)"
echo /dev/diskid/DISK-Snda1s2a > "${ROOT_IS}"
assert_eq "a slice by the serial number of its disk" "/dev/da0 /dev/nda0 /dev/nda10" "$(_list)"
echo /dev/nda1a > "${ROOT_IS}"
assert_eq "a disk without MBR or GPT" "/dev/da0 /dev/nda0 /dev/nda10" "$(_list)"
echo /dev/iso9660/15_1_RELEASE > "${ROOT_IS}"; _disk cd0; echo "  iso9660/15_1_RELEASE  N/A  cd0" >> "${LABELS}"
assert_eq "a CD: every disk is on the list" "/dev/da0 /dev/nda0 /dev/nda1 /dev/nda10" "$(_list)"
sed -i.old 's|RELEASE  N/A  cd0|RELEASE  N/A  da0|' "${LABELS}"
assert_eq "the image of a CD written to a stick: the stick is not" "/dev/nda0 /dev/nda1 /dev/nda10" "$(_list)"

echo "=== Too small for it ==="
_reset; _medium; _disk nda0
export SIZE=$(( 12000 * 1048576 ))
assert_eq "with a swap of 4096 MiB: known before it is erased" "refused 0" "$(_install nda0 'SWAP_TYPE=partition SWAP_SIZE_MIB=4096') $(_changed)"
assert_eq "…and said how much is missing" "yes" "$(_says '12000 MiB, and 12288 are needed')"
assert_eq "without a swap it fits" "erased" "$(_install nda0 'SWAP_TYPE=none SWAP_SIZE_MIB=4096')"
assert_eq "8 GiB are enough, as the first screen says" "erased" "$(SIZE=$(( 8192 * 1048576 )) _install nda0 'SWAP_TYPE=none')"
SWAP='TARGET_DISK=nda0; ZFS_VDEV_TYPE=stripe; dialog_radiolist() { echo partition; }; dialog_inputbox() { if [[ -e "${T}/again" ]]; then echo 2048; else touch "${T}/again"; echo 4096; fi; }'
rm -f "${T}/again"; : > "${T}/asked"
_SMALL_SWAP="${SWAP}"

echo "=== The wizard ==="
# _screen <function> <commands before> <commands after> — with everybody typing what ANSWER says
_screen() {
    # shellcheck disable=SC1090,SC2034
    ( export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data" COUNTDOWN_DEFAULT=0
      for _m in constants logging utils dialog config resume hardware bsdinstall; do source "${LIB_DIR}/${_m}.sh"; done
      for _m in disk_select filesystem_select swap_config summary progress; do source "${TUI_DIR}/${_m}.sh"; done
      validate_config() { :; }; sleep() { :; }; dialog_gauge() { cat > /dev/null; }; dialog_yesno() { return 0; }
      dialog_msgbox() { echo "$1|$2" >> "${T}/asked"; }; dialog_inputbox() { echo "${ANSWER:-}"; }
      dialog_menu() { echo "/dev/${CHOICE}"; }; AVAILABLE_DISKS=("${CHOICE}|1T|x|nvme")
      unset TARGET_DISK; eval "$2"; rc=0; "$1" 2>/dev/null || rc=$?; echo "${rc} $(eval "$3")" )
}
_reset; _medium; _freebsd nda0; _disk nda1; : > "${T}/asked"
assert_eq "the medium is refused where it is chosen" "1 " "$(CHOICE=da0 ANSWER=ERASE _screen screen_disk_select : 'echo "${TARGET_DISK:-}"')"
assert_eq "…with the reason in a window" "yes" "$(grep -q 'da0.*runs from' "${T}/asked" && echo yes || echo no)"
# The file system is chosen after the disk
assert_eq "an unknown zfsboot: the disk is taken, UFS may be next" "0 nda1" "$(CHOICE=nda1 ANSWER=ERASE _screen screen_disk_select : 'echo "${TARGET_DISK:-}"')"
FS='TARGET_DISK=nda1; dialog_radiolist() { if [[ -e "${T}/again" ]]; then echo ufs; else touch "${T}/again"; echo zfs; fi; }'
assert_eq "…ZFS is refused where it is chosen, and the question comes again" "0 ufs" "$(rm -f "${T}/again"; CHOICE=nda1 _screen screen_filesystem_select "${FS}" 'echo "${FS_PROFILE:-}"')"
assert_eq "…with the reason in a window" "yes" "$(grep -q 'nda0.*efiboot0.*Choose UFS' "${T}/asked" && echo yes || echo no)"
_reset; _medium; _disk nda0; rm -f "${T}/again"; : > "${T}/asked"
assert_eq "a preset with a large swap: the disk is taken, the swap comes later" "0 nda0" "$(CHOICE=nda0 _screen screen_disk_select 'SWAP_TYPE=partition SWAP_SIZE_MIB=4096' 'echo "${TARGET_DISK:-}"')"
assert_eq "…there it is too large, and is asked for again" "0 2048" "$(CHOICE=nda0 _screen screen_swap_config "${_SMALL_SWAP}" 'echo "${SWAP_SIZE_MIB:-}"')"
assert_eq "…and said why" "yes" "$(grep -q '12000 MiB, and 12288' "${T}/asked" && echo yes || echo no)"
unset SIZE
_reset; _medium; _windows nda0; _disk nda1
assert_eq "next to Windows it is taken" "0 nda1" "$(CHOICE=nda1 ANSWER=ERASE _screen screen_disk_select : 'echo "${TARGET_DISK:-}"')"
_reset; _medium; _freebsd nda0; _disk nda1
assert_eq "a dry run says so and goes on: it erases nothing" "0 nda1" "$(rm -f "${T}/again"; CHOICE=nda1 _screen screen_filesystem_select "${FS}; DRY_RUN=1" 'echo "${TARGET_DISK:-}"')"
_reset; _medium; _windows nda1
assert_eq "YES in the summary counts for the disk shown there" "0 nda1" "$(CHOICE=nda1 ANSWER=YES _screen screen_summary 'TARGET_DISK=nda1' 'echo "${_ERASE_CONFIRMED}"')"
assert_eq "…the window before it says which disk that is" "yes" "$(grep -q 'S-nda1.*nda1p3  ms-basic-data' "${T}/asked" && echo yes || echo no)"
assert_eq "…anything else does not" "1 " "$(CHOICE=nda1 ANSWER=yes _screen screen_summary 'TARGET_DISK=nda1' 'echo "${_ERASE_CONFIRMED}"')"

echo "=== What is on it ==="
# _shown <disk> — the window before ERASE is typed
_shown() { : > "${T}/asked"; CHOICE="$1" ANSWER="${ANSWER-ERASE}" _screen screen_disk_select "${2:-:}; detect_installed_oses" 'echo "${TARGET_DISK:-}"'; }
_has() { grep -qE "$1" "${T}/asked" && echo yes || echo no; }
_reset; _medium; _windows nda0; _disk nda1
assert_eq "an empty disk next to Windows: no word ERASE" "0 nda1 no" "$(ANSWER='' _shown nda1) $(_has ERASE)"
assert_eq "the disk of Windows: ERASE, and what is on it" "0 nda0 yes yes" "$(_shown nda0) $(_has ERASE) $(_has 'S-nda0.*nda0p3  ms-basic-data')"
assert_eq "…without that word it is not taken" "1 " "$(ANSWER=yes _shown nda0)"
_reset; _medium; _windows nda0; _disk nda1 nda1p1 linux-data -
assert_eq "another disk with a system is named as one that stays" "0 nda1 yes" "$(_shown nda1 'AVAILABLE_DISKS+=("nda0|1T|x|nvme"); WINDOWS_DETECTED=1') $(_has 'not touched.*nda0p3: Windows')"
_reset; _medium; mkdir -p "${D}/nda0"; echo 0 > "${D}/nda0/data"; _table nda0 MBR nda0s1 ntfs - nda0s2 linux-lvm - nda0s3 '!39' -
assert_eq "Windows with an MBR, and LVM" "0 nda0 yes" "$(_shown nda0) $(_has 'nda0s1  ntfs.*nda0s2  linux-lvm.*nda0s3  !39')"
_oses() { _screen detect_installed_oses "AVAILABLE_DISKS=('nda0|1T|x|nvme')" 'for p in "${!DETECTED_OSES[@]}"; do echo "${p#/dev/nda0}=${DETECTED_OSES[$p]}"; done | sort | paste -sd"," -'; }
assert_eq "…the systems they are" "0 s1=Windows (NTFS),s2=Linux (LVM)" "$(CHOICE=nda0 _oses)"
_reset; _medium; _disk nda0 nda0p1 apple-apfs - nda0p2 linux-raid - nda0p3 '!ca7d7ccb-63ed-4c53-861c-1742536059cc' - nda0p4 '!4f68bce3-e8cd-4db1-96e7-fbcaf984b709' - nda0p5 ms-reserved -
assert_eq "macOS, RAID, LUKS, and a root as systemd names it" "0 p1=macOS,p2=Linux (RAID),p3=Linux (encrypted),p4=Linux" "$(CHOICE=nda0 _oses)"
_reset; _medium; _disk nda0; echo 0 > "${D}/nda0/data"; echo ufs > "${T}/fs-on-nda0"
assert_eq "no partitions, and still not empty: says so, and what it is" "0 nda0 yes" "$(_shown nda0) $(_has 'no partitions, but it is not empty [(]ufs[)]')"
rm "${T}/fs-on-nda0"
assert_eq "…or that nobody knows" "yes" "$(_shown nda0 >/dev/null; _has 'no partitions, but it is not empty.n')"
_reset; _medium; _freebsd nda0; _disk nda1; echo none > "${POOL_ON}"; _zfs_label nda0p4 tank 1 /dev/nda0p4 /dev/nda1p4
assert_eq "half of a mirror" "yes" "$(_shown nda0 >/dev/null; _has 'ZFS pool tank is on more disks than this one.*/dev/nda1p4')"
_zfs_label nda0p4 tank 2 /dev/nda0p4
assert_eq "one of two disks of a stripe" "yes" "$(_shown nda0 >/dev/null; _has 'ZFS pool tank is on more disks than this one')"
_zfs_label nda0p4 tank 1 /dev/nda0p4
assert_eq "the whole of a pool: nothing more to say" "no" "$(_shown nda0 >/dev/null; _has 'pool tank')"
echo nda0p4 > "${POOL_ON}"
assert_eq "in use right now" "yes" "$(_shown nda0 >/dev/null; _has 'In use right now: the ZFS pool zroot')"
_zfs_label nda0p4 'ta\nnk\033[2J' 2 '/dev/x\nSerial number: S-other' $'/dev/y\e[1A'
assert_eq "a disk cannot write into the window about it" "0 0 1" "$(_shown nda0 >/dev/null; grep -cE '[\]033|[\]nSerial number: S-other|[\]nnk' "${T}/asked") $(LC_ALL=C grep -c $'\e' "${T}/asked") $(grep -c 'ZFS pool tannk0332J is on more disks' "${T}/asked")"
# As zdb prints a name with line feeds in it. "part" is a variable of the function that reads it
printf "LABEL 0 \n    name: 'x\n    vdev_children: part[\$(touch\${IFS}${T}/pwned)]\n'\n    vdev_children: 2\n        path: '/dev/nda0p4'\n" > "${T}/zfs-on-nda0p4"
assert_eq "…nor run anything: what should be a number is one, or nothing" "0 nda0 no" "$(_shown nda0) $([[ -e "${T}/pwned" ]] && echo yes || echo no)"
assert_eq "…and it cannot hide that the pool has more disks" "yes" "$(_has 'ZFS pool x is on more disks')"
printf "LABEL 0 \n    name: 'y\n    vdev_children: 1\n'\n    vdev_children: 2\n        path: '/dev/nda0p4'\n" > "${T}/zfs-on-nda0p4"
assert_eq "…not with a number either" "yes" "$(_shown nda0 >/dev/null; _has 'ZFS pool y is on more disks')"
_zfs_label nda0p4 'tank backup' 1 /dev/nda0p4; _zfs_label nda0p3 tank 2 /dev/nda0p3
assert_eq "…nor the one of another pool, with a name that has the other in it" "yes" "$(_zfs_label nda0p1 'my tank backup' 1 /dev/nda0p1; _shown nda0 >/dev/null; _has 'ZFS pool tank is on more disks')"
rm "${T}"/zfs-on-*
echo '  gpt/odd  N/A  nda0p1\n\033[2J' >> "${LABELS}"
assert_eq "what is no name of a device is none" "nda0p1|" "$(CHOICE=nda0 _screen _real_part 'set -- gpt/fine; echo "  gpt/fine  N/A  nda0p1" >> "${LABELS}"' : >/dev/null; for _l in gpt/fine gpt/odd; do ( export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib"; for _m in constants logging utils resume; do source "${LIB_DIR}/${_m}.sh"; done; _real_part "${_l}" ); [[ "${_l}" == gpt/odd ]] || echo '|'; done | paste -sd'\0' -)"
_mounted() { _shown nda0 "mount() { printf '%s\t%s\tufs\trw\t0 0\n' '$1' '$2'; }; _tables_on() { :; }" >/dev/null; }
assert_eq "mounted from a slice of an MBR disk" "yes" "$(_mounted /dev/nda0s2a /media; _has 'In use right now: /dev/nda0s2a is mounted at /media')"
echo '  msdosfs/A\nB  N/A  nda0s1' >> "${LABELS}"
assert_eq "…by a label with something in it that a window acts on" "1 0" "$(_mounted '/dev/msdosfs/A\nB' /media; echo "$(grep -c 'msdosfs/AnB is mounted' "${T}/asked") $(grep -c 'A[\]nB' "${T}/asked")")"
assert_eq "the list of the hardware is clean as well" "nda0|20G|Evil0332JnDISK|nvme" "$(CHOICE=nda0 _screen detect_disks "sysctl() { echo nda0; }; _boot_disks() { :; }; geom() { printf '   Mediasize: 21474836480 (20G)\n   descr: Evil\\\\033[2J\\\\nDISK\n'; }" 'printf "%s" "${AVAILABLE_DISKS[0]}"' | sed 's/^[01] //')"
assert_eq "two of the same model: the list has their serial numbers" "1T x (nvme)  S-nda0" "$(CHOICE=nda0 _screen get_disk_list_for_dialog : : | sed -n 2p)"

echo "=== Not the name of a whole disk ==="
_reset; _medium; _windows nda0
for _n in nda0p3 /dev/nda0 nvd0 gpt/efiboot0 ""; do
    assert_eq "'${_n}': refused" "refused 0" "$(ANSWER=YES _install "${_n}") $(_changed)"
done

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
