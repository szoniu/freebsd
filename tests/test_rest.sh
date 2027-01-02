#!/usr/bin/env bash
# tests/test_rest.sh — The rest of the list of freebsd#32: the network, a dry run, who says
# which phases are done, hooks, and what ends up in the new system
# shellcheck disable=SC2034,SC2317  # variables and functions that the code under test uses
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp" "${T}/bin"; export TMPDIR="${T}/tmp"
export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 DRY_RUN=0 SCRIPT_DIR GUM_BACKEND=0
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" INSTALLER_PID_FILE="${T}/installer.pid" CALLS="${T}/calls"
unset ZFS_POOL_NAME HOSTNAME USERNAME
# shellcheck disable=SC1090
for _m in constants logging utils dialog config resume hardware bsdinstall chroot gpu desktop umpc system hooks; do source "${LIB_DIR}/${_m}.sh"; done
# shellcheck disable=SC1090
for _m in filesystem_select progress; do source "${TUI_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

echo "=== The network ==="
# _net <ping> <fetch> — 0 or 1, what each of them ends with
_net() { ( ping() { return "${1}"; }; eval "ping() { return $1; }; fetch() { echo \"\$*\" > '${T}/fetched'; return $2; }"; has_network && echo yes || echo no ); }
assert_eq "ping is blocked, downloads work" "yes" "$(_net 1 0)"
assert_eq "…it does not wait for long" "1" "$(grep -c -- '-T 5' "${T}/fetched")"
assert_eq "ping works; neither does" "yes no" "$(_net 0 1) $(_net 1 1)"
assert_eq "downloads work: resolv.conf is left alone" "0" "$( ( ping() { [[ "$*" == *1.1.1.1* ]]; }; fetch() { return 0; }; grep() { echo looked; }; ensure_dns 2>/dev/null ) | wc -l | tr -d ' ')"

echo "=== Who says which phases are done ==="
_own() { ( rm -rf "${CHECKPOINT_DIR}"; eval "$1"; own_checkpoint_dir 2>/dev/null; echo "$(command ls -ld "${CHECKPOINT_DIR}" | cut -c1-10)" ) || echo stops; }
assert_eq "made by us: nobody else may write there" "drwx------" "$(umask 000; _own :)"
assert_eq "one of ours is taken; one that others can write to, or a link, is not" "drwxr-xr-x stops stops" "$(_own 'mkdir -m 755 "${CHECKPOINT_DIR}"') $(_own 'mkdir -m 777 "${CHECKPOINT_DIR}"') $(_own 'mkdir -p "${T}/else"; ln -s "${T}/else" "${CHECKPOINT_DIR}"')"
_umask() { ( umask 002; rm -rf "${CHECKPOINT_DIR}" "${MOUNTPOINT}"; make_it_last() { :; }; save_state() { :; }; checkpoint_set bsdinstall; if [[ -n "${1:-}" ]]; then mkdir -p "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"; fi; checkpoint_migrate_to_target; checkpoint_set mount_target; command ls "${CHECKPOINT_DIR}" | paste -sd' ' - ) 2>/dev/null || echo stops; }
assert_eq "started with umask 002: the marks on the new system are ours all the same" "bsdinstall mount_target" "$(_umask)"
assert_eq "…and where an earlier run has left the directory like that" "bsdinstall mount_target" "$(_umask there)"
rm -rf "${CHECKPOINT_DIR}" "${MOUNTPOINT}"
# _progress <commands> — screen_progress with every phase a word
_progress() {
    ( rm -rf "${CHECKPOINT_DIR}"; FS_PROFILE=zfs TARGET_DISK=da0; validate_config() { :; }; may_be_erased() { :; }; _other_installer() { :; }; dialog_yesno() { return "${YES:-0}"; }; _base_system_fits() { return 0; }; _use_base_system() { :; }; _use_base_settings() { :; }; save_progress_on_target() { :; }
      maybe_exec() { echo "hook:$1"; }; _run_phase() { echo "$1"; }; eval "$1"; screen_progress 2>/dev/null ) | paste -sd' ' -
}
assert_eq "the directory is there before the first phase, not after it" "drwx------" "$(_progress '_run_phase() { if [[ "$1" == preflight ]]; then command ls -ld "${CHECKPOINT_DIR}" | cut -c1-10; fi; }; maybe_exec() { :; }')"
assert_eq "…and again when it starts over" "drwx------" "$(NON_INTERACTIVE=0 YES=1 _progress 'mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; _run_phase() { if [[ "$1" == preflight ]]; then command ls -ld "${CHECKPOINT_DIR}" | cut -c1-10; fi; }; maybe_exec() { :; }')"

