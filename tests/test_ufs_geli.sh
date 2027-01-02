#!/usr/bin/env bash
# tests/test_ufs_geli.sh — UFS on an encrypted disk
#
# The wizard asked for it and the summary promised it, and the disk was not encrypted. The
# step that makes the partitions is ours here; it is run by the sh of this machine, with
# the commands that change disks replaced.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp" "${T}/bin" "${T}/etc" "${T}/boot"; export TMPDIR="${T}/tmp"

export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
export INSTALLER_PID_FILE="${T}/installer.pid" CALLS="${T}/calls"
unset ZFS_POOL_NAME
for _m in constants logging utils dialog config resume hardware bsdinstall chroot; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

# --- The commands of FreeBSD --------------------------------------------------
cat > "${T}/bin/gpart" <<'SH'
#!/bin/sh
echo "gpart $*" >> "${CALLS}"
case "$*" in *"${GPART_FAILS:-nothing}"*) exit 1 ;; esac
if [ "$1" = show ]; then printf '=>  40  99  da0  GPT\n  40  1024    1  freebsd-boot  (512K)\n'; fi
if [ "$1" = modify ]; then mkdir -p "${OWN_DEV}/gpt"; : > "${OWN_DEV}/gpt/$5"; fi
if [ "$1" = add ]; then n=$(( $(cat "${CALLS}.n" 2>/dev/null || echo 0) + 1 )); echo $n > "${CALLS}.n"; for d; do :; done; echo "${d}p${n} added"; fi
SH
cat > "${T}/bin/geli" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in -J|-j) echo "passphrase: $(cat "$2")" >> "${CALLS}"; a="$a $1 FILE"; shift 2 ;; *) a="$a $1"; shift ;; esac; done
echo "geli$a" >> "${CALLS}"; [ -z "${GELI_FAILS:-}" ]
SH
printf '#!/bin/sh\necho "tunefs $*" >> "${CALLS}"; case "$3" in *.eli) ;; *) [ -z "${WANT_ELI:-}" ] || exit 1 ;; esac; mkdir -p "${OWN_DEV}/ufs"; : > "${OWN_DEV}/ufs/$2"\n' > "${T}/bin/tunefs"
for _c in newfs newfs_msdos bsdinstall; do printf '#!/bin/sh\necho "%s $*" >> "${CALLS}"\n' "${_c}" > "${T}/bin/${_c}"; done
# As scriptedpart does it: the table of file systems is its result
cat >> "${T}/bin/bsdinstall" <<'SH'
if [ "$1" = scriptedpart ]; then printf '/dev/da0p1\t/boot/efi\tmsdosfs\trw\t2\t2\n/dev/da0p2\tnone\tswap\tsw\t0\t0\n/dev/da0p3\t/\tufs\trw\t1\t1\n' >> "${PATH_FSTAB}"; fi
SH
chmod +x "${T}/bin/"*

# _script <settings> — what bsdinstall is given, run up to the end of the partitions
_script() {
    ( : > "${CALLS}"; rm -f "${CALLS}.n" "${T:?}/etc/"* "${T:?}/boot/"*
      FS_PROFILE=ufs TARGET_DISK=da0 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b' SWAP_TYPE=partition SWAP_SIZE_MIB=2048 BOOT_TYPE=UEFI GELI_ROOT=1 SWAP_ENCRYPTION=0
      eval "$1"; BSDINSTALL_SCRIPT="${T}/script"; _GELI_PASSFILE="${T}/pass"; printf 'Tajne haslo' > "${T}/pass"
      bsdinstall_generate_script >/dev/null 2>&1
      sed '/^#!\/bin\/sh/,$d; s|^OWN_DEV=/dev \(.*\) OWN_ID=[0-9a-f]* |OWN_DEV=${OWN_DEV} \1 OWN_ID=ID |' "${T}/script" | sed "s|OWN_DEV=[$]{OWN_DEV}|OWN_DEV=${T}/devs|" > "${T}/preamble"
      rm -rf "${T}/devs"; mkdir "${T}/devs"
      PATH="${T}/bin:${PATH}" OWN_DEV="${T}/devs" PATH_FSTAB="${T}/etc/fstab" BSDINSTALL_TMPETC="${T}/etc" BSDINSTALL_TMPBOOT="${T}/boot" \
        sh -c 'set -e; . "$1"; : > "$PATH_FSTAB"; bsdinstall scriptedpart "$PARTITIONS"; bsdinstall mount; echo done' _ "${T}/preamble" 2>"${T}/err" || echo stopped )
}
_calls() { grep -E "$1" "${CALLS}" | paste -sd'|' -; }

