#!/usr/bin/env bash
# install.sh — Main entry point for the FreeBSD TUI Installer
#
# Usage:
#   ./install.sh              — Full install (TUI wizard + install)
#   ./install.sh --configure  — Run only the TUI wizard (generate config)
#   ./install.sh --install    — Run only the install (using existing config)
#   ./install.sh --resume     — Resume an interrupted install (checkpoints)
#   ./install.sh --dry-run    — Wizard + simulate install (no destructive ops)
#
# Single-process model: bsdinstall(8) does the destructive base install; our
# post-install phases run in THIS process and shell into the target via chroot_*.
set -Eeuo pipefail
shopt -s inherit_errexit

_err_handler() {
    local rc=$1 line=$2 src=$3 func=$4
    if { true >&4; } 2>/dev/null; then exec 2>&4; fi
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >&2
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >> "${LOG_FILE:-/tmp/freebsd-installer.log}"
}
trap '_err_handler $? ${LINENO} "${BASH_SOURCE[0]:-?}" "${FUNCNAME[0]:-main}"' ERR

export _FREEBSD_INSTALLER=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"

# --- Library modules ---
source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/bsdinstall.sh"
source "${LIB_DIR}/chroot.sh"
source "${LIB_DIR}/gpu.sh"
source "${LIB_DIR}/desktop.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/umpc.sh"
source "${LIB_DIR}/laptop.sh"
source "${LIB_DIR}/hooks.sh"
source "${LIB_DIR}/preset.sh"

# --- TUI screens ---
source "${TUI_DIR}/welcome.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/filesystem_select.sh"
source "${TUI_DIR}/swap_config.sh"
source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/locale_config.sh"
source "${TUI_DIR}/gpu_config.sh"
source "${TUI_DIR}/desktop_select.sh"
source "${TUI_DIR}/pkg_branch_config.sh"
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/extra_packages.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"
source "${TUI_DIR}/progress.sh"

# --- Cleanup trap ---
# A dry run marks its phases as well. In /tmp the next run took them for its own progress
# and skipped everything.
_DRY_RUN_DIR=""
own_dry_run_dir() {
    if [[ "${DRY_RUN}" != "1" ]]; then return 0; fi
    _DRY_RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/freebsd-installer-dry-run.XXXXXX")
    CHECKPOINT_DIR="${_DRY_RUN_DIR}/checkpoints"
    export CHECKPOINT_DIR
    # The next --install reads a fixed name, and a rehearsal is not what it should install
    if [[ ${CONFIG_GIVEN} -eq 0 && "${MODE}" != "install" ]]; then CONFIG_FILE="${CONFIG_FILE%.conf}-dry-run.conf"; fi
}
remove_dry_run_dir() { if [[ -n "${_DRY_RUN_DIR}" ]]; then rm -rf "${_DRY_RUN_DIR}"; _DRY_RUN_DIR=""; fi; }

cleanup() {
    local rc=$?
    { stty echo </dev/tty; } 2>/dev/null || true
    remove_bundled_gum || true
    if { true >&4; } 2>/dev/null; then exec 2>&4; exec 4>&-; fi
    remove_bsdinstall_script || true
    remove_geli_passfile || true
    give_keymap_back || true
    remove_bsdinstall_tmp || true
    release_probe || true
    remove_resume_copy || true
    remove_dry_run_dir || true
    if [[ "$(cat "${INSTALLER_PID_FILE}" 2>/dev/null)" == "$$" ]]; then rm -f "${INSTALLER_PID_FILE}"; fi
    # Only what this process has mounted: a second ./install.sh, even --help, would
    # otherwise take the pool away from an installation that is still running.
    if [[ "${_TARGET_MOUNTED:-0}" == "1" ]]; then
        # No menu on the way out, whatever goes wrong
        ( NON_INTERACTIVE=1; note_clean_stop ) 2>/dev/null || true
        chroot_teardown 2>/dev/null || true
    fi
    if [[ ${rc} -ne 0 ]]; then
        eerror "Installer exited with code ${rc}"
        eerror "Log file: ${LOG_FILE}"
    fi
    return ${rc}
}
trap cleanup EXIT
trap 'trap - EXIT; cleanup; exit 130' INT
trap 'trap - EXIT; cleanup; exit 143' TERM
# Of its own: while it waits for an answer and the terminal goes away, bash does not get to
# the one for EXIT, and the passphrase of the disk stayed in /tmp. With nohup it goes on.
trap 'trap - EXIT; cleanup; exit 129' HUP

# --- Arguments ---
MODE="full"
DRY_RUN=0
FORCE=0
NON_INTERACTIVE=0
export DRY_RUN FORCE NON_INTERACTIVE