echo "=== Hooks ==="
assert_eq "the two there are examples of: before the first phase, after the last" "hook:before_install preflight finalize hook:after_install" "$(_progress : | tr ' ' '\n' | grep -E 'hook|preflight|finalize' | paste -sd' ' -)"

assert_eq "…not before again when --resume goes on" "hook:after_install" "$(_progress '_KEEP_DISK=1' | tr ' ' '\n' | grep hook | paste -sd' ' -)"
mkdir "${T}/hooks"; printf '#!/bin/sh\necho ran >> "%s/ran"\n' "${T}" > "${T}/hooks/before_install.sh"; chmod +x "${T}/hooks/before_install.sh"; mkdir "${T}/hooks/after_install"; cp "${T}/hooks/before_install.sh" "${T}/hooks/after_install/1.sh"
_hook() { ( HOOKS_DIR="${T}/hooks"; rm -f "${T}/ran"; DRY_RUN="$1"; maybe_exec before_install; maybe_exec after_install ) >/dev/null 2>&1; wc -l 2>/dev/null < "${T}/ran" | tr -d ' ' || true; }
assert_eq "they run; in a dry run they do not" "2 " "$(_hook 0) $(_hook 1 2>/dev/null)"

assert_eq "…nor when it goes on in the same session" "hook:after_install" "$(NON_INTERACTIVE=0 YES=0 _progress 'mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"' | tr ' ' '\n' | grep hook | paste -sd' ' -)"

