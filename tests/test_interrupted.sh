#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables that the functions under test read
# tests/test_interrupted.sh — A step fails, or the installer is started again (freebsd#32)
#
# "Continue" after a bsdinstall that had failed ended with "Installation complete" on a disk
# without a loader. "Log" and "shell" ran it again at once, and that erases the disk. A second
# --install erased the disk under the first one. Without a terminal the menu asked for ever.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp"; export TMPDIR="${T}/tmp"
export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=0 DRY_RUN=0 SCRIPT_DIR GUM_BACKEND=0
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" INSTALLER_PID_FILE="${T}/installer.pid"
unset ZFS_POOL_NAME HOSTNAME
# shellcheck disable=SC1090
for _m in constants logging utils dialog config resume hardware bsdinstall chroot; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

echo "=== The menu after a failure ==="
# _menu <try|must> <times it fails> <answers>... — what is run and asked, in that order
_menu() {
    ( set -Eeuo pipefail; shopt -s inherit_errexit; local how="$1" fails="$2"; shift 2; answers=("$@"); echo 0 > "${T}/n"; echo 0 > "${T}/runs"; : > "${T}/did"
      _has_terminal() { [[ -z "${NO_TTY:-}" ]]; }; DIALOG_CMD=true
      dialog_menu() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; shift; echo "asks($(for (( i = 1; i <= $#; i += 2 )); do echo -n "${!i:0:1}"; done))" >> "${T}/did"; [[ ${n} -lt ${#answers[@]} ]] && echo "${answers[n]}"; }
      dialog_textbox() { echo "log" >> "${T}/did"; }; bash() { echo "shell" >> "${T}/did"; }
      step() { local n; n=$(cat "${T}/runs"); echo $(( n + 1 )) > "${T}/runs"; echo run >> "${T}/did"; [[ ${n} -ge ${fails} ]]; }
      "${how}" "a step" step; echo "goes on, skipped ${#_SKIPPED_STEPS[@]}" >> "${T}/did" ) >/dev/null 2>&1 || echo stops >> "${T}/did"
    paste -sd' ' "${T}/did"
}
assert_eq "retry" "run asks(rscla) run goes on, skipped 0" "$(_menu try 1 retry)"
assert_eq "the log is shown, and then the question again: nothing is run for that" "run asks(rscla) log asks(rscla) stops" "$(_menu try 9 log abort)"
assert_eq "the shell as well" "run asks(rscla) shell asks(rscla) run goes on, skipped 0" "$(_menu try 1 shell retry)"
assert_eq "continue is remembered" "run asks(rscla) goes on, skipped 1" "$(_menu try 9 continue)"
assert_eq "Esc stops" "run asks(rscla) stops" "$(_menu try 9)"
assert_eq "a step nothing can do without: no continue" "run asks(rsla) stops" "$(_menu must 9 abort)"
assert_eq "…that is not left on for the next one" "run asks(rsla) run goes on, skipped 0 / run asks(rscla) stops" "$(_menu must 1 retry) / $(_menu try 9 abort)"
assert_eq "…nor for one inside of it" "asks(rscla)" "$( ( _has_terminal() { :; }; DIALOG_CMD=true; dialog_menu() { shift; echo "asks($(for (( i = 1; i <= $#; i += 2 )); do echo -n "${!i:0:1}"; done))" >> "${T}/did"; echo abort; }; : > "${T}/did"; inner() { try "inner" false; }; must "outer" inner ) >/dev/null 2>&1; head -1 "${T}/did")"
assert_eq "nobody at the terminal: stops, and does not ask" "run stops" "$(NO_TTY=1 _menu try 9)"
# _letters <1: without continue> <typed>... — the menu without a program for windows
_letters() { ( needed="$1"; shift; typed=("$@"); echo 0 > "${T}/n"; DIALOG_CMD=/no/such/program
    read() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; [[ ${n} -lt ${#typed[@]} ]] || return 1; reply="${typed[n]}"; }
    eval "$(declare -f _ask_after_failure | sed 's|< /dev/tty||')"; _ask_after_failure x "${needed}" 2>/dev/null || echo none ); }
assert_eq "no window can be shown: by letter, a capital one as well" "retry shell log" "$(_letters 1 r) $(_letters 1 S) $(_letters 1 l)"
assert_eq "…Enter alone or a slip: asked again" "abort 3" "$(_letters 1 '' x a) $(cat "${T}/n")"
assert_eq "…continue only where it is offered" "continue none" "$(_letters 0 c) $(_letters 1 c)"
for _s in '"Running bsdinstall' '"Importing ZFS pool' '"Mounting boot environment' '"Mounting UFS root' '"Going back to the state'; do
    assert_eq "without continue: ${_s#\"}" "0" "$(cat "${LIB_DIR}/"*.sh | grep -cE "(^|[^a-z])try ${_s}" || true)"
done
_numbers() { ( DIALOG_CMD=gum; gum() { return 1; }; _gum_backtitle() { :; }; _gum_drain_tty() { :; }; _gum_time_ms() { echo 0; }; stty() { :; }
    eval "$(declare -f "$1" | sed "s|<[ ]*/dev/tty|</dev/null|g; s|>[ ]*/dev/tty|>/dev/null|g")"; shift; "$@" 2>/dev/null; echo "ends $?" ); }
# shellcheck disable=SC2033  # bash gets the definitions
assert_eq "the plain list of a window ends without a terminal, too" "ends 1 ends 1" "$(timeout 20 bash -c "$(declare -f _numbers dialog_menu dialog_radiolist); $(declare -p _GUM_PHANTOM_ESC_MS DIALOG_LIST_HEIGHT | sed 's/-r/--/; s/-ar/-a/'); echo \$(_numbers dialog_menu dialog_menu T a b) \$(_numbers dialog_radiolist dialog_radiolist T a b on)")"

echo "=== A phase with a step that was skipped ==="
_phase() { ( rm -rf "${CHECKPOINT_DIR}"; maybe_exec() { :; }; work() { if [[ -n "${1:-}" ]]; then _SKIPPED_STEPS+=("$1"); fi; }; _run_phase gpu "Graphics" work "$@" >/dev/null 2>&1; checkpoint_reached gpu && echo "done" || echo again ); }
assert_eq "is not done; one without is" "again done" "$(_phase drm-kmod) $(_phase)"
# run_post_install as it is, up to the last window
_end() {
    ( eval "$(sed -n '/^run_post_install()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; mkdir -p "${MOUNTPOINT}/root"; rm -f "${MOUNTPOINT:?}/root/"*; _SKIPPED_STEPS=("$@")
      forget_progress_on_target() { :; }; create_baseline_be() { :; }; chroot_teardown() { :; }; dialog_yesno() { echo "asks: $2"; return 1; }; run_post_install 2>/dev/null; cat "${MOUNTPOINT}/root/POST-INSTALL-NOTES.txt" 2>/dev/null )
}
assert_eq "the last window names it, and the notes of the new system" "2" "$(_end "Install NVIDIA driver" | grep -c 'Install NVIDIA driver')"
assert_eq "nothing skipped: nothing said" "asks: Installation complete.\n\nReboot now?" "$(_end)"
assert_eq "nobody there: not asked" "" "$(NON_INTERACTIVE=1 _end)"

echo "=== The new system has to be mounted ==="
_mounted() { ( rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}"; _source_of() { echo "$1" > /dev/null; echo "${ON:-}"; }; bsdinstall_mount_target() { :; }; restore_state() { :; }; save_progress_on_target() { echo writes; }
    if [[ -n "${SH:-}" ]]; then mkdir "${MOUNTPOINT}/bin"; : > "${MOUNTPOINT}/bin/sh"; chmod +x "${MOUNTPOINT}/bin/sh"; fi; _phase_mount_target 2>/dev/null ) || echo stops; }
assert_eq "it is" "writes" "$(ON=/dev/da0p3 SH=1 _mounted)"
assert_eq "nothing is mounted: the hashes do not go to the medium" "stops" "$(SH=1 _mounted)"
assert_eq "something is, and it is no FreeBSD" "stops" "$(ON=/dev/da0p3 _mounted)"

# In the shell of the menu somebody has done it by hand: "retry" has to be content with that
_by_hand() { ( zpool() { case "$*" in *guid*) echo "${GUID:-}" ;; *altroot*) echo "${ALT:-}" ;; *) echo "zpool $1" ;; esac; }; _import_pool zroot 77 | paste -sd' ' - ); }
assert_eq "the pool: not there; there; there, but over the running system; another one" "zpool import||zpool export zpool import|zpool import" "$(_by_hand)|$(GUID=77 ALT="${MOUNTPOINT}" _by_hand)|$(GUID=77 ALT=- _by_hand)|$(GUID=5 _by_hand)"
_root_there() { ( _source_of() { echo "${ON:-}"; }; _mount_unless_there /dev/da0p3 echo mounts ); }
assert_eq "the root: not there; there; by its label; something else" "mounts|||mounts" "$(_root_there)|$(ON=/dev/da0p3 _root_there)|$(glabel() { echo "ufs/rootX N/A da0p3"; }; ON=/dev/ufs/rootX _root_there)|$(ON=/dev/da5s1 _root_there)"

echo "=== Another installer ==="
# _start <mode> — screen_progress next to a process that is an installer
printf '#!/bin/sh\nexec sleep 30\n' > "${T}/install.sh"
_next_to() {
    ( rm -rf "${CHECKPOINT_DIR}"; validate_config() { :; }; _run_phase() { echo "runs $1"; }; ps() { echo "${PS:-bash ./install.sh --install}"; }; sleep 30 & pid=$!; echo "${pid}" > "${INSTALLER_PID_FILE}"
      ( screen_progress 2>/dev/null | head -1 ) || true; echo "$(cat "${INSTALLER_PID_FILE}")" | sed "s/^${pid}\$/still the first/; s/^[0-9]*\$/ours/"; kill "${pid}" )
}
assert_eq "is running: this one stops, and leaves its mark alone" "still the first" "$(_next_to | paste -sd' ' -)"
assert_eq "the number belongs to something else by now: goes on" "runs preflight ours" "$(PS='sshd: jan' _next_to | paste -sd' ' -)"
assert_eq "…or to somebody who reads the script" "runs preflight ours" "$(PS='vim /tmp/installer/install.sh' _next_to | paste -sd' ' -)"
assert_eq "started with the whole path" "still the first" "$(PS='/usr/local/bin/bash /tmp/installer/install.sh' _next_to | paste -sd' ' -)"
_other() { ( _other_installer() { echo "install.sh (4711) "; }; find_interrupted() { echo looks; }; resume_interrupted 2>&1 ) | grep -o 'still running: install.sh (4711)\|looks'; }
assert_eq "--resume says so before it looks at the disks: until the first mount nothing there tells" "still running: install.sh (4711)" "$(_other)"

echo "=== The log ==="
_log_of() { ( _other_installer() { echo "${OTHER:-}"; }; LOG_FILE="${T}/l/log"; init_logging >/dev/null 2>&1; echo "${LOG_FILE##*/}" | sed "s/[0-9][0-9]*$/N/"; cat "${T}/l/log.old" 2>/dev/null | tail -1 ); }
mkdir "${T}/l"; echo "why it stopped" > "${T}/l/log"
assert_eq "the one of the run before is kept" "log why it stopped" "$(_log_of | paste -sd' ' -)"
assert_eq "for root only" "-rw-------" "$(command ls -l "${T}/l/log" | cut -c1-10)"
echo "the first one writes here" > "${T}/l/log"
assert_eq "next to one that is running: a log of its own" "log.N the first one writes here" "$(OTHER='install.sh (1)' _log_of | head -1) $(cat "${T}/l/log")"
echo "important" > "${T}/victim"; rm -f "${T}/l/"*; ln -s "${T}/victim" "${T}/l/log"
_log_of >/dev/null
assert_eq "a link that somebody has put there: the file behind it is as it was" "important" "$(cat "${T}/victim")"
# _touched <LOG_FILE> — what is deleted or renamed for it
_touched() { ( LOG_FILE="$1"; _other_installer() { :; }; rm() { echo "rm ${*: -1}"; command rm "$@"; }; mv() { echo "mv ${*: -2:1}"; command mv "$@"; }; init_logging 2>/dev/null ) | sort -u | paste -sd' ' -; }
assert_eq "a device is written to, and not deleted" "" "$(_touched /dev/null)"
rm -f "${T}/l/"*; ln -s /dev/null "${T}/l/log"
assert_eq "a link to one is not a device: root would write to the disk behind it" "-rw-------" "$(_touched "${T}/l/log" >/dev/null; command ls -l "${T}/l/log" | cut -c1-10)"
_full() { ( ulimit -f 0; trap '' XFSZ; CONFIG_FILE="${T}/l/conf"; HOSTNAME=box; config_save "${T}/l/conf" ) >/dev/null 2>&1 && echo saved || echo "not saved"; }
echo "old ones" > "${T}/l/conf"
assert_eq "no room for the settings: the old ones stay, half of the new ones and the hashes in them do not" "not saved old ones 1" "$(_full) $(cat "${T}/l/conf") $(find "${T}/l" -name 'conf*' | wc -l | tr -d ' ')"
assert_eq "a full disk does not end the installer" "goes on" "$( ( set -Eeuo pipefail; LOG_FILE=/dev/full; einfo x; echo "goes on" ) 2>/dev/null)"

echo "=== The settings of the base system that is there ==="
# _again <settings typed now> — what counts after "go on", and what is said
_again() {
    ( rm -rf "${CHECKPOINT_DIR}"; mkdir -m 700 "${CHECKPOINT_DIR}"; _KEEP_DISK=0; TARGET_DISK=da0 FS_PROFILE=zfs HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$first' USER_PASSWORD_HASH='$6$a$u' DESKTOP_TYPE=none; unset GELI_ROOT
      _id_of_pool_on() { echo 7; }; _note_base_system 2>/dev/null; touch "${CHECKPOINT_DIR}/bsdinstall"
      eval "$1"; validate_config() { :; }; _run_phase() { :; }; dialog_yesno() { echo "asks: $1"; if [[ "$1" == The* ]]; then echo -e "$2" > "${T}/said"; return "${YES:-0}"; fi; }; : > "${T}/said"
      screen_progress 2>/dev/null; echo "${FS_PROFILE} ${HOSTNAME} ${USERNAME} ${ROOT_PASSWORD_HASH} ${DESKTOP_TYPE}"; if [[ -n "${ALSO:-}" ]]; then echo "${!ALSO:-not set}"; fi ) || echo stops
}
assert_eq "the same: only one question" "asks: Resume installation|zfs box jan \$6\$a\$first none" "$(_again : | paste -sd'|' -)"
assert_eq "others: the first ones count, and it says so" "asks: Resume installation|asks: The First Settings Count|zfs box jan \$6\$a\$first none" "$(_again 'FS_PROFILE=ufs HOSTNAME=new USERNAME=ewa ROOT_PASSWORD_HASH=\$6\$a\$second' | paste -sd'|' -)"
assert_eq "…every one of them, but no hash" "4 0" "$(grep -cE 'FS_PROFILE: zfs|HOSTNAME: box|USERNAME: jan|password of root' "${T}/said") $(grep -c '\$6\$' "${T}/said")"
assert_eq "one that was not set then: encryption asked for now is not taken for done" "not set 1" "$(_again 'GELI_ROOT=1; ALSO=GELI_ROOT' | tail -1 | grep -o 'not set') $(grep -c 'GELI_ROOT: not set' "${T}/said")"
assert_eq "…not wanted: stops" "stops" "$(YES=1 _again 'USERNAME=ewa' | tail -1)"
assert_eq "what comes after the base system can still be changed" "zfs box jan \$6\$a\$first kde" "$(_again 'DESKTOP_TYPE=kde' | tail -1)"
assert_eq "unattended, the same: goes on without a question" "zfs box jan \$6\$a\$first none" "$(NON_INTERACTIVE=1 _again :)"
assert_eq "unattended, others: nobody has read it, stops" "stops" "$(NON_INTERACTIVE=1 _again 'USERNAME=ewa')"
assert_eq "…encryption that is not there, above all" "stops" "$(NON_INTERACTIVE=1 _again 'GELI_ROOT=1')"
assert_eq "…and --erase says that the disk may go: starts over, with those of now" "zfs box ewa \$6\$a\$first none gone" "$(NON_INTERACTIVE=1 _again 'USERNAME=ewa; may_be_erased() { :; }; _ERASE_CONFIRMED=da0') $([[ -e "${CHECKPOINT_DIR}/bsdinstall" ]] && echo there || echo gone)"
assert_eq "…the same settings with --erase: what is done is done" "zfs box jan \$6\$a\$first none there" "$(NON_INTERACTIVE=1 _again '_ERASE_CONFIRMED=da0') $([[ -e "${CHECKPOINT_DIR}/bsdinstall" ]] && echo there || echo gone)"
_lost='rm "${CHECKPOINT_DIR}/base-settings"'
assert_eq "nothing says what they were: asked; unattended it stops; --erase starts over" "asks: The First Settings Are Not Known|stops|gone" \
    "$(_again "${_lost}" | grep 'First')|$(NON_INTERACTIVE=1 _again "${_lost}" | tail -1)|$(NON_INTERACTIVE=1 _again "${_lost}; may_be_erased() { :; }; _ERASE_CONFIRMED=da0" >/dev/null; [[ -e "${CHECKPOINT_DIR}/bsdinstall" ]] && echo there || echo gone)"
_clear() { ( set -Eeuo pipefail; FS_PROFILE=zfs TARGET_DISK=da0 GELI_ROOT=1 ZFS_POOL_NAME=zroot RESUME_POOL_ID=7 _KEEP_DISK=1; mount() { :; }; zfs() { :; }; gpart() { :; }
    zpool() { case "$*" in "list -v"*) printf 'zroot\t12G\n\t/dev/da0p4%s\t12G\n' "$1" | sed "s/list/${ELI:-}/" ;; "list "*) return 1 ;; "get "*) echo - ;; esac; }
    dialog_yesno() { echo "asks: $1"; return 1; }; bsdinstall_mount_target 2>/dev/null; echo mounted ) || echo stops; }
assert_eq "ZFS in the clear, and encryption is wanted: asked, as with UFS" "asks: The Disk Is NOT Encrypted stops / stops / mounted" "$(_clear | paste -sd' ' -) / $(NON_INTERACTIVE=1 _clear) / $(ELI=.eli _clear)"
assert_eq "another disk was chosen since: stops" "stops" "$(_again 'TARGET_DISK=da1' | tail -1)"
assert_eq "what was not set stays like that" "unset" "$(_again 'unset ARC_MAX_BYTES; HOSTNAME=new; ALSO=ARC_MAX_BYTES' | tail -1 | sed 's/^not set$/unset/')"
assert_eq "for root only, there are hashes in it" "-rw-------" "$(_again : >/dev/null; command ls -l "${CHECKPOINT_DIR}/base-settings" | cut -c1-10)"

echo "=== Settings that cannot work are known before the disk is erased ==="
_vdev() { ( DRY_RUN=1 FS_PROFILE="${FS:-zfs}" _KEEP_DISK="${KEEP:-0}" ZFS_VDEV_TYPE="$1"; validate_config 2>/dev/null | grep -c ZFS_VDEV_TYPE ); }
assert_eq "one disk is a stripe; mirror; raidz1" "0 0 1 1" "$(_vdev '') $(_vdev stripe) $(_vdev mirror) $(_vdev raidz1)"
assert_eq "UFS does not read it, --resume makes no pool" "0 0" "$(FS=ufs _vdev mirror) $(KEEP=1 _vdev mirror)"

echo "=== On the way out ==="
_twice() { ( FS_PROFILE=ufs _TARGET_MOUNTED=1; echo "/dev/da0p3" > "${T}/at"; _source_of() { if [[ "$1" == "${MOUNTPOINT}" ]]; then cat "${T}/at"; fi; }; umount() { if [[ "$2" == "${MOUNTPOINT}" ]]; then echo "umount $(cat "${T}/at")"; : > "${T}/at"; fi; }
    chroot_teardown; echo /dev/da5s1 > "${T}/at"; if [[ "${_TARGET_MOUNTED}" == 1 ]]; then chroot_teardown; fi ); }
assert_eq "UFS: unmounted once, a stick somebody mounts there later is left alone" "umount /dev/da0p3" "$(_twice | paste -sd'|' -)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
