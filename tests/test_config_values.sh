#!/usr/bin/env bash
# tests/test_config_values.sh — A config is read, never run (freebsd#31)
#
# --install without --config takes a file of a fixed name from /tmp, where anybody can put
# one, and a preset can come from somebody else. The installer runs as root.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _FREEBSD_INSTALLER=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
# Of its own: the tests run side by side, and one of them looks for files left behind
mkdir "${T}/tmp"; export TMPDIR="${T}/tmp"
# The exit trap must not find a real pool
export ZFS_POOL_NAME=zz-nonexistent-test
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/preset.sh"
source "${TUI_DIR}/preset_load.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

RAN="${T}/ran"
F="${T}/preset.conf"
# _loads <line> — loaded? ran something? what are HOSTNAME and KEYMAP now?
_loads() {
    (
        rm -f "${RAN}"; HOSTNAME=before KEYMAP=de
        printf '%s\n' "KEYMAP='pl'" "$1" > "${F}"
        rc=0; config_load "${F}" >/dev/null 2>&1 || rc=$?
        echo "${rc} $([[ -e "${RAN}" ]] && echo RAN || echo quiet) ${HOSTNAME} ${KEYMAP}"
    )
}
# _value <variable> — what it is after F has been loaded
_value() { ( unset "$1"; config_load "${F}" >/dev/null 2>&1 || echo "refused"; echo "${!1-unset}" ); }

echo "=== A line that is not plain text: nothing of the file is taken ==="
for _line in "HOSTNAME=\"\$(touch ${RAN})\"" "HOSTNAME=\`touch ${RAN}\`" "HOSTNAME=x\$(touch ${RAN})" "HOSTNAME=x; touch ${RAN}" \
             "HOSTNAME=x touch ${RAN}" "HOSTNAME=x#\$(touch ${RAN})" "HOSTNAME \$(touch ${RAN})='x'" "HOSTNAME='x'\$(touch ${RAN})" \
             "HOSTNAME=<(touch ${RAN})" "HOSTNAME=\$'x'\$(touch ${RAN})" "HOSTNAME=(\$(touch ${RAN}))" "HOSTNAME=x&touch ${RAN}" \
             "HOSTNAME=\"\${KEYMAP:=\$(touch ${RAN})}\"" "export HOSTNAME=\$(touch ${RAN})" "HOSTNAME='x" \
             $'export\tHOSTNAME='"\$(touch ${RAN})" "HOSTNAME[\$(touch ${RAN})]=x" "HOSTNAME+=\$(touch ${RAN})" \
             "HOSTNAME='x'"$'\r'"#\$(touch ${RAN})" "HOSTNAME='x'"$'\v'"#;touch ${RAN}" "HOSTNAME='x'"$'\f'"#\$(touch ${RAN})" $'\r'"HOSTNAME=x"; do
    assert_eq "refused: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done
assert_eq "an unknown name is skipped, not run" "0 quiet before pl" "$(_loads "NOBODY=\$(touch ${RAN})")"

echo "=== Text that would become a command later on ==="
for _line in "SWAP_SIZE_MIB='a[\$(touch ${RAN})]'" "SWAP_SIZE_MIB='08'" "KEYMAP='\$(touch ${RAN})'" "TIMEZONE='\`touch ${RAN}\`'" \
             "USERNAME='x;touch ${RAN}'" "USERNAME='x -o'" "USERNAME='-d'" "ROOT_PARTITION='/dev/sda1 -o bind /etc'" "ESP_PARTITION='-t'" "USER_GROUPS='wheel;touch ${RAN}'" "EXTRA_PACKAGES='vim & touch ${RAN}'" \
             "EXTRA_PACKAGES='vim | sh'" "EXTRA_PACKAGES='vim --repository http://x/'" "DESKTOP_EXTRAS='-X /tmp/x'" "LOCALE=\$'C\\ntouch ${RAN}'" "HOSTNAME='a b*'" "GPU_DEVICE_NAME=\$'two\\nlines'" \
             "USER_PASSWORD_HASH=\$'\$6\$a\$b\\nroot:\$6\$c\$d'" "ROOT_PASSWORD_HASH='a:b'" \
             "ARC_MAX_BYTES='a[\$(touch ${RAN})]'" "ZFS_POOL_NAME='x\";touch ${RAN};\"'" "PRIV_TOOL='doas;touch ${RAN}'" "TIMEZONE='../../../etc/master.passwd'" "LOCALE_CLASS='x:path=/tmp'"; do
    assert_eq "refused: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done

