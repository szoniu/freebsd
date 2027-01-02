#!/usr/bin/env bash
# tests/test_accounts.sh — Passwords and accounts of the new system (freebsd#32)
#
# sudo let nobody in. The user had bash as a shell when pkg had not delivered it. An unknown
# group stopped the installation after the disk had been erased, every time. The password
# hashes stayed on the medium, readable for all.
# shellcheck disable=SC2034  # variables that the functions under test read
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp" "${T}/etc" "${T}/bin" "${T}/keymaps"; export TMPDIR="${T}/tmp"
export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 DRY_RUN=0 SCRIPT_DIR GUM_BACKEND=0
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" INSTALLER_PID_FILE="${T}/installer.pid"
export BASE_ETC="${T}/etc" KEYMAP_DIR="${T}/keymaps" CALLS="${T}/calls"
unset ZFS_POOL_NAME HOSTNAME USERNAME
# shellcheck disable=SC1090
for _m in constants logging utils dialog config resume hardware bsdinstall chroot desktop system preset; do source "${LIB_DIR}/${_m}.sh"; done
# shellcheck disable=SC1090
for _m in user_config locale_config preset_save progress; do source "${TUI_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

# Of base.txz 15.1
for _n in root toor daemon operator bin tty kmem games news man sshd www nobody; do echo "${_n}:*:0:0::/:/bin/sh"; done > "${BASE_ETC}/passwd"; printf 'ola:*:1001:1001::/:/bin/sh\ncups:*:193:193::/:/bin/sh\n' >> "${BASE_ETC}/passwd"; : > "${BASE_ETC}/master.passwd"
for _n in wheel daemon kmem sys tty operator mail bin news man games ftp staff sshd guest video realtime dialer network www nobody; do echo "${_n}:*:0:"; done > "${BASE_ETC}/group"; echo 'cups:*:193:' >> "${BASE_ETC}/group"
touch "${KEYMAP_DIR}"/{us,pl,de,br}.kbd

echo "=== What the new system would not take ==="
_problem() { [[ -n "$(account_problem "$1" "$2")" ]] && echo no || echo fine; }
assert_eq "names: jan; root; operator; toor; www" "fine no no no no" "$(for _n in jan root operator toor www; do _problem USERNAME "${_n}"; done | paste -sd' ' -)"
assert_eq "not a part of a name" "fine fine" "$(_problem USERNAME oper) $(_problem USERNAME wwwjan)"
assert_eq "groups: the usual ones; with a space; audio; plugdev" "fine fine no no" "$(_problem USER_GROUPS wheel,operator,video) $(_problem USER_GROUPS 'wheel, video') $(_problem USER_GROUPS wheel,audio) $(_problem USER_GROUPS plugdev)"
assert_eq "run from an installed FreeBSD: its users are no accounts of the system, its packages are" "fine no" "$(_problem USERNAME ola) $(_problem USERNAME cups)"
assert_eq "…and a group of its packages is not in the new system" "no" "$(_problem USER_GROUPS wheel,cups)"
assert_eq "none at all; a pattern; a name pw would not take" "fine no no fine" "$(_problem USER_GROUPS '') $(cd "${BASE_ETC}" && touch wheel && _problem USER_GROUPS 'whee*') $(_problem USERNAME "$(printf 'x%.0s' {1..33})") $(_problem USERNAME "$(printf 'x%.0s' {1..32})")"
assert_eq "full names: with a letter of ours; with a colon" "fine no" "$(_problem FULLNAME 'Józef Żuk') $(_problem FULLNAME 'Jan: work')"
assert_eq "keymaps: pl; br; one that is not there" "fine fine no" "$(_problem KEYMAP pl.kbd) $(_problem KEYMAP br.kbd) $(_problem KEYMAP br275.kbd)"
assert_eq "…and without the end of its name, as rc.conf takes it" "fine no" "$(_problem KEYMAP pl) $(_problem KEYMAP xx)"
assert_eq "not on FreeBSD (the tests): nothing to compare with" "fine fine" "$(BASE_ETC=/no/such _problem USERNAME root) $(BASE_ETC=/no/such _problem USER_GROUPS audio)"
_valid() { ( DRY_RUN=1 TARGET_DISK=da0 FS_PROFILE=zfs HOSTNAME=box TIMEZONE=UTC LOCALE=en_US.UTF-8 USERNAME=jan ROOT_PASSWORD_HASH=x USER_PASSWORD_HASH=x USER_GROUPS=wheel; eval "$1"; validate_config 2>/dev/null && echo fine ) | cut -c1-14; }
assert_eq "known before the disk is erased" "fine|- USER_GROUPS:|- USERNAME: 'r|- FULLNAME: Th|- KEYMAP: Ther" "$(_valid :)|$(_valid 'USER_GROUPS=wheel,audio')|$(_valid 'USERNAME=root')|$(_valid 'FULLNAME=a:b')|$(_valid 'KEYMAP=xx.kbd')"
assert_eq "--resume: that account is there by now" "fine" "$(_valid '_KEEP_DISK=1 USERNAME=root')"
assert_eq "every keymap of the wizard is one of 15.1" "" "$(grep -oE '"[a-z0-9]+\.kbd"' "${TUI_DIR}/locale_config.sh" | tr -d '"' | sort -u | grep -vxE '(us|uk|pl|de|fr|es|it|br|ru|jp)\.kbd' | paste -sd' ' -)"

