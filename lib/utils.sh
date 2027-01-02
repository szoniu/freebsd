#!/usr/bin/env bash
# utils.sh — Utility functions: try (interactive recovery), countdown, dependency checks
source "${LIB_DIR}/protection.sh"

# _has_terminal — Is there somebody who can be asked?
_has_terminal() { { : < /dev/tty; } 2>/dev/null; }

# Steps that somebody chose to go on without. The phase they are in is not marked as done,
# and the last window names them.
_SKIPPED_STEPS=()

# must — try, for a step nothing after it can do without: "continue" is not offered. It led
# to "Installation complete" on a disk without a loader, and to phases that wrote to the
# medium because nothing was mounted at /mnt.
must() { local _TRY_MUST=1; try "$@"; }

# try — Execute a command with interactive recovery on failure
# Usage: try "description" command [args...]
try() {
    local desc="$1" needed="${_TRY_MUST:-0}"
    local _TRY_MUST=0      # not for a try inside of the command
    shift

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would execute: $*"
        return 0
    fi

    while true; do
        einfo "Running: ${desc}"
        elog "Command: $*"

        local exit_code=0
        if [[ "${LIVE_OUTPUT:-0}" == "1" ]]; then
            # Show output on terminal AND log to file. The whole chroot phase
            # runs with LIVE_OUTPUT=1, so EVERY command goes through this pipe.
            # Capture the COMMAND's exit code via PIPESTATUS[0] — `tee`'s exit
            # (broken pipe / disk full) must not mask a real command
            # success/failure. The `if` also stops `set -e` from aborting on a
            # failed pipeline before we read PIPESTATUS.
            if "$@" 2>&1 | tee -a "${LOG_FILE}"; then
                exit_code=0
            else
                exit_code=${PIPESTATUS[0]}
            fi
        else
            "$@" >> "${LOG_FILE}" 2>&1 || exit_code=$?
        fi

        if [[ ${exit_code} -eq 0 ]]; then
            einfo "Success: ${desc}"
            return 0
        fi
        eerror "Failed (exit ${exit_code}): ${desc}"
        eerror "Command: $*"

        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            die "Non-interactive mode — aborting on failure: ${desc}"
        fi
        # Started with nohup or from a script: the menu would ask nobody, without an end
        if ! _has_terminal; then
            die "There is no terminal to ask what to do now — stopped at: ${desc}. Put it right and run --resume."
        fi

        # Restore stderr for dialog UI if it was redirected (fd 4 saved by screen_progress)
        local _stderr_redirected=0
        if { true >&4; } 2>/dev/null; then
            exec 2>&4
            _stderr_redirected=1
        fi

        # Back to the menu after a look at the log or a repair in the shell: running the
        # command again is a choice of its own, and for bsdinstall it erases the disk
        local choice
        while true; do
            choice=$(_ask_after_failure "${desc}" "${needed}") || choice="abort"
            case "${choice}" in
                shell)
                    ewarn "Dropping to shell. Type 'exit' to return to installer."
                    PS1="(freebsd-installer rescue) \w \$ " bash --norc --noprofile || true
                    ;;
                log)
                    local _tmplog
                    if ! command -v "${DIALOG_CMD:-dialog}" &>/dev/null; then
                        tail -50 "${LOG_FILE}" > /dev/tty || true
                    elif _tmplog=$(mktemp); then
                        tail -50 "${LOG_FILE}" > "${_tmplog}" 2>/dev/null || true
                        dialog_textbox "Log (last 50 lines)" "${_tmplog}" || true
                        rm -f "${_tmplog}" 2>/dev/null
                    fi
                    ;;
                *) break ;;
            esac
        done
        if [[ ${_stderr_redirected} -eq 1 ]]; then exec 2>>"${LOG_FILE}"; fi

        case "${choice}" in
            retry)
                ewarn "Retrying: ${desc}"
                ;;
            continue)
                ewarn "Skipping: ${desc} (user chose to continue)"
                _SKIPPED_STEPS+=("${desc}")
                return 0
                ;;
            *)
                die "Aborted by user after failure: ${desc}"
                ;;
        esac
    done
}

