#!/usr/bin/env bash
# tests/test_x11.sh — The login screen: a keyboard as on the console, and a picture without a driver.
#
# Found on 02.01.2027 with FreeBSD 15.2, KDE and SDDM, in a virtual machine. The keymap of the
# wizard was used on the console only. The login screen had the American one: a password with a
# Polish letter did not fit, and as AltGr was Alt there, "ł" pressed the button Sleep. And
# without a graphics driver Xorg gave up: "Cannot run in framebuffer mode. Please specify busIDs".
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" DRY_RUN=0 NON_INTERACTIVE=1
T="$(mktemp -d "${TMPDIR:-/tmp}/x11.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
export LOG_FILE="${T}/test.log"; : > "${LOG_FILE}"
for m in constants logging utils bsdinstall desktop; do source "${LIB_DIR}/${m}.sh"; done

PASS=0 FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# The scripts for the new system are run, with its paths under R: a new one for each
chroot_sh() { sed "s#/usr/local#${R}/usr/local#g; s#sysrc #echo #g" <<< "$1" | sh >> "${R}/rc"; }
chroot_pkg() { :; }; chroot_devfs_rule_add() { :; }; try() { shift; "$@"; }
_quirk_note_init() { :; }; _quirk_note_append() { cat >> "${R}/notes"; }
sysctl() { echo "${_medium}"; }; _medium=UEFI BOOT_TYPE=auto      # how the medium was started, and what the new system is for
_install() { # <desktop> <display manager> <keymap> <gpu>
    R=$(mktemp -d "${T}/system.XXXXXX"); X="${R}/usr/local/etc/X11/xorg.conf.d"; : > "${R}/rc"; : > "${R}/notes"
    ( export DESKTOP_TYPE="$1" DISPLAY_MANAGER="$2" KEYMAP="$3" GPU_VENDOR="$4" USERNAME=""; desktop_install ) >/dev/null 2>&1 || echo "failed"
}
_layout() { sed -n 's/.*"XkbLayout" "\(.*\)"/\1/p' "${X}/00-keyboard.conf" 2>/dev/null || true; }
_has() { [[ -e "${X}/$1" ]] && echo yes || echo no; }

echo "=== keyboard ==="
_install kde sddm pl.kbd intel
assert_eq "Xorg gets the layout of the console" "pl" "$(_layout)"
assert_eq "SDDM too: its own script sets the American one over that of Xorg" "1" "$(grep -cx 'sddm_xkb_layout=pl' "${R}/rc" || true)"
_install xfce lightdm de.kbd intel
assert_eq "LightDM takes that of Xorg" "de 0" "$(_layout) $(grep -c sddm_xkb "${R}/rc" || true)"
_install kde ly uk.kbd intel; assert_eq "the United Kingdom has another name there" "gb" "$(_layout)"
_install lxqt sddm ru.kbd intel
assert_eq "Russian comes second: the user name has Latin letters" "us,ru" "$(_layout)"
assert_eq "…with the keys to change it" "yes" "$(grep -q 'grp:alt_shift_toggle' "${X}/00-keyboard.conf" && echo yes || echo no)"
_install kde sddm us.kbd intel; assert_eq "American: nothing to do" "no 0" "$(_has 00-keyboard.conf) $(grep -c sddm_xkb "${R}/rc" || true)"
_install kde sddm pl-dvorak.kbd intel
assert_eq "one nobody knows the name of: left alone, and said in the notes" "no yes" "$(_has 00-keyboard.conf) $(grep -q 'pl-dvorak.kbd' "${R}/notes" && echo yes || echo no)"
_install niri none pl.kbd intel; assert_eq "no Xorg, no file for it" "no" "$(_has 00-keyboard.conf)"
for k in $(grep -oE '"[a-z0-9]+\.kbd"' "${SCRIPT_DIR}/tui/locale_config.sh" | tr -d '"' | sort -u); do
    [[ "${k}" == us.kbd ]] || assert_eq "the wizard offers ${k}, and it has a layout" "yes" "$([[ -n "$(_xkb_layout "${k}")" ]] && echo yes || echo no)"
done

echo "=== a picture without a driver ==="
_install xfce lightdm us.kbd none
assert_eq "no driver, as chosen: Xorg is told to use the framebuffer" "yes" "$(grep -q 'Driver "scfb"' "${X}/20-scfb.conf" && echo yes || echo no)"
assert_eq "…and the notes say to delete it when there is a driver" "yes" "$(grep -q '20-scfb.conf' "${R}/notes" && echo yes || echo no)"
_install xfce lightdm us.kbd unknown; assert_eq "a card nobody knows: the same" "yes" "$(_has 20-scfb.conf)"
for g in intel amd nvidia; do _install xfce lightdm us.kbd "${g}"; assert_eq "${g} has a driver, the file would take it away" "no" "$(_has 20-scfb.conf)"; done
_medium=BIOS; _install xfce lightdm us.kbd none; assert_eq "BIOS: there is no such framebuffer, Xorg takes vesa" "no" "$(_has 20-scfb.conf)"
BOOT_TYPE=UEFI; _install xfce lightdm us.kbd none; assert_eq "the new system counts, not the medium: UEFI from a medium in BIOS mode" "yes" "$(_has 20-scfb.conf)"
_medium=UEFI BOOT_TYPE=BIOS; _install xfce lightdm us.kbd none; assert_eq "…and BIOS from one in UEFI mode" "no" "$(_has 20-scfb.conf)"
BOOT_TYPE="BIOS+UEFI"; _install xfce lightdm us.kbd none; assert_eq "for both: as this computer starts now" "yes" "$(_has 20-scfb.conf)"; BOOT_TYPE=auto
_install niri none us.kbd none; assert_eq "no Xorg, no file" "no" "$(_has 20-scfb.conf)"

echo; echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
