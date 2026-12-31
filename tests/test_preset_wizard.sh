#!/usr/bin/env bash
# tests/test_preset_wizard.sh — kreator po wczytaniu presetu (freebsd#29, #30).
#
# Usterki widoczne dopiero przy klawiaturze. Ekrany i run_wizard są prawdziwe;
# zaślepione są tylko okna dialogowe i polecenia dyskowe. Wzorzec: void#35.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _FREEBSD_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"
export NON_INTERACTIVE=1
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT
export LOG_FILE="${TEST_TMPDIR}/test.log"
export SKIPPED_LOG="${TEST_TMPDIR}/skipped.log"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export TMPDIR="${TEST_TMPDIR}"
export DRY_RUN=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/preset.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/preset_save.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"; (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"; (( FAIL++ )) || true
    fi
}

# ---------------------------------------------------------------------------
echo "=== Przeskok presetu: ekran haseł, gdy brakuje konta ==="

# _walk <"ekran=kod"...> — prawdziwy run_wizard na atrapach ekranów z listy
# z install.sh. Wypisuje ekrany odwiedzone po wyborze dysku.
_walk() {
    (
        local -a order
        read -ra order <<< "$(sed -n '/register_wizard_screens \\/,/screen_summary/p' \
            "${SCRIPT_DIR}/install.sh" | tr -d '\\' | tr '\n' ' ' | sed 's/register_wizard_screens//')"
        declare -A RC=()
        local pair s
        for pair in "$@"; do RC["${pair%=*}"]="${pair#*=}"; done
        _visit() {
            VISITED+=("${1#screen_}")
            # Kod jednorazowy: drugi raz ten sam ekran idzie dalej.
            local rc="${RC[$1]:-0}"
            RC["$1"]=0
            return "${rc}"
        }
        VISITED=()
        for s in "${order[@]}"; do eval "${s}() { _visit ${s}; }"; done
        register_wizard_screens "${order[@]}"
        run_wizard >/dev/null 2>&1
        local out="${VISITED[*]}"
        echo "${out#*disk_select}"
    )
}

export _PRESET_SKIP_TO_USER=1
export USERNAME="maciej" ROOT_PASSWORD_HASH='$6$a$b' USER_PASSWORD_HASH='$6$c$d'
assert_eq "komplet w presecie: prosto na podsumowanie" " summary" "$(_walk)"

for _missing in USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH; do
    assert_eq "brak ${_missing}: konto, potem podsumowanie" " user_config summary" \
        "$(unset "${_missing}"; _walk)"
done

assert_eq "Wstecz z ekranu konta: dalej już przegląd, bez przeskoku" \
    " user_config pkg_branch_config user_config extra_packages preset_save summary" \
    "$(unset USERNAME; _walk screen_user_config=1)"

# Droga wstecz nie może zależeć od Esc na ekranie zapisu presetu: whiptail go
# nie obsługuje, a "No" prowadziło z powrotem na te same błędy.
assert_eq "Wstecz z podsumowania omija zapis presetu" \
    " summary extra_packages preset_save summary" "$(_walk screen_summary=1)"

dialog_menu() { echo "skip"; }
_PRESET_SKIP_TO_USER=1
screen_preset_load >/dev/null 2>&1 || true
assert_eq "nowa konfiguracja kasuje wcześniejszą zgodę na przeskok" "0" "${_PRESET_SKIP_TO_USER:-0}"
unset -f dialog_menu
unset _PRESET_SKIP_TO_USER

# ---------------------------------------------------------------------------
echo "=== Zapis presetu: Esc cofa, No idzie dalej ==="

dialog_msgbox() { :; }
preset_export() { EXPORTED+=("[$1]"); }