# _ask_after_failure <description> <1: without "continue"> — The menu; prints what was chosen
_ask_after_failure() {
    local -a items=(
        "retry"    "Retry the command"
        "shell"    "Drop to a shell (type 'exit' to return to this menu)"
        "continue" "Skip this step and continue"
        "log"      "View last 50 lines of log"
        "abort"    "Abort installation"
    )
    if [[ "$2" == "1" ]]; then unset 'items[4]' 'items[5]'; items=("${items[@]}"); fi
    if command -v "${DIALOG_CMD:-dialog}" &>/dev/null; then
        dialog_menu "Command Failed: $1" "${items[@]}"
        return
    fi

    # No dialog (e.g. inside chroot) — simple text menu
    local reply="" n
    echo "" >&2
    echo "=== FAILED: $1 ===" >&2
    for (( n = 0; n < ${#items[@]}; n += 2 )); do echo "  ${items[n]} — ${items[n+1]}" >&2; done
    while true; do      # Enter alone or a slip of the finger is no answer
        read -r -p "Choice (first letter): " reply < /dev/tty || return 1
        for (( n = 0; n < ${#items[@]}; n += 2 )); do
            if [[ -n "${reply}" && "${items[n]}" == "${reply,,}"* ]]; then echo "${items[n]}"; return 0; fi
        done
    done
}

# countdown — Display a countdown timer
# Usage: countdown <seconds> <message>
countdown() {
    local seconds="${1:-${COUNTDOWN_DEFAULT}}"
    local msg="${2:-Continuing in}"

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi

    local i
    for ((i = seconds; i > 0; i--)); do
        printf "\r%s %d seconds... " "${msg}" "${i}" >&2
        sleep 1
    done
    printf "\r%s\n" "$(printf '%-60s' '')" >&2
}

# check_dependencies — Verify required tools are available
check_dependencies() {
    local -a missing=()
    local dep

    local -a required_deps=(
        bash
        bsdinstall
        gpart
        zpool
        kenv
        pciconf
        sysctl
        mount
        umount
        chroot
        pkg
        fetch
    )

    for dep in "${required_deps[@]}"; do
        if ! command -v "${dep}" &>/dev/null; then
            missing+=("${dep}")
        fi
    done

    # TUI backend — the same question init_dialog asks, bundled gum included
    if ! _find_dialog_backend; then
        missing+=("gum|dialog|whiptail")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        eerror "Missing required dependencies:"
        local m
        for m in "${missing[@]}"; do
            eerror "  - ${m}"
        done
        return 1
    fi

    einfo "All dependencies satisfied"
    return 0
}

# is_efi — Check if booted in UEFI mode (FreeBSD: machdep.bootmethod = UEFI|BIOS)
is_efi() {
    [[ "$(sysctl -n machdep.bootmethod 2>/dev/null)" == "UEFI" ]]
}

# is_root — Check if running as root
is_root() {
    [[ "$(id -u)" -eq 0 ]]
}

# is_supported_arch — This installer targets amd64. bsdinstall, the bundled
# amd64 gum binary and the pkg sets are amd64-only. ARM64 Surface (Snapdragon X
# — Surface Pro 11th / Laptop 7th) is out of scope: it would WIPE THE DISK then
# fail on the first amd64 chroot exec. Refuse before anything destructive.
# NOT bypassable: an amd64 install cannot succeed on aarch64.
is_supported_arch() {
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64) return 0 ;;
        *) return 1 ;;
    esac
}

# ensure_dns — Add a fallback nameserver if DNS fails but a raw IP works.
# FreeBSD ping uses -t (overall timeout, seconds), not Linux's -W.
ensure_dns() {
    if ! ping -c 1 -t 3 pkg.FreeBSD.org &>/dev/null && ! ping -c 1 -t 3 freebsd.org &>/dev/null; then
        if ping -c 1 -t 3 1.1.1.1 &>/dev/null || ping -c 1 -t 3 8.8.8.8 &>/dev/null; then
            ewarn "DNS resolution failed, adding fallback nameserver 1.1.1.1"
            if ! grep -q '1.1.1.1' /etc/resolv.conf 2>/dev/null; then
                echo "nameserver 1.1.1.1" >> /etc/resolv.conf
            fi
        fi
    fi
}

# has_network — Check basic network connectivity
has_network() {
    ping -c 1 -t 3 pkg.FreeBSD.org &>/dev/null || \
    ping -c 1 -t 3 freebsd.org &>/dev/null || \
    ping -c 1 -t 3 1.1.1.1 &>/dev/null
}

# checkpoint_set — Mark a phase as completed
# Optional 2nd arg is stored as the checkpoint file's content so a later
# resume can tell *what* was done, not just *that* it was done (e.g. which
# kernel type was built — see checkpoint_validate "kernel").
checkpoint_set() {
    local name="$1"
    local meta="${2:-}"
    # On the new system: what the phase has done has to be on the disk before the mark is,
    # and the mark as well before the next phase starts
    local on_target=0
    if [[ "${CHECKPOINT_DIR}" == "${MOUNTPOINT}"/* && "${DRY_RUN:-0}" != "1" ]] && declare -F make_it_last >/dev/null; then
        on_target=1
        save_state
    fi
    ( umask 077; mkdir -p "${CHECKPOINT_DIR}" )      # or is_own_dir would refuse it
    if [[ -n "${meta}" ]]; then
        printf '%s\n' "${meta}" > "${CHECKPOINT_DIR}/${name}"
    else
        touch "${CHECKPOINT_DIR}/${name}"
    fi
    if [[ ${on_target} -eq 1 ]]; then make_it_last; fi
    einfo "Checkpoint set: ${name}"
}

# checkpoint_reached — Check if a phase is already completed
checkpoint_reached() {
    local name="$1"
    [[ -f "${CHECKPOINT_DIR}/${name}" ]]
}

# checkpoint_clear — Remove all checkpoints
checkpoint_clear() {
    rm -rf "${CHECKPOINT_DIR}"
    einfo "All checkpoints cleared"
}

# checkpoint_validate — Check if a checkpoint's artifact actually exists
# Returns 0 if checkpoint is valid, 1 if it should be re-run
checkpoint_validate() {
    local name="$1"
    case "${name}" in
        preflight)
            return 1 ;;  # always re-run (fast)
        disks)
            [[ -b "${ROOT_PARTITION:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null ;;
        rootfs_extract)
            [[ -f "${MOUNTPOINT}/usr/bin/xbps-install" ]] ;;
        xbps_preconfig)
            [[ -d "${MOUNTPOINT}/etc/xbps.d/" ]] ;;
        rootfs_download|rootfs_verify)
            ls "${MOUNTPOINT}"/void-x86_64-ROOTFS-*.tar.xz &>/dev/null 2>&1 ;;
        chroot)
            [[ -f "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/finalize" ]] ;;
        kernel)
            # A vmlinuz must exist on the target...
            if ! ls "${MOUNTPOINT}/boot/vmlinuz-"* &>/dev/null 2>&1 && \
               ! ls /boot/vmlinuz-* &>/dev/null 2>&1; then
                return 1
            fi
            # ...and it must be the kernel type the user wants *now*. The
            # checkpoint file records the type it was built for; if the user
            # switched (e.g. mainline -> lts -> surface-patched on a re-run or
            # --resume) the recorded type won't match KERNEL_TYPE, so the
            # phase must re-run instead of silently keeping the old kernel.
            local recorded
            recorded=$(cat "${CHECKPOINT_DIR}/kernel" 2>/dev/null) || true
            recorded="${recorded//[[:space:]]/}"
            [[ -z "${recorded}" ]] && return 0  # legacy checkpoint (no type) — trust it
            [[ "${recorded}" == "${KERNEL_TYPE:-mainline}" ]] ;;
        *)
            return 0 ;;  # trust checkpoint for the rest
    esac
}

# checkpoint_migrate_to_target — Move checkpoints from /tmp to target disk
# Called after mounting filesystems so checkpoints survive reformat
checkpoint_migrate_to_target() {
    local target_dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
    [[ "${CHECKPOINT_DIR}" == "${target_dir}" ]] && return 0
    mkdir -p "${target_dir}"
    # The only record of what is done: deleted here once it is there
    if [[ -n "$(command ls "${CHECKPOINT_DIR}" 2>/dev/null)" ]]; then
        cp -a "${CHECKPOINT_DIR}/"* "${target_dir}/" || die "The progress cannot be written to the new system. Is the disk full?"
    fi
    rm -rf "${CHECKPOINT_DIR}"
    CHECKPOINT_DIR="${target_dir}"
    export CHECKPOINT_DIR
}

# --- Resume from disk ---

# RESUME_FOUND_PARTITION — partition where resume data was found
RESUME_FOUND_PARTITION=""
# RESUME_FOUND_FSTYPE — filesystem type of that partition
RESUME_FOUND_FSTYPE=""
# RESUME_HAS_CONFIG — whether config file was found alongside checkpoints
RESUME_HAS_CONFIG=0

bytes_to_human() {
    local bytes="$1"
    if ((bytes >= 1073741824)); then
        printf "%.1f GiB" "$(echo "scale=1; ${bytes}/1073741824" | bc)"
    elif ((bytes >= 1048576)); then
        printf "%.1f MiB" "$(echo "scale=1; ${bytes}/1048576" | bc)"
    elif ((bytes >= 1024)); then
        printf "%.1f KiB" "$(echo "scale=1; ${bytes}/1024" | bc)"
    else
        printf "%d B" "${bytes}"
    fi
}

# get_cpu_count — Number of CPUs
get_cpu_count() {
    nproc 2>/dev/null || echo 4
}

# generate_password_hash — Create SHA-512 password hash
generate_password_hash() {
    local password="$1"
    openssl passwd -6 -stdin <<< "${password}" 2>/dev/null || \
    mkpasswd -m sha-512 --stdin <<< "${password}" 2>/dev/null || \
    { eerror "Cannot generate password hash: neither openssl nor mkpasswd available"; return 1; }
}