echo "=== The screen ==="
# _typed <answers>... — to the questions of screen_user_config after the password of root
_typed() {
    ( answers=("$@"); echo 0 > "${T}/n"; : > "${T}/said"; dialog_passwordbox() { echo secret; }; generate_password_hash() { echo "hash"; }; dialog_radiolist() { echo doas; }
      dialog_msgbox() { echo "$2" >> "${T}/said"; }; dialog_inputbox() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; echo "${answers[n]:-}"; }
      screen_user_config 2>/dev/null; echo "${USERNAME}|${FULLNAME}|${USER_GROUPS}|$(env | grep -c PASSWORD_HASH)" )
}
assert_eq "asked again until it fits; no hash in the environment of other programs" "jan|Jan|wheel,video|0" "$(_typed root jan 'Jan: x' Jan wheel,audio 'wheel, video')"
assert_eq "…and said why, each time" "3" "$(wc -l < "${T}/said" | tr -d ' ')"
# _keys <code> — which keymaps were loaded. In tmux /dev/tty is no keyboard: kbdcontrol says so, and ends with 0
_keys() { ( unset SSH_CONNECTION; : > "${CALLS}"; : > "${T}/vt"; : > "${T}/tty"; KEYBOARDS=("${T}/tty" "${T}/vt"); kbdcontrol() { if [[ -n "${IN_TMUX:-}" && "$(readlink /proc/self/fd/0)" != */vt ]] || [[ -n "${NO_KEYS:-}" ]]; then echo "kbdcontrol: setting keymap: Inappropriate ioctl for device" >&2; return 0; fi; echo "kbd $(basename "$2")" >> "${CALLS}"; }; eval "$1" ) >/dev/null 2>&1; paste -sd' ' "${CALLS}"; }
assert_eq "on the console; in tmux there; over SSH there is nothing to switch" "kbd de.kbd|kbd de.kbd|" "$(_keys 'use_keymap de.kbd')|$(IN_TMUX=1 _keys 'use_keymap de')|$(_keys 'SSH_CONNECTION=x; use_keymap de.kbd')"
assert_eq "it could not be switched: known" "fine no fine" "$(_keys 'use_keymap de.kbd && echo fine > "${CALLS}" || echo no > "${CALLS}"') $(NO_KEYS=1 _keys 'use_keymap de.kbd && echo fine > "${CALLS}" || echo no > "${CALLS}"') $(NO_KEYS=1 _keys 'SSH_CONNECTION=x; use_keymap de.kbd && echo fine > "${CALLS}" || echo no > "${CALLS}"')"
# ly, the login screen of KDE, leaves out what is not plain ASCII (02.01.2027, FreeBSD 15.2)
_passwords() { # <display manager> <password of the user, typed first> <typed when it was refused>
    ( DISPLAY_MANAGER="$1" DESKTOP_TYPE=kde; export FIRST="$2" SECOND="$3" N="${T}/n-$1-$RANDOM"; : > "${N}"
      use_keymap() { :; }; generate_password_hash() { echo "hash of $1"; }
      dialog_passwordbox() { case "$2" in *"root password"*) echo toor ;; *) if [[ -s "${N}" ]]; then echo "${SECOND}"; else echo "${FIRST}"; fi ;; esac; }
      dialog_msgbox() { echo "$2" > "${N}"; }; dialog_inputbox() { echo "$3"; }; dialog_radiolist() { echo doas; }
      screen_user_config >/dev/null 2>&1; echo "${USER_PASSWORD_HASH}|$(if grep -q 'ASCII' "${N}"; then echo told; elif [[ -s "${N}" ]]; then echo "something else"; else echo quiet; fi)" )
}
assert_eq "ly: a password it cannot take is refused, and why is said" "hash of zolwik|told" "$(_passwords ly żółwik zolwik)"
assert_eq "a preset that names no login screen gets ly with KDE" "hash of zolwik|told" "$(_passwords '' żółwik zolwik)"
assert_eq "ly: every sign of ASCII is fine" 'hash of a b~!"#$%&/()=?\^`{|}|quiet' "$(_passwords ly 'a b~!"#$%&/()=?\^`{|}' zolwik)"
assert_eq "SDDM and the console take the letters" "hash of żółwik|quiet" "$(_passwords sddm żółwik zolwik)"
assert_eq "a preset goes past the screen with the keymap" "kbd de.kbd" "$(_keys 'KEYMAP=de.kbd; dialog_passwordbox() { return 1; }; screen_user_config')"
assert_eq "the keyboard of the new system is on before the passwords are typed" "kbd de.kbd" "$(_keys 'dialog_menu() { echo de.kbd; }; dialog_inputbox() { echo UTC; }; dialog_radiolist() { echo en_US.UTF-8; }; for _try in 1; do screen_locale_config; done' | grep -o 'kbd de.kbd')"

