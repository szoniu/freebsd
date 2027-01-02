#!/usr/bin/env bash
# tests/test_desktop_branch.sh — The desktop has to be in the chosen branch BEFORE the disk is erased.
#
# Found on 02.01.2027 with FreeBSD 15.2: `latest`, which the wizard takes for every desktop, had
# neither kde nor gnome that day (something they need had not been built), `quarterly` had no
# lxqt. The installer erased the disk, installed the base system and the graphics driver, and
# stopped at the desktop.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export _FREEBSD_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" DRY_RUN=0 NON_INTERACTIVE=1
T="$(mktemp -d "${TMPDIR:-/tmp}/desktop-branch.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
export LOG_FILE="${T}/test.log"; : > "${LOG_FILE}"

for m in constants logging utils bsdinstall desktop; do source "${LIB_DIR}/${m}.sh"; done
source "${SCRIPT_DIR}/tui/pkg_branch_config.sh"

PASS=0 FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# The catalogues as they were that day, in the form pkg.freebsd.org has them: one line of JSON
# for each package, and what it needs is in the same line with an origin of its own
_line() { printf '{"name":"%s","origin":"%s","version":"1","deps":{"kde":{"origin":"x11/kde","version":"1"}}}\n' "$1" "$2"; }
{ _line pkg ports-mgmt/pkg; _line sddm x11/sddm; _line ly x11/ly; _line lxqt x11-wm/lxqt; _line xfce x11-wm/xfce4; _line lightdm x11/lightdm; _line lightdm-gtk-greeter x11/lightdm-gtk-greeter; _line niri x11-wm/niri; } > "${T}/latest"
{ _line pkg ports-mgmt/pkg; _line sddm x11/sddm; _line ly x11/ly; _line kde x11/kde; _line gnome x11/gnome; _line gdm x11/gdm; _line niri x11-wm/niri; } > "${T}/quarterly"

uname() { case "$1" in -r) echo 15.2-RELEASE ;; -m) echo amd64 ;; esac; }
# fetch answers with the file of the branch, tar passes it on; both write down what they were asked
fetch() { local url="${*: -1}" b; echo "${url}" >> "${T}/asked"; b=$(basename "$(dirname "${url}")"); [[ ! -e "${T}/offline" && ! -e "${T}/offline-${b}" ]] || return 1; cat "${T}/${b}"; }
tar() { cat; [[ ! -e "${T}/cut" ]]; }

is_efi() { return 1; }; _quirk_note_init() { :; }; _quirk_note_append() { cat >/dev/null; }

echo "=== what a branch has ==="
_missing() { ( DESKTOP_TYPE="$1"; DISPLAY_MANAGER="$2"; desktop_missing_in "$3" ) 2>/dev/null && return 0; echo "cannot tell"; }
assert_eq "kde is not in latest" "x11/kde" "$(_missing kde ly latest)"
assert_eq "kde is in quarterly" "" "$(_missing kde ly quarterly)"
assert_eq "gnome is not in latest, and its gdm is not either" "x11/gnome gdm" "$(_missing gnome gdm latest)"
assert_eq "lxqt is not in quarterly" "x11-wm/lxqt" "$(_missing lxqt sddm quarterly)"
assert_eq "xfce with its display manager is in latest" "" "$(_missing xfce lightdm latest)"
assert_eq "no display manager chosen: the one that gets installed is looked for" "x11-wm/xfce4 lightdm lightdm-gtk-greeter" "$(_missing xfce '' quarterly)"
assert_eq "a server needs nothing" "" "$(_missing none none latest)"
assert_eq "the repository of this FreeBSD is asked" "https://pkg.freebsd.org/FreeBSD:15:amd64/latest/packagesite.pkg" "$(head -1 "${T}/asked")"
touch "${T}/offline"; assert_eq "no answer: it does not say that something is missing" "cannot tell" "$(_missing kde ly latest)"; rm "${T}/offline"
touch "${T}/cut"; assert_eq "half an answer is no answer" "cannot tell" "$(_missing kde ly latest)"; rm "${T}/cut"

