#!/usr/bin/env bash
# tui/pkg_branch_config.sh — pkg repository branch: quarterly | latest
#
# FreeBSD ships two package branches built from the same ports tree:
#   quarterly — a branch cut every three months that only takes security and
#               build fixes; what the base /etc/pkg/FreeBSD.conf points at.
#   latest    — rebuilt continuously from ports HEAD.
# For a desktop/daily driver the gap is real: measured on 15.1 (X1 Titanium,
# 2026-10), quarterly held hyprland 0.55.4 and mesa 26.1.3 while latest had
# 0.56.2 and 26.2.2 — the whole Wayland stack a minor version behind. For a
# server the stability of quarterly is the point, so the default depends on
# whether a desktop was selected.
#
# The choice is applied by _emit_pkg_repo_conf (lib/bsdinstall.sh), which writes
# BOTH repos (FreeBSD-ports and FreeBSD-ports-kmods) — never one without the other.
source "${LIB_DIR}/protection.sh"

screen_pkg_branch_config() {
    # A value from a preset (or from going Back and Forward again) wins; otherwise
    # derive the default from the desktop choice made on the previous screen.
    local current="${PKG_BRANCH:-}"
    if [[ -z "${current}" ]]; then
        if [[ "${DESKTOP_TYPE:-none}" == "none" ]]; then
            current="quarterly"
        else
            current="latest"
        fi
    fi

    local choice missing other there
    while true; do
        local on_quarterly="off" on_latest="off"
        case "${current}" in
            latest) on_latest="on" ;;
            *)      on_quarterly="on" ;;
        esac

        choice=$(dialog_radiolist "Package Branch" \
            "latest"    "Rolling, rebuilt from ports HEAD (recommended for a desktop)" "${on_latest}" \
            "quarterly" "Cut every 3 months, fixes only (recommended for a server)"    "${on_quarterly}") \
            || return "${TUI_BACK}"

        if [[ -z "${choice}" ]]; then
            return "${TUI_BACK}"
        fi

        # Not every branch has every desktop every day (desktop_missing_in). Said here and not
        # after the disk is erased.
        if [[ "${DESKTOP_TYPE:-none}" == "none" ]]; then break; fi
        dialog_infobox "Package Branch" "Looking for ${DESKTOP_TYPE} in the branch ${choice}..." || true
        missing=$(desktop_missing_in "${choice}") || missing=""
        if [[ -z "${missing}" ]]; then break; fi
        other=$(_other_branch "${choice}")
        local about_other="does not have all of it either"
        if ! there=$(desktop_missing_in "${other}"); then
            about_other="could not be asked"
        elif [[ -z "${there}" ]]; then
            # Where the check before the disk is erased lets it through, the choice stays with the person
            if [[ "${DESKTOP_TYPE}" == "hyprland" || "${FORCE:-0}" == "1" ]]; then
                local keep="without it, to be built from ports" rc=0
                if [[ "${DESKTOP_TYPE}" != "hyprland" ]]; then keep="and the installation stops at the desktop, if it is not there by then"; fi
                dialog_yesno "Package Branch" "Not in the branch ${choice} at the moment: ${missing}.\n\nThe branch ${other} has it. Take ${other}?\n\n(No keeps ${choice}, ${keep}.)" || rc=$?
                case ${rc} in
                    0) choice="${other}"; break ;;
                    1) break ;;
                    *) current="${other}"; continue ;;      # Esc is no answer
                esac
            fi
            dialog_msgbox "Package Branch" "Not in the branch ${choice} at the moment: ${missing}.\n\nThe branch ${other} has it, take that one." || true
            current="${other}"
            continue
        fi
        local then_what="Go back and choose another desktop, or the installation will stop before it changes anything."
        if [[ "${DESKTOP_TYPE}" == "hyprland" ]]; then then_what="Everything else is installed, and it can be built from ports later."; fi
        dialog_msgbox "Package Branch" "Not in the branch ${choice} at the moment: ${missing}.\n\nThe branch ${other} ${about_other}. ${then_what}" || true
        break
    done

    PKG_BRANCH="${choice}"
    export PKG_BRANCH
    einfo "pkg branch: ${PKG_BRANCH} (ports + ports-kmods)"
    return "${TUI_NEXT}"
}
