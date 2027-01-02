#!/usr/bin/env bash
# tests/test_teardown.sh — Whose pool is exported at the end, and the script for bsdinstall
# (freebsd#31)
#
# Every way out of the installer, --help included, used to run "zpool export zroot": next
# to an installation in progress it took its pool away.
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

# The commands that change disks only write down that they were called. Without them a
# test on a real FreeBSD would export the pool it runs from.
mkdir -p "${T}/bin" "${T}/tmp"
export CALLS="${T}/calls" SEEN="${T}/seen"
for _cmd in zpool zfs umount mount gpart swapoff; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $*" >> "${CALLS}"\n' "${_cmd}" > "${T}/bin/${_cmd}"
done
# bsdinstall: a copy of the script it was given, and the name and rights of the file
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "bsdinstall" >> "${CALLS}"\ncp "$2" "${SEEN}"\nls -l "$2" | cut -c1-10 > "${SEEN}.mode"\necho "$2" > "${SEEN}.name"\nexit "${BSDINSTALL_RC:-0}"\n' > "${T}/bin/bsdinstall"
chmod +x "${T}/bin/"*
export PATH="${T}/bin:${PATH}" TMPDIR="${T}/tmp"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
export GUM_BACKEND=0
export INSTALLER_PID_FILE="${T}/installer.pid"
unset ZFS_POOL_NAME BSDINSTALL_SCRIPT

# _run <install.sh arguments> — the installer as it is; prints what it did to the disks
_run() { : > "${CALLS}"; bash "${SCRIPT_DIR}/install.sh" "$@" > "${T}/out" 2>&1 < /dev/null || true; cat "${CALLS}"; }
# _with <commands> — the same with the call of main replaced
_with() {
    : > "${CALLS}"; rm -f "${SEEN}"*
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"; echo "$1"; } > "${T}/installer.sh"
    NON_INTERACTIVE=1 bash "${T}/installer.sh" --non-interactive > "${T}/out" 2>&1 < /dev/null || true
}
_exported() { grep -cx 'zpool export zroot' "${CALLS}" || true; }

echo "=== An installer that has mounted nothing touches no pool ==="
assert_eq "--help" "" "$(_run --help)"
assert_eq "an unknown option" "" "$(_run --no-such-option)"
assert_eq "--install without a config" "" "$(_run --install)"
echo "HOSTNAME=\$(false)" > "${CONFIG_FILE}"
assert_eq "--install with a config that is refused" "" "$(_run --install)"
_TARGET_MOUNTED=1 _run --help > "${T}/env"
assert_eq "a variable left in the environment does not change that" "" "$(cat "${T}/env")"

echo "=== What it has mounted it takes down ==="
SETTINGS="FS_PROFILE=zfs TARGET_DISK=nda0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='\$6\$a\$b'"
# bsdinstall has left the pool on the disk it was given
ON_DISK='zpool() { if [[ "$1" == list ]]; then return 1; fi; command zpool "$@"; }; gpart() { echo "40 100 nda0p3 freebsd-zfs (13G)"; }
zdb() { printf "    name: %bzroot%b\n    pool_guid: 1\n" "\x27" "\x27"; }'
_with "${SETTINGS}; ${ON_DISK}; bsdinstall_mount_target; exit 1"
assert_eq "the target is mounted, then an error" "1" "$(_exported)"
BSDINSTALL_RC=1 _with "${SETTINGS}; bsdinstall_run"
assert_eq "bsdinstall fails half way: its pool too" "1" "$(_exported)"
_with "${SETTINGS}
preflight_checks() { :; }; _use_base_settings() { :; }; gpu_install() { exit 1; }; validate_config() { :; }; dialog_yesno() { return 0; }
for cp in preflight bsdinstall mount_target; do checkpoint_set \"\${cp}\"; done
screen_progress"
assert_eq "going on in a target mounted by a run that died" "1" "$(_exported)"
rm -rf "${CHECKPOINT_DIR}"

echo "=== The script for bsdinstall ==="
_script_name() { cat "${SEEN}.name" 2>/dev/null || echo none; }
_with "${SETTINGS}; bsdinstall_run"; first="$(_script_name)"
assert_eq "bsdinstall gets the generated script" "1" "$(grep -c '^export ZFSBOOT_DISKS="nda0"$' "${SEEN}" || true)"
assert_eq "…readable for root only" "-rw-------" "$(cat "${SEEN}.mode")"
assert_eq "…and deleted at the end, with the hashes in it" "gone" "$([[ -e "${first}" ]] && echo "still there" || echo gone)"
_with "${SETTINGS}; bsdinstall_run; [[ -z \"\$(find '${T}/tmp' -name '*install*')\" ]] && echo gone > '${T}/after'"
assert_eq "…at once, not at the exit: a lost connection can kill the installer before that" "gone" "$(cat "${T}/after" 2>/dev/null)"
_with "${SETTINGS}; bsdinstall_run"
assert_eq "the next run uses another name" "yes" "$([[ "${first}" != none && "$(_script_name)" != "${first}" ]] && echo yes || echo no)"
_with "${SETTINGS}; bsdinstall_run; bsdinstall_run"
assert_eq "tried again in one run: nothing is left" "0" "$(find "${T}/tmp" -name '*install*' | wc -l | tr -d ' ')"
# A path given by hand: somebody may have the old file open, or it may be a link
echo old > "${T}/mine.cfg"; exec 3< "${T}/mine.cfg"
BSDINSTALL_SCRIPT="${T}/mine.cfg" _with "${SETTINGS}; bsdinstall_run"
assert_eq "a path given by hand is used and kept" "${T}/mine.cfg 1" "$(_script_name) $(grep -c ZFSBOOT_DISKS "${T}/mine.cfg" || true)"
assert_eq "…as a new file, the hashes do not get into the old one" "old" "$(cat <&3)"
exec 3<&-

echo ""
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