# _save <kod dialog_yesno> <kod inputbox> <ścieżka> — kod ekranu i zapisane pliki
_save() {
    local yn="$1" in_rc="$2" path="$3" rc=0
    EXPORTED=()
    dialog_yesno() { return "${yn}"; }
    dialog_inputbox() { [[ "${in_rc}" -eq 0 ]] || return "${in_rc}"; echo "${path}"; }
    screen_preset_save >/dev/null 2>&1 || rc=$?
    echo "${rc}:${EXPORTED[*]:-}"
}
assert_eq "No: dalej, bez zapisu"            "${TUI_NEXT}:"          "$(_save 1 0 /x)"
assert_eq "Esc w gumie (128): wstecz"        "${TUI_BACK}:"          "$(_save 128 0 /x)"
assert_eq "Esc w dialogu (255): wstecz"      "${TUI_BACK}:"          "$(_save 255 0 /x)"
assert_eq "Esc w polu ścieżki: wstecz"       "${TUI_BACK}:"          "$(_save 0 1 /x)"
assert_eq "pusta ścieżka: dalej, bez zapisu" "${TUI_NEXT}:"          "$(_save 0 0 "")"
assert_eq "Yes i ścieżka: zapis i dalej"     "${TUI_NEXT}:[/x.conf]" "$(_save 0 0 /x.conf)"

# ---------------------------------------------------------------------------
echo "=== Zaznaczenia gum z przecinkiem w opisie ==="