echo "=== The accounts in the new system ==="
for _c in sysrc tzsetup cap_mkdb; do printf '#!/bin/sh\n' > "${T}/bin/${_c}"; done
printf '#!/bin/sh\necho "pw $*" >> "${CALLS}"\nif [ "$1" = usershow ]; then exit 1; fi\n' > "${T}/bin/pw"
# pkg as it is without a network, or with one package missing
printf '#!/bin/sh\necho "pkg $*" >> "${CALLS}"\nif [ -n "${NO_NET:-}" ]; then exit 1; fi\nif [ "$1" = install ]; then shift 2; for p; do [ "$p" != "${MISSING:-}" ] || exit 1; done; for p; do : > "${R}/usr/local/bin/$p"; chmod +x "${R}/usr/local/bin/$p"; done; fi\n' > "${T}/bin/pkg"
chmod +x "${T}/bin/"*; export R="${T}/mnt"
# _setup <settings> — the script that runs in the chroot, in a directory instead
_setup() {
    ( rm -rf "${R}"; mkdir -p "${R}/etc" "${R}/usr/local/bin" "${R}/usr/local/etc" "${R}/boot" "${R}/tmp"; : > "${CALLS}"; FS_PROFILE=ufs HOSTNAME=box USERNAME=jan FULLNAME=Jan TIMEZONE=UTC ROOT_PASSWORD_HASH='$6$a$r' USER_PASSWORD_HASH='$6$a$u' USER_GROUPS=wheel PRIV_TOOL=doas
      eval "$1"; _emit_setup_script | sed "s|/usr/local/|@LOCAL@|g; s|/etc/|${R}/etc/|g; s|/boot/|${R}/boot/|g; s|@LOCAL@|${R}/usr/local/|g" > "${R}/tmp/installscript"; chmod 755 "${R}/tmp/installscript"
      PATH="${T}/bin:${PATH}" sh "${R}/tmp/installscript" >/dev/null 2>"${T}/err"; echo "$?" )
}
assert_eq "the account starts with a shell that is there" "0 /bin/sh" "$(_setup :) $(grep -oE 'useradd .*' "${CALLS}" | grep -oE -- '-s [^ ]+' | cut -c4-)"
assert_eq "…and has bash as soon as bash is there" "usermod -n jan -s /usr/local/bin/bash" "$(grep -oE 'usermod .*-s .*' "${CALLS}" | sed "s|${R}||")"
assert_eq "stopped after this: root is within reach all the same" "permit persist :wheel" "$(cat "${R}/usr/local/etc/doas.conf")"
assert_eq "…with sudo as well" "%wheel ALL=(ALL:ALL) ALL -r--r-----" "$(_setup PRIV_TOOL=sudo >/dev/null; cat "${R}/usr/local/etc/sudoers.d/wheel") $(command ls -l "${R}/usr/local/etc/sudoers.d/wheel" | cut -c1-10)"
_groups() { _setup "$1" >/dev/null; grep -oE 'useradd .*' "${CALLS}" | grep -oE -- '-G [^-]+' || echo none; }
assert_eq "groups: with a space behind the comma; not said; none wanted" "-G wheel,video |-G wheel,operator,video |none" "$(_groups "USER_GROUPS='wheel, video'")|$(_groups 'unset USER_GROUPS')|$(_groups "USER_GROUPS=''")"
assert_eq "…nothing between two commas; commas only" "-G wheel,video |none" "$(_groups "USER_GROUPS=',wheel, ,,video,'")|$(_groups "USER_GROUPS=' , '")"
assert_eq "one package that is missing does not keep the others away" "bash git" "$(MISSING=doas _setup : >/dev/null; command ls "${R}/usr/local/bin" | paste -sd' ' -)"
assert_eq "the script is for root only, also when it fails half way" "-rwx------" "$(command ls -l "${R}/tmp/installscript" | cut -c1-10)"