usage() {
    cat <<'EOF'
FreeBSD TUI Installer

Usage:
  install.sh [OPTIONS] [COMMAND]

Commands:
  (default)       Full install (wizard + install)
  --configure     Run only the TUI configuration wizard
  --install       Run only the install phase (requires config)
  --resume        Resume an interrupted install (scan for checkpoints)

Options:
  --config FILE   Use the specified config file
  --dry-run       Simulate install without destructive operations
  --force         Continue past failed prerequisite checks
  --non-interactive  Abort on any error (no recovery menu)
  --erase DISK    With --install: everything on this disk may go (asked for otherwise)
  --help          Show this help
EOF
}

CONFIG_GIVEN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --configure) MODE="configure"; shift ;;
        --install)   MODE="install"; shift ;;
        --resume)    MODE="resume"; shift ;;
        --config)
            [[ $# -lt 2 ]] && die "--config requires a file argument"
            CONFIG_FILE="$2"; CONFIG_GIVEN=1; shift 2 ;;
        --dry-run)   DRY_RUN=1; shift ;;
        --force)     FORCE=1; shift ;;
        --erase)
            [[ $# -lt 2 ]] && die "--erase requires the name of a disk"
            _ERASE_CONFIRMED="$2"; shift 2 ;;
        --non-interactive) NON_INTERACTIVE=1; shift ;;
        --help|-h)   usage; exit 0 ;;
        *) eerror "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

# finalize_config — fill derived defaults before save/install.
finalize_config() {
    : "${FS_PROFILE:=zfs}"
    : "${ZFS_POOL_NAME:=${ZFS_POOL_NAME_DEFAULT}}"
    : "${ZFS_VDEV_TYPE:=${ZFS_VDEV_TYPE_DEFAULT}}"
    : "${ZFS_POOL_OPTS:=${ZFS_POOL_OPTS_DEFAULT}}"
    : "${PRIV_TOOL:=doas}"
    : "${TIMEZONE:=UTC}"
    : "${LOCALE:=en_US.UTF-8}"
    : "${LOCALE_CLASS:=english}"
    : "${SWAP_TYPE:=partition}"
    : "${SWAP_SIZE_MIB:=${SWAP_DEFAULT_SIZE_MIB}}"
    : "${BOOT_TYPE:=auto}"
    : "${DRM_PKG:=${DRM_KMOD_PKG}}"
    # Cap the ZFS ARC on low-RAM boxes (<=16 GiB): physmem/3 in BYTES.
    if [[ -z "${ARC_MAX_BYTES:-}" && "${RAM_MIB:-0}" -gt 0 && "${RAM_MIB}" -le 16384 && "${FS_PROFILE}" == "zfs" ]]; then
        ARC_MAX_BYTES=$(( ${RAM_BYTES:-0} / 3 ))
    fi
    export FS_PROFILE ZFS_POOL_NAME ZFS_VDEV_TYPE ZFS_POOL_OPTS PRIV_TOOL TIMEZONE LOCALE \
           LOCALE_CLASS SWAP_TYPE SWAP_SIZE_MIB BOOT_TYPE DRM_PKG ARC_MAX_BYTES
}

# run_configuration_wizard — launch all TUI screens.
run_configuration_wizard() {
    init_dialog
    register_wizard_screens \
        screen_welcome \
        screen_preset_load \
        screen_hw_detect \
        screen_disk_select \
        screen_filesystem_select \
        screen_swap_config \
        screen_network_config \
        screen_locale_config \
        screen_gpu_config \
        screen_desktop_select \
        screen_pkg_branch_config \
        screen_user_config \
        screen_extra_packages \
        screen_preset_save \
        screen_summary
    run_wizard
    finalize_config
    config_save "${CONFIG_FILE}"
    einfo "Configuration complete. Saved to ${CONFIG_FILE}"
}