echo "=== The encrypted layout ==="
assert_eq "the script goes on after our step" "done" "$(_script :)"
assert_eq "partitions" "gpart create -s gpt da0|gpart add -t efi -s 260M -a 1m da0|gpart add -t freebsd-swap -s 2g -a 1m da0|gpart add -t freebsd-ufs -a 1m da0" "$(_calls '^gpart [^m]')"
assert_eq "encrypted before there is a file system, with the flag for the loader" "geli init -b -g -e AES-XTS -l 256 -s 4096 -B none -J FILE /dev/da0p3|geli attach -j FILE /dev/da0p3|newfs -U -j /dev/da0p3.eli" "$(_calls '^(geli|newfs) ')"
assert_eq "a label for the file system inside, before it is mounted" "tunefs -L rootID /dev/da0p3.eli" "$(_calls '^tunefs')"
assert_eq "…and for the two partitions, each its own" "gpart modify -i 1 -l efiboot-ID da0|gpart modify -i 2 -l swap-ID da0" "$(_calls '^gpart modify' | tr '|' '\n' | sort | paste -sd'|' -)"
assert_eq "with the passphrase that was typed" "passphrase: Tajne haslo|passphrase: Tajne haslo" "$(_calls '^passphrase')"
assert_eq "the passphrase itself is not in the script" "0" "$(grep -c 'Tajne' "${T}/script")"
# bsdinstall unmounts from the end of the table: with / behind /boot/efi that failed, and with
# it the whole installation, right at its end
assert_eq "the root first; by names of their own, the swap encrypted" "/dev/ufs/rootID / ufs|/dev/gpt/efiboot-ID /boot/efi msdosfs|/dev/gpt/swap-ID.eli none swap" "$(awk '{ print $1, $2, $3 }' "${T}/etc/fstab" | paste -sd'|' -)"
assert_eq "the kernel can open it" 'aesni_load="YES"|geom_eli_load="YES"' "$(cat "${T}/boot/loader.conf."* | sort | paste -sd'|' -)"
assert_eq "bsdinstall makes no partitions of its own, everything else is its job" "bsdinstall mount" "$(_calls '^bsdinstall')"
_script 'BOOT_TYPE=BIOS' >/dev/null
assert_eq "without UEFI: the boot code that can ask for the passphrase" "gpart add -t freebsd-boot -s 512k da0|gpart bootcode -b /boot/pmbr -p /boot/gptboot -i 1 da0" "$(_calls 'boot')"
assert_eq "auto: what this machine starts with" "1 0 / 0 1" "$(_script 'BOOT_TYPE=auto; sysctl() { echo BIOS; }' >/dev/null; echo "$(_calls 'add' | grep -c freebsd-boot) $(_calls 'add' | grep -c 'efi')") / $(_script 'BOOT_TYPE=auto; sysctl() { echo UEFI; }' >/dev/null; echo "$(_calls 'add' | grep -c freebsd-boot) $(_calls 'add' | grep -c 'efi')")"
_script 'GELI_ROOT=0; BOOT_TYPE=auto; sysctl() { echo BIOS; }' >/dev/null
assert_eq "…without encryption as well" "bsdinstall scriptedpart da0 GPT { 512k freebsd-boot, 2g freebsd-swap, auto freebsd-ufs / }|bsdinstall mount" "$(_calls '^bsdinstall')"
_script 'SWAP_TYPE=none' >/dev/null
assert_eq "no swap wanted" "2" "$(wc -l < "${T}/etc/fstab" | tr -d ' ')"
assert_eq "geli fails: nothing goes on, there is no file system without it" "stopped 0" "$(GELI_FAILS=1 _script 'export GELI_FAILS=1') $(_calls '^newfs ' | grep -c .)"