# _layer <settings> — the same at the end, from outside
chroot() { local root="$1"; shift; if [[ "$1" == env ]]; then while [[ "$1" != pkg ]]; do shift; done; fi; if [[ "$1" == /bin/sh ]]; then PATH="${T}/bin:${PATH}" sh -c "$(sed "s|/usr/local/|${root}/usr/local/|g" <<< "$3")"; else PATH="${T}/bin:${PATH}" "$@"; fi; }
_layer() { ( USERNAME=jan PRIV_TOOL=doas _SKIPPED_STEPS=(); eval "$1"; : > "${CALLS}"; _system_account_layer >/dev/null 2>&1; echo "missing:${ACCOUNT_LAYER_MISSING} skipped:${#_SKIPPED_STEPS[@]} $(grep -oE 'usermod .*' "${CALLS}")" ); }
NO_NET=1 _setup : >/dev/null
assert_eq "no network then, and there is one now" "missing: skipped:0 usermod -n jan -s /usr/local/bin/bash" "$(_layer :)"
NO_NET=1 _setup : >/dev/null
assert_eq "none now either: said, and /bin/sh stays" "missing: bash git doas skipped:1 " "$(NO_NET=1 _layer :)"
_setup : >/dev/null
assert_eq "everything is there: nothing is installed again" "0" "$(_layer : >/dev/null; grep -c '^pkg' "${CALLS}")"
rm -f "${R}/usr/local/etc/doas.conf"; ( umask 002; _layer : >/dev/null )
assert_eq "doas lets the group wheel in, and nobody else may write there" "permit persist :wheel -rw-r--r--" "$(cat "${R}/usr/local/etc/doas.conf") $(command ls -l "${R}/usr/local/etc/doas.conf" | cut -c1-10)"
_setup PRIV_TOOL=sudo >/dev/null; _layer PRIV_TOOL=sudo >/dev/null
assert_eq "sudo as well" "%wheel ALL=(ALL:ALL) ALL" "$(cat "${R}/usr/local/etc/sudoers.d/wheel")"
assert_eq "…readable for root and its group, or sudo refuses the file" "-r--r-----" "$(command ls -l "${R}/usr/local/etc/sudoers.d/wheel" | cut -c1-10)"