echo "=== What is loaded ==="
assert_eq "a file from Windows" "0 quiet box pl" "$(_loads "HOSTNAME='box'"$'\r')"
assert_eq "a plain word" "0 quiet box-1 pl" "$(_loads 'HOSTNAME=box-1')"
assert_eq "double quotes, spaces at the end, a comment" "0 quiet box pl" "$(_loads 'HOSTNAME="box"   # mine: $(no)')"
assert_eq "an empty value" "0 quiet  pl" "$(_loads 'HOSTNAME=')"
assert_eq "export in front" "0 quiet box pl" "$(_loads $'export \t HOSTNAME=\'box\'')"
assert_eq "the last line without its end" "last" "$(printf "KEYMAP='pl'\nHOSTNAME='last'" > "${F}"; _value HOSTNAME)"
while IFS='=' read -r _name _text; do
    [[ -n "${_name}" ]] || continue
    printf '%s=%s\n' "${_name}" "${_text@Q}" > "${F}"
    assert_eq "${_name}: ${_text}" "${_text}" "$(_value "${_name}")"
done <<'GOOD'
TIMEZONE=America/Port-au-Prince
ZFS_POOL_OPTS=-O compression=lz4 -O atime=off
BOOT_TYPE=BIOS+UEFI
KEYMAP=pl.kbd
TARGET_DISK=nda0
ESP_PARTITION=/dev/nda0p1
LOCALE=en_US.UTF-8
ARC_MAX_BYTES=4294967296
WIFI_DEVICE_ID=14c3:0616
DETECTED_OSES_SERIALIZED=nda0p1=Windows (system)
USERNAME=jan.k-1
USER_GROUPS=wheel,operator,video
ROOT_PASSWORD_HASH=$6$a.b/c$d
USER_PASSWORD_HASH=!*
GOOD
for _f in "${SCRIPT_DIR}"/presets/*.conf; do
    [[ -f "${_f}" ]] || continue
    assert_eq "the example $(basename "${_f}")" "0" "$( ( rc=0; config_load "${_f}" >/dev/null 2>&1 || rc=$?; echo "${rc}" ) )"
done
# Whatever config_save writes about people, systems and devices has to come back
for _text in "it's" 'a"b' 'back\slash' $'a\ttab' $'\e[2J' 'żółć $HOME `x`' "'" "\\'" ' ' '; (x) #'; do
    ( FULLNAME="${_text}"; config_save "${F}" ) >/dev/null 2>&1
    assert_eq "round trip: ${_text@Q}" "${_text@Q}" "$( ( FULLNAME=""; config_load "${F}" >/dev/null 2>&1 || true; echo "${FULLNAME@Q}" ) )"
    assert_eq "…also in the C locale" "${_text@Q}" "$( ( export LC_ALL=C; FULLNAME=""; config_load "${F}" >/dev/null 2>&1 || true; unset LC_ALL; echo "${FULLNAME@Q}" ) )"
done

echo "=== What the wizard cannot save so that it loads again is said on the summary ==="
# _summary <variable> <value> — what validate_config says about it
_summary() { ( printf -v "$1" '%s' "$2"; DRY_RUN=1 validate_config 2>/dev/null || true ) | grep -- "- $1 " || true; }
assert_eq "a value that would be refused later" "1" "$(_summary EXTRA_PACKAGES 'vim (x)' | grep -c 'must not contain' || true)"
assert_eq "a size typed with a zero in front" "- SWAP_SIZE_MIB has to be a number" "$(_summary SWAP_SIZE_MIB 04096)"
assert_eq "a good one is not mentioned" "" "$(_summary EXTRA_PACKAGES 'vim htop')"

echo "=== The real way in: install.sh --install, the file waits at its fixed place ==="
printf '%s\n' "TARGET_DISK='/dev/null'" "HOSTNAME=x\$(touch ${RAN})" > "${CONFIG_FILE}"; rm -f "${RAN}"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --install --dry-run --non-interactive 2>&1 < /dev/null) || rc=$?
assert_eq "the installer stops, nothing is run" "stopped quiet" "$([[ ${rc} -ne 0 ]] && echo stopped || echo "went on") $([[ -e "${RAN}" ]] && echo RAN || echo quiet)"
assert_eq "…and says which line and why" "yes" "$([[ "${out}" == *"Line 2 of ${CONFIG_FILE}: the value of HOSTNAME is not plain text"* ]] && echo yes || echo "no: ${out}")"
assert_eq "…without leaving a copy" "0" "$(find "${TMPDIR}" -maxdepth 1 -name '*config-safe*' -newer "${CONFIG_FILE}" 2>/dev/null | wc -l | tr -d ' ')"

echo "=== Whose file it is: the one of a fixed name in /tmp can be anybody's ==="
# ls that gives the file to another user, as only root could
mkdir -p "${T}/owner"
printf '#!/bin/sh\nPATH="${PATH#*:}" ls "$@" | awk -v o="${OWNER}" -v m="${MODE:-}" '\''{ if (o != "") $3 = o; if (m != "") $1 = m; print }'\''\n' > "${T}/owner/ls"; chmod +x "${T}/owner/ls"
# _ours <owner> <who runs it> [who has asked for sudo] — yes or no
_ours() {
    ( export PATH="${T}/owner:${PATH}" OWNER="$1" MODE="${MODE:-}"; unset SUDO_UID DOAS_USER; if [[ -n "${3:-}" ]]; then SUDO_UID="$3"; fi; if [[ -n "${DOAS:-}" ]]; then DOAS_USER="${DOAS}"; fi
      id() { echo 1234; }; eval "$(declare -f config_is_ours | sed "s/\${EUID}/$2/g")"; if config_is_ours "${F}"; then echo yes; else echo no; fi )
}
echo "HOSTNAME='box'" > "${F}"; chmod 600 "${F}"
assert_eq "root's" "yes" "$(_ours 0 0)"
assert_eq "of the one who has asked for sudo" "yes" "$(_ours 1000 0 1000)"
assert_eq "…or for doas" "yes" "$(DOAS=jan _ours 1234 0)"
assert_eq "of somebody else" "no no" "$(_ours 1001 0 1000) $(DOAS=jan _ours 1001 0)"
assert_eq "root by su: nobody has said who asked" "no" "$(_ours 1000 0)"
assert_eq "without root: one's own, and no word of sudo counts" "yes no" "$(_ours 1000 1000) $(_ours 1001 1000 1001)"
assert_eq "others can write to it" "no no" "$(MODE=-rw-rw---- _ours 0 0) $(MODE=-rw-----w- _ours 0 0)"
assert_eq "a link leads anywhere" "no" "$(ln -s "${F}" "${T}/link"; F="${T}/link"; _ours 0 0)"
printf '%s\n' "TARGET_DISK='/dev/null'" "NOBODY='x'" > "${CONFIG_FILE}"; chmod 600 "${CONFIG_FILE}"
_install() { PATH="${T}/owner:${PATH}" OWNER="$1" bash "${SCRIPT_DIR}/install.sh" --install --dry-run --non-interactive "${@:2}" 2>&1 < /dev/null || true; }
assert_eq "--install stops at somebody else's, before it is read" "1 0" "$(_install 4321 > "${T}/out"; grep -c 'was not written by root or by you' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
rm -f "${T}/absent"
assert_eq "…and at one that is not there: put there a moment later, it would be read unchecked" "1 0" "$(CONFIG_FILE="${T}/absent" _install "" > "${T}/out"; grep -c 'Configuration file not found' "${T}/out" || true) $( ( CONFIG_FILE="${T}/absent"; require_own_config ) >/dev/null 2>&1 && echo 1 || echo 0)"
assert_eq "…reads one's own" "0 1" "$(_install "" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
assert_eq "…and one that is named, whoever wrote it" "0 1" "$(_install 4321 --config "${CONFIG_FILE}" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"

echo "=== The preset screen ==="
# _screen <line> — the screen with that preset: its answer, HOSTNAME, the title of the window
_screen() {
    (
        printf '%s\n' "KEYMAP='pl'" "$1" > "${F}"; : > "${T}/window"
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${F}"; }
        dialog_yesno() { return 1; }; dialog_msgbox() { printf '%s\n' "$1" "$2" > "${T}/window"; }
        HOSTNAME=mine; rc=0; screen_preset_load >/dev/null 2>&1 || rc=$?
        echo "${rc} ${HOSTNAME} $(head -1 "${T}/window")"
    )
}
assert_eq "a preset with a command: a message and back, nothing is taken" "${TUI_BACK} mine Preset Not Loaded" "$(_screen "HOSTNAME=\$(touch ${RAN})")"
assert_eq "…naming the line and the variable" "1" "$(grep -c 'Line 2 .*HOSTNAME' "${T}/window" || true)"
assert_eq "a good one goes on" "${TUI_NEXT} box " "$(_screen "HOSTNAME='box'")"

echo "=== whiptail puts the chosen items in quotes ==="
# Kept, they would make the config of this very run unreadable
mkdir -p "${T}/bin"; printf '#!/bin/sh\nprintf %%s "\\"firefox\\" \\"kate\\"" >&2\n' > "${T}/bin/whiptail"; chmod +x "${T}/bin/whiptail"
assert_eq "the list comes without them" "firefox kate" "$(DIALOG_CMD="${T}/bin/whiptail"; dialog_checklist "Apps" firefox "Web" on kate "Text" on 2>/dev/null || true)"

echo "=== What is saved or found again never goes into somebody else's file ==="
echo old > "${CONFIG_FILE}"; exec 3< "${CONFIG_FILE}"
( HOSTNAME=box; config_save "${CONFIG_FILE}" ) >/dev/null 2>&1
assert_eq "config_save: a new file, whoever had the old one open reads the old one" "old -rw-------" "$(cat <&3) $(command ls -l "${CONFIG_FILE}" | cut -c1-10)"
exec 3<&-
assert_eq "…and nothing else is left" "1" "$(find "${T}" -maxdepth 1 -name 'config.conf*' | wc -l | tr -d ' ')"
printf '%s\n' "HOSTNAME='box'" "KEYMAP=\$(touch ${RAN})" > "${F}"; rm -f "${RAN}"
rc=0; ( preset_compare "${F}" ) >/dev/null 2>&1 || rc=$?
assert_eq "comparing with a preset runs nothing either" "1 quiet" "${rc} $([[ -e "${RAN}" ]] && echo RAN || echo quiet)"
printf '%s\n' "FULLNAME=\$'x\\na[\$(touch ${RAN})]=y'" > "${F}"
( preset_compare "${F}" ) >/dev/null 2>&1 || true
assert_eq "…nor a command in the second line of a value" "quiet" "$([[ -e "${RAN}" ]] && echo RAN || echo quiet)"
printf '%s\n' "HOSTNAME='box'" > "${F}"
assert_eq "…and still shows the difference" "DIFF: HOSTNAME: preset='box' current='mine'" "$(HOSTNAME=mine; preset_compare "${F}" 2>/dev/null | grep HOSTNAME || true)"

echo "=== An exported preset is a file of its own ==="
echo old > "${T}/exported.conf"; chmod 644 "${T}/exported.conf"; exec 3< "${T}/exported.conf"
( ROOT_PASSWORD_HASH='$6$a$b' KEYMAP=pl; preset_export "${T}/exported.conf" ) >/dev/null 2>&1 || true
assert_eq "whoever had the old file open does not get the hashes" "old" "$(cat <&3)"; exec 3<&-
assert_eq "…the new one is for its owner only" "-rw-------" "$(command ls -l "${T}/exported.conf" | cut -c1-10)"
assert_eq "…and loads" "pl" "$( ( unset KEYMAP; config_load "${T}/exported.conf" >/dev/null 2>&1; echo "${KEYMAP:-}" ) )"
assert_eq "…with nothing left beside it" "1" "$(find "${T}" -maxdepth 1 -name 'exported.conf*' | wc -l | tr -d ' ')"

echo ""
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