assert_eq "no room for the partition: stops there" "stopped 0" "$(_script 'export GPART_FAILS=freebsd-ufs') $(_calls '^geli ' | grep -c .)"

assert_eq "the disk as gpart knows it, also when it is written with /dev/" "gpart create -s gpt da0" "$(_script 'TARGET_DISK=/dev/da0' >/dev/null; _calls '^gpart create')"

echo "=== Not encrypted ==="
assert_eq "as before, by bsdinstall itself" "done bsdinstall scriptedpart da0 GPT { 260M efi, 2g freebsd-swap, auto freebsd-ufs / }|bsdinstall mount" "$(_script 'GELI_ROOT=0') $(_calls '^bsdinstall')"
assert_eq "…and no geli" "" "$(_calls '^(geli|gpart [^m])')"
_script 'GELI_ROOT=0; SWAP_ENCRYPTION=1' >/dev/null
assert_eq "encrypted swap alone, that was only promised as well" "/dev/gpt/swap-ID.eli" "$(awk '$3 == "swap" { print $1 }' "${T}/etc/fstab")"
assert_eq "…the root is not" "/dev/ufs/rootID" "$(awk '$2 == "/" { print $1 }' "${T}/etc/fstab")"

echo "=== The passphrase ==="
# _asked <answers>... — what ends up in the file, before the disk is touched
_asked() {
    ( FS_PROFILE=ufs TARGET_DISK=da0 GELI_ROOT=1 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b'; echo 0 > "${T}/n"; answers=("$@")
      dialog_passwordbox() { local n; n=$(cat "${T}/n"); echo $(( n + 1 )) > "${T}/n"; if [[ ${n} -ge ${#answers[@]} || "${answers[n]}" == ESC ]]; then return 1; fi; echo "${answers[n]}"; }
      dialog_msgbox() { :; }; _has_terminal() { [[ -z "${NO_TTY:-}" ]]; }; bsdinstall_wipe_target() { echo "wiped" ; }; _choose_pool_name() { :; }
      bsdinstall() { echo "$(cat "${_GELI_PASSFILE}") $(command ls -l "${_GELI_PASSFILE}" | cut -c1-10)" > "${T}/given"; echo "${_GELI_PASSFILE}" > "${T}/name"; }
      bsdinstall_run 2>/dev/null; cat "${T}/given"; if [[ -e "$(cat "${T}/name")" ]]; then echo "file left"; fi ) || echo stops
}
assert_eq "typed twice, for root only, and deleted" "wiped Tajne haslo -rw-------" "$(_asked 'Tajne haslo' 'Tajne haslo' | paste -sd' ' -)"
assert_eq "a slip: asked again" "wiped dobre1 -rw-------" "$(_asked zle dobre1 dobre1 dobre1 | paste -sd' ' -)"
assert_eq "empty is none" "wiped dobre1 -rw-------" "$(_asked '' dobre1 dobre1 | paste -sd' ' -)"
assert_eq "letters the loader has no keys for" "wiped dobre1 -rw-------" "$(_asked 'zażółć' dobre1 dobre1 | paste -sd' ' -)"
assert_eq "Esc: the disk is left as it is" "stops" "$(_asked ESC)"
assert_eq "a Tab from the clipboard cannot be typed at the loader" "wiped dobre1 -rw-------" "$(_asked $'a\tb' dobre1 dobre1 | paste -sd' ' -)"
assert_eq "nobody can type it: stops at once, the disk is left as it is" "stops 0" "$(NO_TTY=1 _asked dobre1 dobre1) $(cat "${T}/n")"
assert_eq "…and never without an end" "stops 5" "$(_asked '' '' '' '' '' '' '' '') $(cat "${T}/n")"
assert_eq "the exit trap deletes it as well" "1" "$(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c remove_geli_passfile)"

# The real dialog_passwordbox, with gum replaced
_typed() { ( DIALOG_CMD=gum; gum() { printf '%s\n' "$1x" >/dev/null; printf '%s\n' "${typed}"; }; typed="$1"; _gum_backtitle() { :; }; _gum_style_box() { :; }; _gum_drain_tty() { :; }; _gum_time_ms() { echo 0; }; stty() { :; }
    eval "$(declare -f dialog_passwordbox | sed 's|/dev/tty|/dev/null|g')"; dialog_passwordbox T x 2>/dev/null ); }
assert_eq "what is typed is what comes out" '-n|a\b%s|x y' "$(_typed -n)|$(_typed 'a\b%s')|$(_typed 'x y')"

echo "=== After bsdinstall, and with --resume ==="
# _root <part>.eli there?> <GELI_ROOT> [container on the disk] — what is mounted as the new system
_root() {
    ( set -Eeuo pipefail; shopt -s inherit_errexit; FS_PROFILE=ufs TARGET_DISK=da0 GELI_ROOT="$2" _KEEP_DISK=0 RESUME_ROOT_PART=""; : > "${CALLS}"; ELI_DIR="${T}/dev"; mkdir -p "${ELI_DIR}"; rm -f "${ELI_DIR:?}/"*; [[ -z "$1" ]] || touch "${ELI_DIR}/$1"
      gpart() { echo "40 100 da0p3 freebsd-ufs (13G)"; }; geli() { [[ "$1" == dump && -n "${container}" ]]; }; container="${3:-}"; if [[ -n "${ANSWER:-}" ]]; then NON_INTERACTIVE=0; dialog_yesno() { return "${ANSWER}"; }; fi; mount() { if [[ "$*" != -p ]]; then echo "mount $*" >> "${CALLS}"; fi; }
      bsdinstall_mount_target > "${T}/out" 2>&1 ) || grep -oE 'geli attach da0p3' "${T}/out" | head -1
    grep -oE '^mount /dev/da0p3[^ ]*' "${CALLS}"
}
assert_eq "still open after bsdinstall: that one is mounted" "mount /dev/da0p3.eli" "$(_root da0p3.eli 1)"
assert_eq "closed: says what to do, mounts nothing" "geli attach da0p3" "$(_root '' 1 container)"
# An older version saved the wish and made the disk in the clear; or the wish is newer
assert_eq "wanted encrypted, and it is not: nobody to ask, stops" " NOT encrypted" "$(_root '' 1) $(grep -o 'NOT encrypted' "${T}/out")"
assert_eq "…somebody says to go on without" "mount /dev/da0p3" "$(ANSWER=0 _root '' 1)"
assert_eq "…or does not" "" "$(ANSWER=1 _root '' 1)"
assert_eq "not encrypted" "mount /dev/da0p3" "$(_root '' 0)"
assert_eq "an open one on the disk that is to be erased is closed, and its label cleared: the loader would ask for the old passphrase" "geli detach -f /dev/da0p3.eli|geli clear /dev/da0p3|geli clear /dev/da0" "$( ( TARGET_DISK=da0; : > "${CALLS}"; PATH="${T}/bin:${PATH}"; ELI_DIR="${T}/dev"; touch "${T}/dev/da0p3.eli"; zpool() { :; }; swapoff() { :; }; umount() { :; }
    gpart() { if [[ "$1" == show ]]; then echo "40 100 da0p3 freebsd-ufs (13G)"; fi; }; bsdinstall_wipe_target >/dev/null 2>&1 ); _calls '^geli')"

# _look <open one, or nothing> — how --resume sees an encrypted UFS
_look() {
    ( ELI_DIR="${T}/dev"; rm -f "${ELI_DIR:?}/"*; [[ -z "$1" ]] || touch "${ELI_DIR}/$1"; gpart() { echo "40 100 da0p3 freebsd-ufs (13G)"; }; geli() { [[ "$1" == dump ]]; }; zpool() { :; }
      mount() { if [[ "$*" == -p ]]; then echo "${MOUNTED:-}"; fi; }; _probe_ufs() { echo -n "looks into $1 "; return 1; }; find_interrupted; echo "closed: $(closed_containers) mounted: $(_mounted_ufs)" )
}
assert_eq "closed: named" "looks into da0p3 closed: da0p3 mounted: " "$(_look '')"
assert_eq "open: that one is looked into" "looks into da0p3.eli closed:  mounted: " "$(_look da0p3.eli)"
assert_eq "open and mounted by somebody to look at it" "looks into da0p3.eli closed:  mounted: da0p3.eli at /media" "$(MOUNTED='/dev/da0p3.eli /media ufs ro 0 0' _look da0p3.eli)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