echo "=== What bsdinstall is started with ==="
# As it does it: two copies of the script, with the umask of everybody
bsdinstall() { umask 022; printf 'geli: no such sector\nx \\$6\\$a\\$r y $6$a$r z\n' > "${TMPDIR}/bsdinstall_log"; cp "$2" "${TMPDIR}/bsdinstall-installscript-setup"; command ls -ld "${TMPDIR}" | cut -c1-10 > "${T}/seen"; echo "${BSDINSTALL_CONFIGCURRENT:-clean} ${BSDINSTALL_CHROOT}" >> "${T}/seen"; return "${BSD_FAILS:-0}"; }
_bsd() { ( BSDINSTALL_CONFIGCURRENT=yes; export BSDINSTALL_CONFIGCURRENT; FS_PROFILE=ufs TARGET_DISK=da0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$r'; bsdinstall_wipe_target() { :; }; bsdinstall_run; echo ran ) 2>/dev/null; }
assert_eq "a directory for root only, and nothing of the menu of the medium" "ran drwx------ clean ${MOUNTPOINT}" "$(_bsd) $(paste -sd' ' "${T}/seen")"
assert_eq "…nothing is left of it" "0" "$(find "${T}/tmp" -name '*bsdinstall*' | wc -l | tr -d ' ')"
: > "${LOG_FILE}"; BSD_FAILS=1 _bsd >/dev/null
assert_eq "it failed: what it says about that is in our log, without the hashes" "1 1 0" "$(grep -c 'no such sector' "${LOG_FILE}") $(grep -c 'x <hash> y <hash> z' "${LOG_FILE}") $(grep -c '[$]a' "${LOG_FILE}")"
assert_eq "…and it does not pass for done" "" "$(BSD_FAILS=1 _bsd)"
assert_eq "the exit trap deletes it as well" "1" "$(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c remove_bsdinstall_tmp)"
# Measured in a VM: waiting at a menu, started from an interactive shell, and the terminal gone. Without a
# trap of its own for that signal bash ends there and then, and the passphrase stays in /tmp
assert_eq "the terminal goes away while it waits for an answer: everything is deleted as well" "3" "$( ( eval "$(grep -E "^trap .*(EXIT|INT|TERM|HUP)\$" "${SCRIPT_DIR}/install.sh")"; trap -p INT TERM HUP; trap - EXIT ) | grep -c "cleanup; exit")"
_dry() { ( DRY_RUN=1 FS_PROFILE=ufs TARGET_DISK=da0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH="$1"; bsdinstall_run ) > "${T}/dry" 2>&1; echo "$(grep -c 'salt' "${T}/dry") $(grep -c '<hash>' "${T}/dry")"; }
assert_eq "a dry run shows the script without the hashes, of whatever kind" "0 1|0 1|0 1" "$(_dry '$6$salt$hash')|$(_dry '$2b$10$salt')|$(_dry '$5$rounds=5000$salt$x')"
_phases() { ( export ROOT_PASSWORD_HASH='$6$a$r' USER_PASSWORD_HASH='$6$a$u'; validate_config() { :; }; may_be_erased() { :; }; save_progress_on_target() { :; }; _run_phase() { env | grep -c PASSWORD_HASH; }; DRY_RUN=1; screen_progress 2>/dev/null ) | sort -u | paste -sd' ' -; }
assert_eq "no program of any phase gets them" "0" "$(_phases)"

echo "=== The passphrase of the disk ==="
# _phrase <FS_PROFILE> <typed>... — what ends up in the file
_phrase() {
    ( FS_PROFILE="$1" GELI_ROOT=1 KEYMAP=de.kbd; shift; typed=("$@"); echo 0 > "${T}/n"; _has_terminal() { [[ -z "${NO_TTY:-}" ]]; }; zfsboot_takes_passphrase() { [[ -z "${OTHER_ZFSBOOT:-}" ]]; }; dialog_msgbox() { echo "$1: $2" >> "${T}/said"; }; use_keymap() { echo "$1" >> "${T}/maps"; [[ -z "${NO_KEYS:-}" ]]; }; : > "${T}/said"; : > "${T}/maps"
      dialog_passwordbox() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; printf '%s\n' "${typed[n]:-}"; }
      trap 'give_keymap_back' EXIT
      _ask_geli_passphrase 2>/dev/null; echo typed >> "${T}/maps"; if [[ -z "${_GELI_PASSFILE}" ]]; then echo "not asked"; exit 0; fi; printf '[%s]' "$(cat "${_GELI_PASSFILE}")" ) || echo stops
}
assert_eq "ZFS is asked by us as well, with every sign as it was typed" "[ two words ]" "$(_phrase zfs ' two words ' ' two words ')"
assert_eq "…typed with the keyboard of the loader, and back at once" "us.kbd de.kbd typed" "$(paste -sd' ' "${T}/maps")"
assert_eq "…back as well when somebody gives up" "stops us.kbd de.kbd" "$(eval "$(declare -f _phrase | sed '1s/_phrase/_gives_up/; s/dialog_passwordbox () *$/&/; s/printf .%s.n. "${typed\[n\]:-}"/return 1/')"; _gives_up zfs a) $(paste -sd' ' "${T}/maps")"
assert_eq "…and the exit trap does that" "1" "$(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c give_keymap_back)"
assert_eq "the keyboard could not be switched: says so first" "[good1] 1" "$(NO_KEYS=1 _phrase zfs good1 good1) $(grep -c 'could not be switched' "${T}/said")"
assert_eq "a zfsboot that asks in another way: it asks, and somebody has to know what it takes" "not asked 1" "$(OTHER_ZFSBOOT=1 _phrase zfs a a) $(grep -c 'asks for the passphrase by itself' "${T}/said")"
assert_eq "…with the keyboard of the loader as well, and back after it" "us.kbd typed de.kbd 1" "$(OTHER_ZFSBOOT=1 _phrase zfs a a >/dev/null; paste -sd' ' "${T}/maps") $(sed -n '/^bsdinstall_run()/,/^}/p' "${LIB_DIR}/bsdinstall.sh" | grep -c give_keymap_back)"
assert_eq "…UFS has nothing to do with it" "[good1]" "$(OTHER_ZFSBOOT=1 _phrase ufs good1 good1)"
assert_eq "letters the loader has no keys for: asked again" "[good1]" "$(_phrase zfs zażółć good1 good1)"
assert_eq "longer than the loader reads" "[good1]" "$(_phrase zfs "$(printf 'x%.0s' {1..101})" good1 good1)"
assert_eq "one that echo would take for an option" "[good1]" "$(_phrase zfs -n good1 good1)"
assert_eq "nobody can type it: stops before the disk is touched, with ZFS as well" "stops" "$(NO_TTY=1 _phrase zfs a a)"

echo "=== Presets ==="
_preset() { ( HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$r' USER_PASSWORD_HASH='$6$a$u'; answers=("$@"); echo 0 > "${T}/n"; : > "${T}/said"; dialog_yesno() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; return "${answers[n]}"; }
    dialog_inputbox() { echo "${TO:-${T}/preset.conf}"; }; dialog_msgbox() { echo "$1" >> "${T}/said"; }; rm -f "${T}/preset.conf"; screen_preset_save >/dev/null 2>&1; echo "$(grep -c PASSWORD_HASH "${T}/preset.conf" 2>/dev/null) $(cat "${T}/said")" ); }
assert_eq "without the passwords unless somebody wants them in" "0 Preset Saved / 2 Preset Saved" "$(_preset 0 1) / $(_preset 0 0)"
assert_eq "it cannot be written: says so" " Preset NOT Saved" "$(TO=/proc/no/such.conf _preset 0 1)"
printf "USERNAME='jan'\nROOT_PASSWORD_HASH='\$6\$a\$r'\nUSER_PASSWORD_HASH='\$6\$a\$u'\n" > "${T}/one.conf"; printf "USERNAME='ola'\n" > "${T}/two.conf"
assert_eq "the second preset does not get the passwords of the first" "ola||" "$( ( preset_import "${T}/one.conf"; preset_import "${T}/two.conf" ) >/dev/null 2>&1; ( preset_import "${T}/one.conf" >/dev/null 2>&1; preset_import "${T}/two.conf" >/dev/null 2>&1; echo "${USERNAME}|${ROOT_PASSWORD_HASH:-}|${USER_PASSWORD_HASH:-}" ))"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
