#!/usr/bin/env bash
# tui/disk_select.sh — Disk selection (whole-disk auto only for v0.1)
#
# v0.1 supports whole-disk auto-partition ONLY. The destructive wipe +
# partition layout is owned by lib/bsdinstall.sh: bsdinstall's auto-ZFS
# (ZFSBOOT_DISKS) and our wipe helper both take a BARE device name
# (e.g. nda0) — never a /dev/ path — because gpart, sysctl kern.disks and
# ZFSBOOT_DISKS all speak bare GEOM provider names. So TARGET_DISK is stored
# bare here, matching the entries in AVAILABLE_DISKS.
#
# Dual-boot (shrink an existing OS, reuse the ESP) is a documented TODO — the
# Linux family ships an sfdisk-based shrink wizard, but FreeBSD has no in-base
# online shrinker for NTFS/ext4 and gpart's whole-disk wipe is the only safe
# v0.1 path. We therefore force PARTITION_SCHEME=auto, and a disk that is not
# empty is taken only when ERASE is typed, with what is on it in the window.
source "${LIB_DIR}/protection.sh"

screen_disk_select() {
    # --- Build the target-disk menu (PAIRS) from hardware detection ----------
    # get_disk_list_for_dialog emits "/dev/<name>\n<desc>\n" pairs; read them
    # into an args array so dialog_menu gets tag/desc pairs with NO prompt arg.
    local -a disk_items=()
    local tag desc
    while IFS= read -r tag && IFS= read -r desc; do
        [[ -z "${tag}" ]] && continue
        disk_items+=("${tag}" "${desc}")
    done < <(get_disk_list_for_dialog || true)

    if [[ ${#disk_items[@]} -eq 0 ]]; then
        dialog_msgbox "No Disks" \
            "No suitable installation disks were detected.\n\n\
The live medium is excluded automatically. Attach a target disk\n\
(NVMe/SATA/USB) and restart the installer.\n\n\
Cannot continue."
        return "${TUI_ABORT}"
    fi

    # --- Select target disk --------------------------------------------------
    # dialog Cancel -> non-zero -> treated as TUI_BACK.
    local selected
    selected=$(dialog_menu "Select Target Disk" "${disk_items[@]}") \
        || return "${TUI_BACK}"
    [[ -z "${selected}" ]] && return "${TUI_BACK}"

    # Menu tags carry the /dev/ prefix for readability; store TARGET_DISK BARE
    # (nda0) so gpart / ZFSBOOT_DISKS / our wipe helper consume it directly.
    local disk="${selected#/dev/}"

    # Now, not after the whole wizard
    local why; why=$(disk_refusal "${disk}")
    if [[ -z "${why}" ]]; then why=$(size_refusal "${disk}"); fi
    if [[ -n "${why}" ]]; then
        dialog_msgbox "Not to This Disk" "${why}\n\nNothing was changed." || true
        if [[ "${DRY_RUN:-0}" != "1" ]]; then return "${TUI_BACK}"; fi      # a rehearsal goes on
    fi

    # --- Partition scheme: whole-disk auto only (v0.1) -----------------------
    PARTITION_SCHEME="auto"
    export PARTITION_SCHEME

    # --- What would be lost ---------------------------------------------------
    # By the disk itself: an empty one needs no typing because Windows is on another, and
    # there is more than the systems detect_installed_oses has a name for.
    local part others="" confirm
    for part in "${!DETECTED_OSES[@]}"; do
        if [[ "$(_whole_disk "${part#/dev/}")" != "${disk}" ]]; then others+="  ${part}: ${DETECTED_OSES[${part}]}\n"; fi
    done
    if [[ -n "${others}" ]]; then others="\n\nOn other disks, not touched:\n${others}"; fi

    if disk_is_blank "${disk}"; then
        dialog_yesno "Empty Disk" \
            "$(disk_description "${disk}")\n\nThe installer takes the whole disk. Use this one?${others}" \
            || return "${TUI_BACK}"
    else
        dialog_msgbox "WARNING: This Disk Is Not Empty" \
            "$(disk_description "${disk}")\n\nAll of it will be erased. The installer takes the whole disk, next to another system on the same disk it cannot install.${others}\n\nType ERASE in the next window if this is the disk." \
            || return "${TUI_BACK}"
        confirm=$(dialog_inputbox "Confirm Wipe" \
            "Type ERASE if everything on /dev/${disk} may go:" "") || return "${TUI_BACK}"
        if [[ "${confirm}" != "ERASE" ]]; then
            dialog_msgbox "Cancelled" "ERASE was not typed. Nothing was changed." || true
            return "${TUI_BACK}"
        fi
    fi

    TARGET_DISK="${disk}"
    export TARGET_DISK

    einfo "Disk: ${TARGET_DISK} (scheme: ${PARTITION_SCHEME}, whole-disk wipe)"
    return "${TUI_NEXT}"
}
