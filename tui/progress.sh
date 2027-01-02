#!/usr/bin/env bash
# progress.sh — screen_progress: execute install phases with checkpoints.
#
# v0.1 shows scrolling output (LIVE_OUTPUT=1 + einfo) rather than a gauge —
# on real-hardware test runs, visible command output beats a progress bar.
# Every phase is gated by a checkpoint so a crash + re-run skips finished work.
source "${LIB_DIR}/protection.sh"

# _run_phase <checkpoint> <description> <function...>
_run_phase() {
    local cp="$1" desc="$2"; shift 2
    if checkpoint_reached "${cp}"; then
        einfo "Skipping: ${desc} (checkpoint reached)"
        return 0
    fi
    einfo ""
    einfo "=== Phase: ${desc} ==="
    local skipped=${#_SKIPPED_STEPS[@]}
    maybe_exec "before_${cp}"
    "$@"
    maybe_exec "after_${cp}"
    if [[ ${#_SKIPPED_STEPS[@]} -gt ${skipped} ]]; then
        ewarn "Not marked as done, a step was skipped: ${desc}. After an interruption --resume does this phase again."
        return 0
    fi
    checkpoint_set "${cp}"
}

# _phase_bsdinstall — destructive base install via bsdinstall(8).
_phase_bsdinstall() {
    # The last line of defence: --resume goes on with what is on the disk
    if [[ "${_KEEP_DISK}" == "1" ]]; then die "--resume never partitions a disk, and the base system is not on ${TARGET_DISK}. Nothing was changed. To start over, run ./install.sh --install"; fi
    may_be_erased
    bsdinstall_run
}

# may_be_erased — Stops the installer when TARGET_DISK must not be erased, or nobody has said
# that it may. Everything on the way to the wipe comes past here.
_ERASE_CONFIRMED=""      # the disk YES was typed for, or --erase names; never from the environment
may_be_erased() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    local why answer
    why=$(disk_refusal "${TARGET_DISK}")
    if [[ -z "${why}" && "${FS_PROFILE:-zfs}" == "zfs" ]]; then why=$(zfs_refusal "${TARGET_DISK}"); fi
    if [[ -z "${why}" ]]; then why=$(size_refusal "${TARGET_DISK}" "$([[ "${SWAP_TYPE:-none}" != "partition" ]] || echo "${SWAP_SIZE_MIB:-0}")"); fi
    if [[ -n "${why}" ]]; then die "${why} Nothing was changed."; fi
    # --install has no wizard, and the name in its file can belong to another disk by now
    if [[ "${_ERASE_CONFIRMED}" == "${TARGET_DISK}" ]] || disk_is_blank "${TARGET_DISK}"; then return 0; fi
    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
        die "${TARGET_DISK} is not empty, and nobody is here to say that it may be erased. Nothing was changed. Run it without --non-interactive, or, if everything on that disk may go, add: --erase ${TARGET_DISK}"
    fi
    answer=$(dialog_inputbox "Erase This Disk" \
        "$(disk_description "${TARGET_DISK}")\n\nEverything on it will be lost.\n\nType YES (all caps) to erase it:" "") || answer=""
    if [[ "${answer}" != "YES" ]]; then die "YES was not typed. Nothing was changed."; fi
    _ERASE_CONFIRMED="${TARGET_DISK}"
}

# _phase_mount_target — re-mount the installed system + migrate checkpoints onto
# it so a reformat clears them automatically.
_phase_mount_target() {
    bsdinstall_mount_target
    _target_is_there || die "The new system is not mounted at ${MOUNTPOINT}, and nothing is written there. Mount it by hand to see why, or start over with --install."
    restore_state
    save_progress_on_target
}

# _target_is_there — Every phase from here on writes to MOUNTPOINT. On the medium that is a
# directory like any other, and the hashes and the marks ended up there.
_target_is_there() { [[ "${DRY_RUN:-0}" == "1" ]] || { _mounted_at "${MOUNTPOINT}" && [[ -x "${MOUNTPOINT}/bin/sh" ]]; }; }

# screen_progress — run all install phases.
screen_progress() {
    # Pre-install safety gate. validate_config guards the destructive bsdinstall
    # phase, but the wizard runs it only in screen_summary — the `install` and
    # `resume` modes skip the wizard entirely (install.sh), so a bad/hand-edited
    # config would otherwise reach the wipe unchecked. Re-validate here so EVERY
    # entry path is gated; validate_config is read-only and idempotent, so the
    # full-mode double-check (summary already ran it) is harmless.
    local _verr
    if ! _verr=$(validate_config); then
        eerror "Configuration is invalid — refusing to start the destructive install:"
        printf '%s\n' "${_verr}" >&2
        if [[ -n "${DIALOG_CMD:-}" ]]; then
            dialog_msgbox "Configuration Errors" \
                "Cannot start the installation — fix these first:\n\n${_verr}" || true
        fi
        die "Invalid configuration — aborting before any destructive operation"
    fi

    # Lost the connection, and the first one goes on in tmux: this one would erase the disk
    # under it
    local other; other=$(_other_installer)
    if [[ "${DRY_RUN:-0}" != "1" && -n "${other}" ]]; then
        die "Another installer is running: ${other% }. Go back to it (tmux attach), or end it first. Nothing was changed."
    fi
    # For the one after this. Without it only the open files give this one away.
    if [[ "${DRY_RUN:-0}" != "1" ]]; then echo "$$" 2>/dev/null > "${INSTALLER_PID_FILE}" || true; fi

    # Phases that are "done" are skipped, so nobody else may say which
    if [[ -e "${CHECKPOINT_DIR}" || -L "${CHECKPOINT_DIR}" ]] && ! is_own_dir "${CHECKPOINT_DIR}"; then
        ewarn "${CHECKPOINT_DIR} was not made by this installer, it is not used"
        rm -rf "${CHECKPOINT_DIR}"
    fi
    own_checkpoint_dir

    # The network may be gone since
    rm -f "${CHECKPOINT_DIR}/preflight"

    # Within-session resume: offer to continue if any checkpoint exists.
    local completed=0 cp
    for cp in "${CHECKPOINTS[@]}"; do
        checkpoint_reached "${cp}" && completed=$(( completed + 1 )) || true
    done
    if (( completed > 0 )) && [[ "${_KEEP_DISK}" != "1" ]]; then
        local rc=0
        # Nobody to ask: going on erases nothing. Only when that is not what is wanted now, and
        # --erase says that the disk may go, it starts over.
        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            if [[ "${_ERASE_CONFIRMED}" == "${TARGET_DISK}" ]] && ! _base_system_fits; then rc=1; fi
        else
            dialog_yesno "Resume installation" \
                "The base system was installed by a run before this one, in this session.\n\nGo on where it left off? The disk is not erased then. (No starts over: the disk is erased and everything is installed again.)" || rc=$?
        fi
        case "${rc}" in
            0) einfo "Resuming — ${completed} phase(s) already done"
               if checkpoint_reached "bsdinstall"; then _use_base_system; _use_base_settings; fi ;;
            # First the question, or a "no" to it loses what is done: these marks are all
            # there is until the new system has been mounted
            1) may_be_erased
               rm -rf "${CHECKPOINT_DIR}" 2>/dev/null || true
               own_checkpoint_dir
               einfo "Cleared checkpoints — starting over" ;;
            # Esc says neither, and "no" wipes the disk
            *) die "Neither resumed nor started over. Nothing was changed." ;;
        esac
    fi

    # The target is mounted already, by a run that has died: the phases go on in it, so
    # it is ours to unmount at the end.
    if checkpoint_reached "mount_target"; then _use_base_system; _TARGET_MOUNTED=1; fi

    # Every program started from here on would have them, the scripts of packages too
    export -n ROOT_PASSWORD_HASH USER_PASSWORD_HASH

    # Stream command output to the terminal (and the log) during the long phases.
    export LIVE_OUTPUT=1

    # Not again when it goes on, with --resume or in the same session
    if [[ "${_KEEP_DISK}" != "1" ]] && ! checkpoint_reached "bsdinstall"; then maybe_exec "before_install"; fi
    _run_phase "preflight"     "Preflight checks"               preflight_checks
    _run_phase "bsdinstall"    "Installing FreeBSD base system" _phase_bsdinstall
    _run_phase "mount_target"  "Mounting the installed system"  _phase_mount_target
    _run_phase "gpu"           "Graphics drivers"               gpu_install
    _run_phase "desktop"       "Desktop environment"            desktop_install
    _run_phase "device_quirks" "Device quirks"                  device_quirks_apply
    _run_phase "laptop"        "Laptop configuration"           laptop_setup_apply
    _run_phase "extras"        "Extra packages"                 install_extras
    _run_phase "finalize"      "Finalizing"                     system_finalize
    maybe_exec "after_install"      # the new system is still mounted at MOUNTPOINT

    unset LIVE_OUTPUT
    einfo ""
    einfo "=== All phases complete ==="
    return 0
}