echo "=== A dry run ==="
# _dry <MODE> <CONFIG_GIVEN> — where the settings go
_dry() { ( MODE="$1" CONFIG_GIVEN="$2" DRY_RUN=1 _DRY_RUN_DIR=""; eval "$(sed -n '/^own_dry_run_dir()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; own_dry_run_dir; basename "${CONFIG_FILE}" ); }
assert_eq "its settings are not those the next --install takes" "config-dry-run.conf config-dry-run.conf" "$(_dry full 0) $(_dry configure 0)"
assert_eq "…a file that was named is that file; --install reads the one that is there" "config.conf config.conf" "$(_dry configure 1) $(_dry install 0)"
assert_eq "not a dry run" "config.conf" "$( ( DRY_RUN=0 MODE=full CONFIG_GIVEN=0; eval "$(sed -n '/^own_dry_run_dir()/,/^}/p' "${SCRIPT_DIR}/install.sh")"; own_dry_run_dir; basename "${CONFIG_FILE}" ))"

echo "=== Encryption: Esc is no answer ==="
_geli() { ( dialog_radiolist() { echo ufs; }; eval "dialog_yesno() { return $1; }"; rc=0; GELI_ROOT=""; screen_filesystem_select 2>/dev/null || rc=$?; echo "${rc}:${GELI_ROOT}" ); }
assert_eq "yes; no; Esc of gum; Esc of dialog and whiptail" "0:1 0:0 1: 1:" "$(_geli 0) $(_geli 1) $(_geli 128) $(_geli 255)"

echo "=== What the new system gets ==="
_gpu() { ( GPU_VENDOR="$1" DRM_PKG=drm-kmod; chroot_pkg() { echo "pkg $*"; }; chroot_sh() { :; }; chroot_exec() { :; }; try() { shift; "$@"; }; gpu_install 2>/dev/null ) | paste -sd' ' -; }
assert_eq "no graphics wanted: no driver; not recognised: the packages at least" "|pkg drm-kmod" "$(_gpu none)|$(_gpu unknown)"
assert_eq "…and the summary says the same" "- - none" "$( ( _gpu_driver_for none ''; echo "${GPU_KMOD:--} ${DRM_PKG:--} ${GPU_DRIVER}" ))"
_env() { ( export PKG_DBDIR=/medium PKG_CACHEDIR=/medium TMPDIR=/medium; chroot() { shift; "$@"; }; eval "$1" ); }
assert_eq "the variables of the medium stay on the medium" "--- ---" "$(_env "chroot_sh 'echo \${PKG_DBDIR:--}\${PKG_CACHEDIR:--}\${TMPDIR:--}'") $(_env "chroot_exec sh -c 'echo \${PKG_DBDIR:--}\${PKG_CACHEDIR:--}\${TMPDIR:--}'")"
# _in <directory> <function> — what it gives to chroot_sh, run with that directory as /
printf '#!/bin/sh\nif [ "$1 $2" = "-i " ]; then shift 2; exec /usr/bin/env -u PATH /bin/sed -i "$@"; fi\nexec /bin/sed "$@"\n' > "${T}/bin/sed"; printf '#!/bin/sh\n' > "${T}/bin/pkg"; chmod +x "${T}/bin/"*
_in() { ( R="$1"; try() { shift; "$@"; }; chroot_sh() { /bin/sed "s|/usr/libexec/getty|@GETTY@|g; s|/usr/local/bin|@BIN@|g; s|/usr/|${R}/usr/|g; s|\([ =\"]\)/etc/|\1${R}/etc/|g; s|@GETTY@|/usr/libexec/getty|g; s|@BIN@|/usr/local/bin|g" <<< "$1" > "${T}/script"; PATH="${T}/bin:${PATH}" sh "${T}/script"; }; "$2" ) 2>&1; }
mkdir -p "${T}/r/etc" "${T}/r/usr/freebsd-dist" "${T}/r/usr/local/etc"; touch "${T}/r/usr/freebsd-dist/base.txz"
printf 'ttyv0\t"/usr/libexec/getty Pc"\t\txterm\tonifexists secure\nttyv1\t"/usr/libexec/getty Pc"\t\txterm\tonifexists secure\n' > "${T}/r/etc/ttys"; printf 'default:\\\n\t:cb=^H:\n' > "${T}/r/etc/gettytab"
_said=$(_in "${T}/r" _setup_ly)
assert_eq "ly without the script of its package: it is on ttyv1, and only there" "1 ttyv1	\"/usr/libexec/getty Ly\"		xterm	onifexists secure" "$(grep -c 'getty Ly' "${T}/r/etc/ttys") $(grep '^ttyv1' "${T}/r/etc/ttys")"
assert_eq "…with an entry getty can read" "Ly|Ly Display Manager:\\ 	:lo=/usr/local/bin/ly_wrapper:al=root:" "$(grep -A1 '^Ly|' "${T}/r/etc/gettytab" | paste -sd' ' -)"
assert_eq "…and it says that" "1" "$(grep -c 'wired on ttyv1 (fallback' <<< "${_said}")"
_in "${T}/r" _system_pkg_clean >/dev/null
assert_eq "what was downloaded to install the system does not stay in it" "gone" "$([[ -e "${T}/r/usr/freebsd-dist" ]] && echo there || echo gone)"
# _gpd <rotation> — what is in the home directories of the next users after it
_gpd() { ( USERNAME="" PANEL_ROTATION="$1" R="${T}/g"; rm -rf "${R}"; mkdir -p "${R}/etc" "${R}/usr/local/etc"; try() { shift; "$@"; }; _quirk_note_append() { cat > "${R}/note"; }; chroot_sh() { sh -c "$(/bin/sed "s|/etc/skel|${R}/etc/skel|g; s|/usr/local/etc/X11|${R}/usr/local/etc/X11|g" <<< "$1")"; }; _quirk_gpd_rotation; _quirk_gpd_rotation ) >/dev/null 2>&1; }
_gpd 270; _skel="${T}/g/etc/skel/.config"
assert_eq "sway on a turned screen has its key bindings, and after a second time as well" "include /usr/local/etc/sway/config output eDP-1 transform 270" "$(paste -sd' ' "${_skel}/sway/config")"
assert_eq "niri writes its own settings when there are none: ours are in a file next to them" "no 1" "$([[ -e "${_skel}/niri/config.kdl" ]] && echo yes || echo no) $(grep -c 'transform "270"' "${_skel}/niri/gpd-rotation.kdl")"
assert_eq "…and the note says which line to add" "1" "$(grep -c 'include "gpd-rotation.kdl"' "${T}/g/note")"
# _notes — device_quirks, then finalize, twice as after --resume
_notes() { ( R="${T}/n"; mkdir -p "${R}/root"; DEVICE_PROFILE=gpd_pocket4 FS_PROFILE=zfs DESKTOP_TYPE=niri; try() { shift; "$@"; }; chroot() { shift; if [[ "$1" == /bin/sh ]]; then sh -c "$(/bin/sed "s|/root/POST|${R}/root/POST|g" <<< "$3")"; fi; }
    echo "line for the GPD" | _quirk_note_append; _system_write_postinstall_notes; _system_write_postinstall_notes; cat "${R}/root/POST-INSTALL-NOTES.txt" ) 2>/dev/null; }
assert_eq "the notes about this machine are still there at the end, behind the general part, once each" "1 1 yes" "$(_notes > "${T}/notes"; echo "$(grep -c 'line for the GPD' "${T}/notes") $(grep -c 'POST-INSTALL NOTES' "${T}/notes") $([[ "$(tail -1 "${T}/notes")" == "line for the GPD" ]] && echo yes)")"
_full() { ( trap '' XFSZ; ulimit -f 1; _notes ) > "${T}/notes" 2>/dev/null; }
rm -rf "${T}/n"; assert_eq "no room for them: those from before are not lost" "1" "$(_full; grep -c 'line for the GPD' "${T}/n/root/POST-INSTALL-NOTES.txt")"
_close() { ( ELI_DIR="${T}/eli"; mkdir -p "${ELI_DIR}"; touch "${ELI_DIR}/da0p3.eli" "${ELI_DIR}/da1p3.eli"; sysctl() { echo da0 da1; }; TARGET_DISK=da0 _TARGET_MOUNTED="$1"; : > "${CALLS}"; gpart() { if [[ "$*" == "show -p da0" && -n "${BY_SERIAL:-}" ]]; then return 1; fi; printf '=> 40 99 da0 GPT\n 40 9 da0p1 efi\n 50 9 da0p3 freebsd-ufs\n'; }; geli() { echo "$*" >> "${CALLS}"; }; close_encrypted 2>/dev/null ); paste -sd' ' "${CALLS}"; }
assert_eq "the encrypted disk is closed at the end, no other one; still mounted: not" "detach /dev/da0p3.eli|" "$(_close 0)|$(_close 1)"
assert_eq "…also when its table goes by the serial number" "detach /dev/da0p3.eli" "$(eval "$(declare -f _close | /bin/sed "s/gpart () *$/&/; s/da0p1 efi/diskid\/DISK-S1p1 efi/; s/da0p3 freebsd-ufs/diskid\/DISK-S1p3 freebsd-ufs/; s/40 99 da0 GPT/40 99 diskid\/DISK-S1 GPT/")"; glabel() { echo ' diskid/DISK-S1  N/A  da0'; }; BY_SERIAL=1 _close 0)"
assert_eq "…only when all is done: --resume needs it open" "1 0" "$(sed -n '/^run_post_install()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c close_encrypted) $(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c close_encrypted)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
