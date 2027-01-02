#!/usr/bin/env bash
# tests/test_pool_name.sh — Next to another FreeBSD: its pool is called zroot as well
#
# bsdinstall stops at a question when the name is taken, also unattended, and taking the
# disk used to export whatever pool had that name, by force.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp"; export TMPDIR="${T}/tmp"

export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
export INSTALLER_PID_FILE="${T}/installer.pid"
unset ZFS_POOL_NAME
for _m in constants logging utils dialog config resume hardware bsdinstall chroot; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

# --- Disks --------------------------------------------------------------------
# ${T}/pools: "<number> <name> <partition> <imported or ->", one line for every device
gpart() {
    if [[ "$1" == show ]]; then awk -v d="$3" 'index($3, d "p") == 1 { print "40 100 " $3 " freebsd-zfs (13G)" }' "${T}/pools"; else echo "gpart $*" >> "${T}/calls"; fi
    if [[ "$1" == destroy ]]; then sed -i.bak -E "/ ${*: -1}p[0-9]+ /d" "${T}/pools"; fi
}
zdb() { awk -v p="${2#/dev/}" -v q="'" '$3 == p { print "    name: " q $2 q; print "    pool_guid: " $1 }' "${T}/pools"; }
zpool() {
    case "$*" in
        import) awk '$4 == "-" { if (!seen[$1]++) { print "   pool: " $2; print "     id: " $1; print " config:\n\n\t" $2 "  ONLINE\n\t  mirror-0  ONLINE" } print "\t    " $3 "  ONLINE" }' "${T}/pools" ;;
        "list -H -o name") awk '$4 != "-" && !seen[$1]++ { print $2 }' "${T}/pools" ;;
        "list -v -H -P "*) awk -v n="${*: -1}" '$4 != "-" && $2 == n { print "\t/dev/" $3 "\t12G" }' "${T}/pools" ;;
        "export -f "*) echo "zpool $*" >> "${T}/calls"; awk -v n="${*: -1}" '$2 == n { $4 = "-" } { print }' "${T}/pools" > "${T}/pools.new"; mv "${T}/pools.new" "${T}/pools" ;;
        "labelclear -f "*) sed -i.bak "/ ${*: -1:1} /d; s|/dev/||" "${T}/pools"; sed -i.bak "/ $(basename "${*: -1}") /d" "${T}/pools" ;;
        *) echo "zpool $*" >> "${T}/calls" ;;
    esac
}
swapoff() { echo "swapoff $*" >> "${T}/calls"; }; umount() { echo "umount $*" >> "${T}/calls"; }
mount() { if [[ "$*" == -p ]]; then echo "${MOUNTED:-}"; fi; }
swapinfo() { printf 'Device 1K-blocks Used Avail Capacity\n%s\n' "${SWAPS:-}"; }
bsdinstall() { grep -o 'ZFSBOOT_POOL_NAME="[^"]*"' "$2" | cut -d'"' -f2 >> "${T}/created"; }
# _install <pools> [name in the settings] — the name bsdinstall is told, and what was exported
_install() {
    ( echo "$1" | grep . > "${T}/pools" || true; : > "${T}/calls"; : > "${T}/created"; rm -rf "${CHECKPOINT_DIR}"
      FS_PROFILE=zfs TARGET_DISK=da0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b' ZFS_POOL_NAME="${2:-zroot}"
      set -Eeuo pipefail; shopt -s inherit_errexit; bsdinstall_run > "${T}/out" 2>&1 )
    if [[ $? -ne 0 ]]; then echo -n "stops "; fi      # not "||": errexit would be off inside
    echo "$(cat "${T}/created")$(grep export "${T}/calls" | sed 's/^zpool/;/' | paste -sd' ' -)"
}

echo "=== The name of the pool ==="
assert_eq "no other pool: as always" "zroot" "$(_install '')"
assert_eq "another FreeBSD on another disk: the next free one" "zroot2" "$(_install '1 zroot ada1p3 -')"
assert_eq "…and said so" "1" "$(grep -c 'zroot is taken.*zroot2' "${T}/out")"
assert_eq "two of them" "zroot3" "$(_install $'1 zroot ada1p3 -\n2 zroot2 ada2p3 -')"
assert_eq "one that is imported counts as well" "zroot2" "$(_install '1 zroot ada1p3 imported')"
assert_eq "a name from the settings, in the same way" "tank2" "$(_install '1 tank ada1p3 -' tank)"
assert_eq "the pool on the disk that is erased does not count" "zroot" "$(_install '1 zroot da0p3 -')"

echo "=== Whose pool is let go before the disk is erased ==="
assert_eq "the one on this disk, whatever it is called" "zroot; export -f old" "$(_install '7 old da0p3 imported')"
assert_eq "not one on another disk with the name of ours" "zroot2" "$(_install '7 zroot ada1p3 imported')"

assert_eq "a mirror with one half on this disk: let go, and the other half keeps the name" "zroot2; export -f zroot" "$(_install $'7 zroot da0p3 imported\n7 zroot ada1p3 imported')"
assert_eq "…the same when it is not imported" "zroot2" "$(_install $'7 zroot da0p3 -\n7 zroot ada1p3 -')"
assert_eq "a copy of another disk, same number: that other one is left alone" "zroot2" "$(_install $'7 zroot ada1p3 imported\n7 zroot da0p3 -')"
assert_eq "on the whole disk, without partitions" "zroot; export -f zroot" "$(_install '7 zroot da0 imported')"
assert_eq "…and nobody has imported it" "zroot" "$(_install '7 zroot da0 -')"
assert_eq "imported under another name to look at it" "zroot; export -f look_12" "$(_install '7 look_12 da0p3 imported')"

