#!/usr/bin/env bash
# tests/test_loader_conf.sh — Test chroot_loader_conf_set() and guard the whole
# "sysrc with a dotted name" class of bugs.
#
# sysrc(8) validates the variable name as a shell identifier and rejects dots
# ("name contains characters not allowed in shell"), even though dotted knobs are
# what loader.conf is made of — that aborted the bsdinstall and laptop phases on
# real hardware. Dotted knobs must therefore go through chroot_loader_conf_set
# (or the generated _loader_set in the setup script), never sysrc.
#
# The functional part runs the REAL helper with chroot_sh mocked to execute the
# script locally against a temp file, so the grep/printf/mv logic is exercised
# for real instead of being asserted as a string.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _FREEBSD_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/freebsd-test-loader-conf.log"
export DRY_RUN=0
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/chroot.sh"
source "${LIB_DIR}/bsdinstall.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

# `mktemp -t PREFIX` is the BSD spelling; GNU mktemp wants a template with
# trailing X's and aborts ("too few X's in template"), so the suite could not
# run on the Linux box these installers are developed on. An explicit template
# path behaves identically on both.
TESTCONF="$(mktemp "${TMPDIR:-/tmp}/loaderconf.XXXXXX")"
trap 'rm -f "${TESTCONF}" "${TESTCONF}.new"' EXIT

# Mock: run the helper's script locally, with the target path swapped for a temp
# file. Everything else (quoting, dot escaping, rewrite-in-place) stays real.
chroot_sh() {
    local script="${1//\/boot\/loader.conf/${TESTCONF}}"
    /bin/sh -c "${script}"
}

echo "=== Test: chroot_loader_conf_set writes dotted knobs ==="

: > "${TESTCONF}"
chroot_loader_conf_set "vfs.zfs.arc_max" "5614422698" >/dev/null 2>&1
assert_eq "dotted knob written with quoted value" \
    'vfs.zfs.arc_max="5614422698"' "$(cat "${TESTCONF}")"

echo ""
echo "=== Test: idempotent rewrite (no duplicates, new value wins) ==="

chroot_loader_conf_set "vfs.zfs.arc_max" "42" >/dev/null 2>&1
assert_eq "still exactly one arc_max line" "1" \
    "$(grep -c '^vfs\.zfs\.arc_max=' "${TESTCONF}" || true)"
assert_eq "value replaced, not appended" 'vfs.zfs.arc_max="42"' "$(cat "${TESTCONF}")"

echo ""
echo "=== Test: a full disk does not cost the other lines ==="