# Dołączony gum jest dla FreeBSD i nie ruszy na maszynie z testem, więc
# sprawdzany jest argument --selected. Że gum dzieli go po przecinkach, a \,
# zostawia w całości, potwierdza prawdziwy gum w testach voida.
_selected_arg() {
    (
        mkdir -p "${TEST_TMPDIR}/fakegum"
        cat > "${TEST_TMPDIR}/fakegum/gum" <<'GUM'
#!/usr/bin/env bash
[[ "$1" == "choose" ]] || exit 0
while [[ $# -gt 0 ]]; do [[ "$1" == "--selected" ]] && echo "$2" > "${SELECTED_OUT}"; shift; done
cat > /dev/null
GUM
        chmod +x "${TEST_TMPDIR}/fakegum/gum"
        export SELECTED_OUT="${TEST_TMPDIR}/selected" PATH="${TEST_TMPDIR}/fakegum:${PATH}"
        source "${LIB_DIR}/dialog.sh"
        DIALOG_CMD=gum
        # Okna piszą na /dev/tty, którego w teście może nie być.
        eval "$(declare -f "$1" | sed 's|/dev/tty|/dev/null|g')"
        _gum_drain_tty() { :; }
        "$@" >/dev/null 2>&1
        cat "${SELECTED_OUT}"
    )
}
assert_eq "checklist: przecinek poprzedzony ukośnikiem" 'a — Pakiet (x\, y),b — Drugi' \
    "$(_selected_arg dialog_checklist T a "Pakiet (x, y)" on b "Drugi" on)"
assert_eq "radiolist: przecinek poprzedzony ukośnikiem" 'a — Opcja (x\, y)' \
    "$(_selected_arg dialog_radiolist T a "Opcja (x, y)" on b "Druga" off)"

# ---------------------------------------------------------------------------
echo "=== Backend okien: kontrola zależności pyta o to samo co wybór (#30) ==="

# _deps <narzędzia TUI...> — check_dependencies z PATH-em złożonym z zaślepek.
# Bez archiwum w DATA_DIR to system bez dołączonego gumu.
_deps() {
    (
        local bin="${TEST_TMPDIR}/deps" t
        rm -rf "${bin}"; mkdir -p "${bin}"
        for t in bash bsdinstall gpart zpool kenv pciconf sysctl mount umount chroot pkg fetch "$@"; do
            printf '#!/bin/sh\n' > "${bin}/${t}"
        done
        # chmod przed dowiązaniami: idzie za nimi, więc ruszyłby prawdziwe /usr/bin.
        chmod +x "${bin}/"*
        for t in date tee tar gzip mktemp rm; do ln -s "$(command -v "${t}")" "${bin}/${t}"; done
        DATA_DIR="${TEST_TMPDIR}/archive"
        PATH="${bin}"; hash -r
        check_dependencies >/dev/null 2>&1 && echo ok || echo brak
    )
}
assert_eq "samo bsddialog nie wystarcza"        "brak" "$(_deps bsddialog)"
assert_eq "dialog wystarcza"                    "ok"   "$(_deps dialog)"
_in="gum_${GUM_VERSION}_Freebsd_x86_64"; mkdir -p "${TEST_TMPDIR}/pack/${_in}" "${TEST_TMPDIR}/archive"
printf '#!/bin/sh\n' > "${TEST_TMPDIR}/pack/${_in}/gum"; chmod +x "${TEST_TMPDIR}/pack/${_in}/gum"
tar czf "${TEST_TMPDIR}/archive/gum.tar.gz" -C "${TEST_TMPDIR}/pack" "${_in}"
assert_eq "dołączony gum obok bsddialog wystarcza" "ok" "$(_deps bsddialog)"

# ---------------------------------------------------------------------------
echo "=== Przykładowy preset (#29) ==="

# _example — błędy walidacji po wczytaniu presetu i podaniu dysku i konta
_example() {
    (
        local v; for v in "${CONFIG_VARS[@]}"; do unset "${v}"; done
        config_load "${SCRIPT_DIR}/presets/example.conf" 2>&1 | grep -i 'unknown' || true
        config_load "${SCRIPT_DIR}/presets/example.conf" >/dev/null 2>&1
        TARGET_DISK=nda0 USERNAME=maciej ROOT_PASSWORD_HASH=x USER_PASSWORD_HASH=y
        validate_config 2>/dev/null || true
    )
}
assert_eq "wszystkie zmienne znane, po podaniu dysku i konta przechodzi walidację" "" "$(_example)"
assert_eq "nagłówek mówi o FreeBSD, nie o Voidzie" "0" \
    "$(grep -ci 'void' "${SCRIPT_DIR}/presets/example.conf" || true)"

echo "=== A preset of an older version, with an option that is gone ==="
# _old_preset <line...> — loaded from a file: code of the screen, the keymap and the windows
_old_preset() {
    (
        W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT; printf '%s\n' "KEYMAP='de.kbd'" "$@" > "${W}/old.conf"; : > "${W}/windows"
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${W}/old.conf"; }; dialog_yesno() { return 1; }
        dialog_msgbox() { local t="${2##*\\n\\n}"; echo "$1:${t//\\n/,}" >> "${W}/windows"; }
        KEYMAP=us rc=0 NON_INTERACTIVE="${UNATTENDED:-0}"; screen_preset_load >/dev/null 2>&1 || rc=$?; echo "${rc} ${KEYMAP} $(paste -sd'|' "${W}/windows")"
    )
}
assert_eq "it loads, and a window says what was left out" "0 de.kbd Not in This Installer:  ENABLE_NOCTALIA,  NOCTALIA_COMPOSITOR" \
    "$(_old_preset "ENABLE_NOCTALIA='yes'" "NOCTALIA_COMPOSITOR='niri'")"
assert_eq "with nobody at the keyboard no window stops it" "0 de.kbd " "$(UNATTENDED=1 _old_preset "ENABLE_NOCTALIA='yes'")"
assert_eq "what belongs to an option that was off is not either (every old config had this)" "0 de.kbd " "$(_old_preset "ENABLE_NOCTALIA='no'" "NOCTALIA_COMPOSITOR='niri'")"
assert_eq "an option that was off is not worth a window" "0 de.kbd " "$(_old_preset "ENABLE_NOCTALIA='no'" "NOCTALIA_COMPOSITOR=''" 'OLD_ONE=""' "OLD_TOO='no'   # off")"
assert_eq "the window is there for --install and --resume as well" "config_load say_dropped_options resume_interrupted say_dropped_options" "$(
    for mode in install resume; do sed -n "/^        ${mode})\$/,/;;/p" "${SCRIPT_DIR}/install.sh" | grep -oE '^ *(resume_interrupted|config_load|say_dropped_options)'; done | tr -d ' ' | paste -sd' ' -)"
assert_eq "no trace of Noctalia in the installer" "" "$(grep -rli noctalia "${SCRIPT_DIR}"/{install.sh,lib,tui,data,presets,hooks} || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