cp "${T}/latest" "${T}/kept"; echo '<html>"a"b"c"d</html>' > "${T}/latest"
assert_eq "something that is no catalogue, with no error: no answer either" "cannot tell" "$(_missing kde ly latest)"; mv "${T}/kept" "${T}/latest"

echo "=== before the disk is erased ==="
die() { echo "DIED: $*"; exit 1; }
_check() { ( export DESKTOP_TYPE="$1" DISPLAY_MANAGER="$2" PKG_BRANCH="$3"; desktop_has_to_be_there; echo "goes on with ${PKG_BRANCH}" ) 2>/dev/null || true; }
out=$(_check kde ly latest)
assert_eq "kde from latest, nobody to ask: stops" "DIED" "${out%%:*}"
assert_eq "…and says which branch has it" "yes" "$([[ "${out}" == *"x11/kde"*"PKG_BRANCH=quarterly"* ]] && echo yes || echo "${out}")"
assert_eq "…and that the disk was not touched" "yes" "$([[ "${out}" == *"Nothing was changed"* ]] && echo yes || echo "${out}")"
assert_eq "kde from quarterly goes on" "goes on with quarterly" "$(_check kde ly quarterly)"
assert_eq "a server goes on" "goes on with latest" "$(_check none none latest)"
touch "${T}/offline"; assert_eq "nobody can tell: goes on, as before" "goes on with latest" "$(_check kde ly latest)"; rm "${T}/offline"
assert_eq "in neither branch: stops, and does not send anybody to the other one" "no" "$(out=$(_check mate lightdm latest); [[ "${out}" == DIED* && "${out}" != *PKG_BRANCH=* ]] && echo no || echo "${out}")"
assert_eq "hyprland in neither branch: goes on, its phase says how to build it" "goes on with latest" "$(_check hyprland none latest)"
assert_eq "--force goes past this check as well" "goes on with latest" "$(FORCE=1 _check kde ly latest)"
touch "${T}/offline-quarterly"; out=$(_check kde ly latest); rm "${T}/offline-quarterly"
assert_eq "the other branch does not answer: that is what it says" "yes" "$([[ "${out}" == DIED*"could not be asked"* && "${out}" != *"does not have"* ]] && echo yes || echo "${out}")"
NON_INTERACTIVE=0
dialog_yesno() { echo "$2" > "${T}/question"; return "${ANSWER}"; }
ANSWER=0; assert_eq "somebody is there and says yes: the other branch" "goes on with quarterly" "$(_check kde ly latest)"
assert_eq "…having read what is missing" "yes" "$(grep -q 'x11/kde' "${T}/question" && echo yes || echo no)"
ANSWER=1; assert_eq "says no: stops" "DIED" "$(out=$(_check kde ly latest); echo "${out%%:*}")"