# geom_eli_load is in there as well: without it an encrypted system does not start
{ echo 'geom_eli_load="YES"'; for _n in {1..60}; do echo "knob.number_${_n}=\"value\""; done; } > "${TESTCONF}"
_before=$(cat "${TESTCONF}")
( trap '' XFSZ; ulimit -f 1; chroot_loader_conf_set "hw.psm.synaptics_support" "1" ) >/dev/null 2>&1 || true
assert_eq "there is no room for the new one: the old one stays as it was" "${_before}" "$(cat "${TESTCONF}")"
# As it is in the generated script, with its own "set -e"
{ echo 'set -e'; FS_PROFILE=zfs _emit_setup_script 2>/dev/null | sed -n '/^_loader_set() {/,/^}/p' | sed "s|/boot/loader.conf|${TESTCONF}|"; echo '_loader_set vfs.zfs.arc_max 5'; } > "${TESTCONF}.sh"
( trap '' XFSZ; ulimit -f 1; sh "${TESTCONF}.sh" ) >/dev/null 2>&1 && _rc=0 || _rc=$?
assert_eq "…the same in the script bsdinstall runs, which stops there" "${_before} 1" "$(cat "${TESTCONF}") ${_rc}"
sh "${TESTCONF}.sh"; assert_eq "…and with room adds it" "1 62" "$(grep -c '^vfs.zfs.arc_max="5"$' "${TESTCONF}") $(wc -l < "${TESTCONF}" | tr -d ' ')"
sed '/^vfs.zfs.arc_max/d' "${TESTCONF}" > "${TESTCONF}.new"; mv "${TESTCONF}.new" "${TESTCONF}"; rm -f "${TESTCONF}.sh"
# _broken <what grep does> <what runs it>
_broken() { local d; d=$(mktemp -d); printf '#!/bin/sh\n%s\n' "$1" > "${d}/grep"; chmod +x "${d}/grep"; ( PATH="${d}:${PATH}"; eval "$2" ) >/dev/null 2>&1 || true; rm -rf "${d}"; }
{ echo 'set -e'; FS_PROFILE=zfs _emit_setup_script 2>/dev/null | sed -n '/^_loader_set() {/,/^}/p' | sed "s|/boot/loader.conf|${TESTCONF}|"; echo '_loader_set vfs.zfs.arc_max 5'; } > "${TESTCONF}.sh"
for _how in 'chroot_loader_conf_set hw.x.y 1' 'sh "${TESTCONF}.sh"'; do
    _broken 'exit 2' "${_how}"
    assert_eq "it cannot be read (${_how%% *}): stays as it was" "${_before}" "$(cat "${TESTCONF}")"
    _broken 'case "$1" in -vc) exec /usr/bin/env -i PATH=/usr/bin:/bin grep "$@" ;; *) head -n 5 "$3"; exit 2 ;; esac' "${_how}"
    assert_eq "only a part of it fits (${_how%% *}): stays as it was" "${_before}" "$(cat "${TESTCONF}")"
done
rm -f "${TESTCONF}.sh"
chroot_loader_conf_set "hw.psm.synaptics_support" "1" >/dev/null 2>&1
assert_eq "with room it is added" "62 1" "$(wc -l < "${TESTCONF}" | tr -d ' ') $(grep -c '^geom_eli_load' "${TESTCONF}")"
: > "${TESTCONF}"; chroot_loader_conf_set "vfs.zfs.arc_max" "42" >/dev/null 2>&1

echo ""
echo "=== Test: dots are escaped, not treated as regex wildcards ==="

# A pre-existing line that differs from the knob ONLY where the dots are: with an
# unescaped '.' in the grep pattern this line would be silently deleted.
printf 'vfsXzfsXarc_max="999"\nzfs_load="YES"\n' > "${TESTCONF}"
chroot_loader_conf_set "vfs.zfs.arc_max" "1" >/dev/null 2>&1
assert_eq "lookalike line survives" "1" \
    "$(grep -c '^vfsXzfsXarc_max=' "${TESTCONF}" || true)"
assert_eq "unrelated knob survives" "1" "$(grep -c '^zfs_load=' "${TESTCONF}" || true)"
assert_eq "new knob appended" "1" \
    "$(grep -c '^vfs\.zfs\.arc_max="1"$' "${TESTCONF}" || true)"

echo ""
echo "=== Test: empty name is a no-op ==="

cp "${TESTCONF}" "${TESTCONF}.before"
chroot_loader_conf_set "" "1" >/dev/null 2>&1
assert_eq "file untouched for empty name" "true" \
    "$(cmp -s "${TESTCONF}" "${TESTCONF}.before" && echo true || echo false)"
rm -f "${TESTCONF}.before"

echo ""
echo "=== Test: no lib/ module calls sysrc with a dotted variable name ==="

# Anchored on the NAME right before '=', so `sysrc -f /boot/loader.conf zfs_load=YES`
# (dot in the PATH, undotted name) is correctly not a match.
offenders="$(grep -rnE 'sysrc[^=]*[[:space:]][A-Za-z_][A-Za-z0-9_]*\.[A-Za-z0-9_.]*=' \
    "${LIB_DIR}" 2>/dev/null | grep -v '^\s*#' || true)"
assert_eq "no dotted sysrc in lib/" "" "${offenders}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ "${FAIL}" -eq 0 ]] || exit 1