# preflight_checks — verify readiness.
preflight_checks() {
    einfo "Running preflight checks..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        is_root || die "Must run as root"
        is_supported_arch || die "Unsupported architecture ($(uname -m)). This installer is amd64-only (ARM64 Surface is out of scope)."
        ensure_dns
        if ! has_network; then
            if [[ "${FORCE}" == "1" ]]; then ewarn "No network (forced)"
            else die "Network connectivity required — bootstrap via wired/USB-Ethernet on devices without a working WiFi driver"; fi
        fi
        # The memsticks up to 14.x ship base.txz/kernel.txz in ${DIST_DIR}; those of 15.1 and 15.2,
        # the full ones as well, have only MANIFEST there. When base.txz is absent, bsdinstall must FETCH the dist set over the network (the generated
        # preamble pins BSDINSTALL_DISTSITE so this stays non-interactive). Warn up
        # front rather than failing late at distextract ("Failed to open kernel.txz").
        if [[ ! -s "${DIST_DIR}/base.txz" ]]; then
            ewarn "No base.txz in ${DIST_DIR} (the media since 15.1 have none) — base.txz and kernel.txz will be fetched from download.freebsd.org. Ensure wired connectivity."
        fi
        if ! check_dependencies; then
            if [[ "${FORCE}" == "1" ]]; then ewarn "Missing deps (forced)"
            else die "Missing dependencies"; fi
        fi
        # With a base system there already, the phase asks (_offer_other_branch)
        if [[ "${_KEEP_DISK:-0}" != "1" ]] && ! checkpoint_reached "bsdinstall"; then desktop_has_to_be_there; fi
    fi
    einfo "Preflight checks passed"
}

# run_post_install — clear the progress kept on the target, unmount, offer reboot.
run_post_install() {
    einfo "=== Post-installation ==="
    forget_progress_on_target
    local step without=""
    for step in "${_SKIPPED_STEPS[@]}"; do without+="  ${step}\n"; done
    if [[ -n "${without}" ]]; then
        ewarn "Installed without these steps: ${without//\\n/;}"
        if [[ "${DRY_RUN}" != "1" ]]; then printf '\nSkipped during the installation, to be done by hand:\n%b' "${without}" >> "${MOUNTPOINT}/root/POST-INSTALL-NOTES.txt" || true; make_it_last; fi
        without="\n\nThese steps failed and were skipped:\n\n${without}\nThey are in /root/POST-INSTALL-NOTES.txt of the new system."
    fi
    # After that: it keeps the system as it is now for good, and the progress has the hashes
    create_baseline_be
    chroot_teardown
    close_encrypted
    if [[ "${NON_INTERACTIVE:-0}" != "1" ]] && dialog_yesno "Reboot" "Installation complete.${without}\n\nReboot now?"; then
        einfo "Rebooting..."
        if [[ "${DRY_RUN}" != "1" ]]; then reboot; else einfo "[DRY-RUN] Would reboot"; fi
    else
        einfo "You can reboot manually when ready. Log: ${LOG_FILE}"
    fi
}

# --- Entry point ---
main() {
    # bash auto-populates and exports HOSTNAME from the LIVE medium's hostname.
    # That ambient value would otherwise satisfy the "HOSTNAME required" check and
    # silently leak the installer medium's name into the target. Clear it so
    # HOSTNAME is only ever set by screen_network_config (wizard) or a loaded
    # config; a missing one is then caught by validate_config.
    unset HOSTNAME

    init_logging
    einfo "========================================="
    einfo "${INSTALLER_NAME} v${INSTALLER_VERSION}"
    einfo "========================================="
    einfo "Mode: ${MODE}"
    if [[ "${DRY_RUN}" == "1" ]]; then ewarn "DRY-RUN mode enabled"; own_dry_run_dir; fi

    case "${MODE}" in
        full)
            run_configuration_wizard
            screen_progress
            run_post_install
            ;;
        configure)
            run_configuration_wizard
            ;;
        install)
            if [[ ${CONFIG_GIVEN} -eq 0 ]]; then require_own_config; fi
            config_load "${CONFIG_FILE}"
            deserialize_detected_oses
            finalize_config
            init_dialog
            say_dropped_options "${CONFIG_FILE}"
            screen_progress
            run_post_install
            ;;
        resume)
            is_root || die "--resume has to look at the disks: run it as root"
            if [[ ${CONFIG_GIVEN} -eq 1 ]]; then die "--resume takes the settings from the disk; --config goes with --install"; fi
            init_dialog
            resume_interrupted
            deserialize_detected_oses
            finalize_config
            say_dropped_options "The saved configuration"
            # From here on the disk is written to, and programs on it are run
            local since=""
            if [[ "${RESUME_WAS_STARTED}" == "1" ]]; then
                since="\n\nThis system has been started since. Its settings (/etc, /usr/local/etc) and the list of packages go back to where the installation stopped. Those of today are kept there in /root/before-resume-<date>.tar."
            fi
            if [[ "${NON_INTERACTIVE:-0}" != "1" ]] && ! dialog_yesno "Resume" "Found an interrupted installation on ${TARGET_DISK} (host ${HOSTNAME:-?}).\n\nGo on where it stopped? The disk is not partitioned again.${since}"; then
                die "Not resumed. Nothing was changed."
            fi
            screen_progress
            run_post_install
            ;;
        *) die "Unknown mode: ${MODE}" ;;
    esac
    einfo "Done."
}

main "$@"