echo "=== in the wizard ==="
SHOWN=0
dialog_infobox() { :; }
dialog_msgbox() { echo "$2" > "${T}/window"; }
# Takes what is marked, as somebody who presses Enter
dialog_radiolist() { shift; while [[ $# -ge 3 ]]; do if [[ "$3" == on ]]; then echo "$1"; return 0; fi; shift 3; done; return 1; }
_wizard() { rm -f "${T}/window"; ( export DESKTOP_TYPE="$1" DISPLAY_MANAGER="$2"; unset PKG_BRANCH; screen_pkg_branch_config >/dev/null; echo "${PKG_BRANCH}" ) 2>/dev/null || echo "left"; }
assert_eq "kde: latest is refused, quarterly is marked next" "quarterly" "$(_wizard kde ly)"
assert_eq "…after a window that says why" "yes" "$(grep -q 'x11/kde' "${T}/window" && echo yes || echo no)"
assert_eq "niri: latest, as before" "latest" "$(_wizard niri none)"
assert_eq "…without a window" "no" "$([[ -e "${T}/window" ]] && echo yes || echo no)"
sed -n '/"x11-wm\/niri"/p' "${T}/latest" | sed 's/niri/hyprland/g' >> "${T}/quarterly"
ANSWER=1; assert_eq "hyprland only in the other one: who says no keeps the branch, and builds it" "latest" "$(_wizard hyprland none)"
ANSWER=0; assert_eq "…who says yes gets the other one" "quarterly" "$(_wizard hyprland none)"
ANSWER=1; rm -f "${T}/question"; assert_eq "--force: the same for every desktop" "latest" "$(FORCE=1 _wizard kde ly)"
assert_eq "…and it says that the installation stops there" "yes" "$(grep -q 'stops at the desktop' "${T}/question" && echo yes || echo no)"
ANSWER=128; assert_eq "Esc is no answer: back to the list, where the other one is marked" "quarterly" "$(_wizard hyprland none)"
assert_eq "in neither branch: the choice stays with the person, the window says so once" "latest" "$(_wizard mate lightdm)"
touch "${T}/offline-quarterly"; w=$(_wizard kde ly); rm "${T}/offline-quarterly"
assert_eq "the other branch does not answer: said in the window, and the choice stays" "latest yes" "${w} $(grep -q 'could not be asked' "${T}/window" && echo yes || echo no)"
assert_eq "server: quarterly, and nobody is asked" "quarterly 0" "$(: > "${T}/asked"; echo "$(_wizard none none) $(wc -l < "${T}/asked" | tr -d ' ')")"

echo "=== an installation that goes on: the base system is there, with a branch of its own ==="
# preflight runs at every --resume, and the branch gets into the new system with the base
# system only: a "yes" there changed a variable, and pkg went on asking the old branch
eval "$(sed -n '/^preflight_checks() {/,/^}/p' "${SCRIPT_DIR}/install.sh")"
is_root() { :; }; is_supported_arch() { :; }; ensure_dns() { :; }; has_network() { :; }; check_dependencies() { :; }
export CHECKPOINT_DIR="${T}/checkpoints" MOUNTPOINT="${T}/mnt"; mkdir -p "${CHECKPOINT_DIR}"
_preflight() { rm -f "${T}/question"; ( export DESKTOP_TYPE=kde DISPLAY_MANAGER=ly PKG_BRANCH=latest; preflight_checks; echo "goes on with ${PKG_BRANCH}" ) 2>/dev/null || true; }
ANSWER=1 NON_INTERACTIVE=1
assert_eq "nothing installed yet: preflight stops" "DIED" "$(out=$(_preflight); echo "${out%%:*}")"
touch "${CHECKPOINT_DIR}/bsdinstall"
assert_eq "base system there: preflight neither stops nor asks" "goes on with latest no" "$(_preflight) $([[ -e "${T}/question" ]] && echo asked || echo no)"

_phase() {
    rm -rf "${MOUNTPOINT}" "${T}/question" "${T}/order"; mkdir -p "${MOUNTPOINT}$(dirname "${PKG_REPO_CONF}")"
    _emit_pkg_repo_conf "$1" | sed "s#/usr/local#${MOUNTPOINT}/usr/local#g" | sh
    "${AFTER_BASE:-:}"
    chroot_pkg() { echo "install $* from $(sed -n 's/.*(PKG_BRANCH=\([a-z]*\)).*/\1/p' "${MOUNTPOINT}${PKG_REPO_CONF}")" >> "${T}/order"; }
    # Run as it is, with a pkg that writes down which branch it was asked to use
    chroot_sh() { case "$1" in *PKGREPO*|*"pkg upgrade"*) { echo "pkg() { echo \"pkg \$1 from \$(sed -n 's/.*(PKG_BRANCH=\([a-z]*\)).*/\1/p' ${MOUNTPOINT}${PKG_REPO_CONF})\" >> ${T}/order; [ ! -e ${T}/no-network ]; }"; sed "s#/usr/local#${MOUNTPOINT}/usr/local#g" <<< "$1"; } | sh ;; esac; }
    chroot_devfs_rule_add() { :; }; try() { shift; "$@"; }
    ( export DESKTOP_TYPE="$2" DISPLAY_MANAGER="" PKG_BRANCH=latest USERNAME=""; desktop_install ) >/dev/null 2>&1 || echo "stopped"
}
NON_INTERACTIVE=0 ANSWER=0; _phase latest kde
assert_eq "yes: pkg of the new system asks the other branch" "install x11/kde from quarterly" "$(grep -E '^install x11/kde' "${T}/order")"
assert_eq "…before the first package, and those of the old one are replaced" "pkg update from quarterly|pkg upgrade from quarterly" "$(head -2 "${T}/order" | paste -sd'|' -)"
touch "${T}/no-network"; _phase latest kde; rm "${T}/no-network"
assert_eq "the packages could not be replaced: the old branch is back, so that --resume asks again" "latest" "$(sed -n 's/.*(PKG_BRANCH=\([a-z]*\)).*/\1/p' "${MOUNTPOINT}${PKG_REPO_CONF}")"
assert_eq "…and nothing of the change is left next to it" "FreeBSD.conf" "$(ls "${MOUNTPOINT}$(dirname "${PKG_REPO_CONF}")" | paste -sd' ' -)"
# Ctrl-C in the middle: the file names the new branch already, the one from before lies next to it
_cut_off() { _emit_pkg_repo_conf latest | sed "s#/usr/local#${MOUNTPOINT}/usr/local#g" | sh; mv "${MOUNTPOINT}${PKG_REPO_CONF}" "${MOUNTPOINT}${PKG_REPO_CONF}.before"; _emit_pkg_repo_conf quarterly | sed "s#/usr/local#${MOUNTPOINT}/usr/local#g" | sh; }
AFTER_BASE=_cut_off; ANSWER=0; _phase latest kde
assert_eq "cut off in the middle of the change: --resume asks again and does all of it" "pkg update from quarterly|pkg upgrade from quarterly" "$(head -2 "${T}/order" | paste -sd'|' -)"
NON_INTERACTIVE=1; _phase latest kde; NON_INTERACTIVE=0
assert_eq "…with nobody there the old branch is back" "install x11/kde from latest" "$(grep -E '^install x11/kde' "${T}/order")"
AFTER_BASE=:
ANSWER=1; _phase latest kde
assert_eq "no: as it was, the phase says what is missing" "install x11/kde from latest" "$(grep -E '^install x11/kde' "${T}/order")"
ANSWER=0; _phase quarterly kde
assert_eq "the branch is read from the new system, not from the settings: nobody is asked twice" "no" "$([[ -e "${T}/question" ]] && echo asked || echo no)"
NON_INTERACTIVE=1; _phase latest kde
assert_eq "nobody there: it does not mix branches on its own" "install x11/kde from latest" "$(grep -E '^install x11/kde' "${T}/order")"
NON_INTERACTIVE=0; _phase latest mate
assert_eq "in neither branch: nobody is asked" "no" "$([[ -e "${T}/question" ]] && echo asked || echo no)"
rm -f "${CHECKPOINT_DIR}/bsdinstall"; NON_INTERACTIVE=1

echo "=== the phase takes the same packages as the check ==="
chroot_pkg() { echo "$*" >> "${T}/installed"; }; chroot_sh() { :; }; chroot_devfs_rule_add() { :; }; try() { shift; "$@"; }
( DESKTOP_TYPE=kde DISPLAY_MANAGER=sddm USERNAME=""; desktop_install ) >/dev/null 2>&1
assert_eq "kde and sddm are installed" "x11/kde x11/sddm" "$(grep -xE 'x11/(kde|sddm)' "${T}/installed" | paste -sd' ' -)"
assert_eq "the check is made before the phase that erases the disk" "yes" \
    "$(awk '/^preflight_checks\(\)/ { f = 1 } f && /desktop_has_to_be_there/ { print "yes"; exit } f && /^}/ { exit }' "${SCRIPT_DIR}/install.sh")"

echo; echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