echo "=== Nothing of another disk is taken away ==="
assert_eq "a system on another disk is mounted at the mount point: stops, the disk is left as it is" "stops  0" "$(MOUNTED="/dev/ada1p3 ${MOUNTPOINT} ufs rw 1 1" _install '') $(grep -c 'gpart destroy\|umount' "${T}/calls")"
assert_eq "…ours from before: unmounted" "zroot yes" "$(MOUNTED="/dev/da0p3 ${MOUNTPOINT} ufs rw 1 1" _install '') $(grep -q "umount -f ${MOUNTPOINT}\$" "${T}/calls" && echo yes)"
assert_eq "swap: only on this disk" "swapoff /dev/da0p2 swapoff /dev/da0p4.eli" "$(SWAPS=$'/dev/ada1p2 1 0 1 0%\n/dev/da0p2 1 0 1 0%\n/dev/da0p4.eli 1 0 1 0%' _install '' >/dev/null; grep swapoff "${T}/calls" | sort -u | paste -sd' ' -)"
assert_eq "the script cannot be written: known before the disk is erased" "stops  0" "$(BSDINSTALL_SCRIPT="${T}/no/such/dir/x" _install '') $(grep -c 'gpart destroy' "${T}/calls")"

# bsdinstall that fails leaves the new system mounted, and its next try found the disk busy:
# measured, 308 times in a row
_again() {
    ( printf '' > "${T}/pools"; : > "${T}/calls"; rm -rf "${CHECKPOINT_DIR}"; FS_PROFILE=ufs TARGET_DISK=da0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b'; echo 0 > "${T}/n"
      bsdinstall() { local n; n=$(( $(cat "${T}/n") + 1 )); echo "${n}" > "${T}/n"; echo "bsdinstall ${n}" >> "${T}/calls"; [[ ${n} -ge 3 ]]; }
      try() { shift; until "$@"; do :; done; }; bsdinstall_run >/dev/null 2>&1 )
    grep -E "gpart destroy|bsdinstall|umount -f ${MOUNTPOINT}\$" "${T}/calls" | sed "s|umount.*|umount|; s|gpart.*|wipe|" | paste -sd' ' -
}
assert_eq "every try starts with a free disk" "umount wipe umount wipe bsdinstall 1 umount wipe bsdinstall 2 umount wipe bsdinstall 3" "$(_again)"

echo "=== What the summary says before anything is erased ==="
_said() { ( echo "$1" | grep . > "${T}/pools" || true; TARGET_DISK=da0 DRY_RUN="${2:-0}"; pool_name_expected zroot ); }
assert_eq "taken by another disk; ours, about to go; a mirror; a dry run looks at nothing" "zroot2 zroot zroot2 zroot" \
    "$(_said '1 zroot ada1p3 -') $(_said '1 zroot da0p3 -') $(_said $'1 zroot da0p3 -\n1 zroot ada1p3 -') $(_said '1 zroot ada1p3 -' 1)"

assert_eq "the same for pools that are imported" "zroot2 zroot zroot2" "$(_said '1 zroot ada1p3 imported') $(_said '1 zroot da0p3 imported') $(_said $'1 zroot da0p3 imported\n1 zroot ada1p3 imported')"

echo "=== Going on in the same session ==="
# _go_on <disk chosen now> — the settings of this session still say zroot
_go_on() {
    ( set -Eeuo pipefail; shopt -s inherit_errexit; FS_PROFILE=zfs TARGET_DISK="$1" ZFS_POOL_NAME=zroot RESUME_POOL_ID="" _KEEP_DISK=0; printf '1 zroot ada1p3 -\n%s zroot2 da0p3 -\n' "${OTHER:-2}" > "${T}/pools"; : > "${T}/calls"; mount() { :; }; zfs() { :; }
      zpool() { case "$1" in list) return 1 ;; import) echo "imports ${*: -1}" >> "${T}/calls" ;; get) echo "-" ;; esac; }
      bsdinstall_mount_target > "${T}/out" 2>&1; echo "${ZFS_POOL_NAME}" >> "${T}/calls" ) || grep -o 'was installed on da0' "${T}/out"
    paste -sd' ' "${T}/calls"
}
_install '1 zroot ada1p3 -' >/dev/null
assert_eq "the pool that was made, under its name" "imports 2 zroot2" "$(_go_on da0)"
# The number is noted, too: the name of a disk can belong to another one after a cable was moved
assert_eq "another disk under the same name, with a pool of that name: not that one" "imports 2 zroot2" "$(_install '1 zroot ada1p3 -' >/dev/null; sed -i.bak 's/ [0-9-]*$/ 2/' "${CHECKPOINT_DIR}/base-system"; OTHER=9 _go_on da0)"
assert_eq "another disk was chosen since: not into the system on that one" "was installed on da0 " "$(_go_on ada1 | paste -sd' ' -)"

# The first mount is behind it, and then an error: what is let go on the way out?
source "${TUI_DIR}/progress.sh"
assert_eq "the name is known although that phase is skipped" "zroot2" "$( ( _install '1 zroot ada1p3 -' >/dev/null; FS_PROFILE=zfs TARGET_DISK=da0 ZFS_POOL_NAME=zroot _KEEP_DISK=0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b'; touch "${CHECKPOINT_DIR}/bsdinstall" "${CHECKPOINT_DIR}/mount_target"; chmod 700 "${CHECKPOINT_DIR}"
    validate_config() { :; }; dialog_yesno() { return 0; }; _run_phase() { :; }; screen_progress >/dev/null 2>&1; echo "${ZFS_POOL_NAME}" ) )"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
