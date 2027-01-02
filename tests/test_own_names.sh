#!/usr/bin/env bash
# tests/test_own_names.sh — Partitions with names that no other disk has
#
# Found on 31.12.2026 with the real bsdinstall 15.1. Next to a disk with FreeBSD, zfsboot
# formatted the boot partition of that one: it goes by the label efiboot0, which both have.
# And the swap was in the fstab as nda0p3; with one more disk in the machine that was a
# partition of somebody else, and it was written over.
#
# The step is run by the sh of this machine. Devices are files that say which partition
# they are, and a label belongs to whoever has it first, as in GEOM.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir "${T}/tmp" "${T}/bin"; export TMPDIR="${T}/tmp"
export _FREEBSD_INSTALLER=1 NON_INTERACTIVE=1 SCRIPT_DIR DRY_RUN=0
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/config.conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
export INSTALLER_PID_FILE="${T}/installer.pid" CALLS="${T}/calls" OWN_DEV="${T}/dev" ZFSBOOT_PROG="${T}/zfsboot"
unset ZFS_POOL_NAME
# shellcheck disable=SC1090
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

# The lines of the real zfsboot (15.1, 809-972) that let go of everything, those that name the
# partitions, and its fstab
cat > "${ZFSBOOT_PROG}" <<'SH'
#!/bin/sh
dialog_menu_layout() { echo asked >> "${CALLS}"; [ -z "${WRONG_LAYOUT:-}" ]; }
disk=$ZFSBOOT_DISKS index=0 align_small="-a 4k" align_big="-a 1m"
f_eval_catch() { "$@" || exit 1; }
f_show_err() { read -r key; }
f_dialog_input_password() { read -r pw_password; }
f_dialog_title() { :; }
msg_install=Install msg_zfs_configuration=ZFS
f_dialog_title "$msg_zfs_configuration"
while :; do
	case ">>> $msg_install" in
	">>> $msg_install")
		if [ -n "${TOO_SMALL:-}" ]; then
				f_show_err "%s is too small" "$disk"
				continue
		fi
		dialog_menu_layout || continue
		break # to success
		;;
	esac
done
	zpool list -Ho name | while read z_name; do
		f_eval_catch zpool export -f $z_name
	done
	geli status | tail -n +2 | while read g_name g_status g_component; do
		f_eval_catch geli detach -f $g_name
	done
			f_eval_catch gpart add \
			             "$align_small" efiboot$index efi 260M \
			             $disk || return $FAILURE
			# We'll configure the ESP in bootconfig
			efibootpart="/dev/gpt/efiboot$index"
			f_eval_catch newfs_msdos \
			             "$efibootpart"
			printf '%s\t/boot/efi\tmsdosfs\trw\t2\t2\n' "$efibootpart" >> "$PATH_FSTAB"
			f_eval_catch gpart add \
			             "$align_small" gptboot$index freebsd-boot 512k \
			             $disk
			swappart=p3
			f_eval_catch gpart add \
			             "$align_big" swap$index freebsd-swap \
			             2g $disk
			f_eval_catch gpart add \
					"$align_big" zfs$index freebsd-zfs - $disk
		if [ "$ZFSBOOT_GELI_ENCRYPTION" ]; then
			if ! msg_enter_new_password="$msg_geli_password" \
				f_dialog_input_password
			then
				exit 1
			fi
			echo "$pw_password" | geli init -bg -J - "$disk"p4
		fi
		printf '%s\tnone\tswap\tsw\t0\t0\n' "/dev/$disk$swappart${ZFSBOOT_SWAP_ENCRYPTION:+.eli}" >> "$PATH_FSTAB"
SH
cat > "${T}/bin/gpart" <<'SH'
#!/bin/sh
echo "gpart $*" >> "${CALLS}"
_label() { [ -e "${OWN_DEV}/gpt/$1" ] || echo "$2" > "${OWN_DEV}/gpt/$1"; }
case "$1" in
    add) for d; do :; done; n=1; while [ -e "${OWN_DEV}/${d}p$n" ]; do n=$((n + 1)); done; echo "${d}p$n" > "${OWN_DEV}/${d}p$n"; _label "$3" "${d}p$n" ;;
    # The new name is there once the partition has been opened and closed
    modify) echo "$5 ${6}p$3" > "${T_PENDING}" ;;
    show) printf '=>      40  41942960  da1  GPT  (20G)\n        40      1024    1  %s  (512K)\n      1064   2097152    2  freebsd-swap  (1.0G)\n' "$([ -n "${NO_BOOT_PART:-}" ] && echo efi || echo freebsd-boot)" | if [ -n "${BOTH:-}" ]; then sed 's/freebsd-swap/efi/'; else cat; fi ;;
    bootcode) [ -z "${BOOTCODE_FAILS:-}" ] || exit 1 ;;
esac
SH
printf '#!/bin/sh\ncase "$1" in list) echo tank ;; *) echo "zpool $*" >> "${CALLS}" ;; esac\n' > "${T}/bin/zpool"
printf '#!/bin/sh\ncase "$1" in status) printf "Name Status Components\\nda0p5.eli ACTIVE da0p5\\n" ;; init) echo "phrase [$(cat)]" >> "${CALLS}" ;; *) echo "geli $*" >> "${CALLS}" ;; esac\n' > "${T}/bin/geli"
printf '#!/bin/sh\necho "tunefs $*" >> "${CALLS}"; echo "$3" | sed "s|/dev/||" > "${OWN_DEV}/ufs/$2"\n' > "${T}/bin/tunefs"
printf '#!/bin/sh\nfor p; do :; done; { echo "formats $(cat "${OWN_DEV}/${p#/dev/}")"; echo "how $*"; } >> "${CALLS}"\n' > "${T}/bin/newfs_msdos"
printf '#!/bin/sh\nif [ -s "${T_PENDING}" ]; then read -r l p < "${T_PENDING}"; [ ! -s "${OWN_DEV}/$p" ] || exit 0; [ -e "${OWN_DEV}/gpt/$l" ] || echo "$p" > "${OWN_DEV}/gpt/$l"; echo "$p" > "${OWN_DEV}/$p"; : > "${T_PENDING}"; fi\n' > "${T}/bin/sleep"
cat > "${T}/bin/bsdinstall" <<'SH'
#!/bin/sh
echo "bsdinstall $1" >> "${CALLS}"
if [ "$1" = umount ]; then [ -z "${UMOUNT_FAILS:-}" ] && grep -q "[[:space:]]/" "${PATH_FSTAB}"; exit; fi      # umount -a with an empty list ends with 1
if [ "$1" = scriptedpart ]; then for n in 1 2 3; do echo "da1p$n" > "${OWN_DEV}/da1p$n"; done
    [ -n "${NO_ESP_LINE:-}" ] || printf '/dev/da1p1\t/boot/efi\tmsdosfs\trw\t2\t2\n' >> "${PATH_FSTAB}"
    printf '/dev/da1p2\tnone\tswap\tsw\t0\t0\n/dev/da1p3\t/\tufs\trw\t1\t1\n' >> "${PATH_FSTAB}"; fi
SH
chmod +x "${T}/bin/"*; export T_PENDING="${T}/pending"

# _run <settings> [labels that are there: <label> <partition>]... — the partitions of da1
_run() {
    ( : > "${CALLS}"; : > "${T_PENDING}"; rm -rf "${T:?}/dev" "${T:?}/etc" "${T:?}/boot"; mkdir -p "${T}/dev/gpt" "${T}/dev/ufs" "${T}/etc" "${T}/boot"
      TARGET_DISK=da1 HOSTNAME=box USERNAME=jan ROOT_PASSWORD_HASH='$6$a$b' SWAP_TYPE=partition SWAP_SIZE_MIB=2048 BOOT_TYPE=UEFI GELI_ROOT=0 SWAP_ENCRYPTION=0
      eval "$1"; shift
      while [[ $# -gt 0 ]]; do echo "$2" > "${T}/dev/gpt/$1"; shift 2; done
      BSDINSTALL_SCRIPT="${T}/script"; bsdinstall_generate_script >/dev/null 2>&1
      sed '/^#!\/bin\/sh/,$d; s/ OWN_ID=[0-9a-f]* / OWN_ID=ID /' "${T}/script" | sed "s|^OWN_DEV=/dev |OWN_DEV=${T}/dev |" > "${T}/preamble"
      PATH="${T}/bin:${PATH}" PATH_FSTAB="${T}/etc/fstab" BSDINSTALL_TMPBOOT="${T}/boot" \
        timeout 20 sh -c 'set -e; . "$1"; : > "$PATH_FSTAB"; if [ "$ZFSBOOT_DISKS" ]; then bsdinstall zfsboot; else bsdinstall scriptedpart "$PARTITIONS"; fi; bsdinstall mount; if [ "${UMOUNT:-}" ]; then bsdinstall umount; fi; echo done' _ "${T}/preamble" 2>"${T}/err" || echo stopped )
}
_fstab() { awk '{ print $1 }' "${T}/etc/fstab" | paste -sd' ' -; }
# _is <name in the fstab> — the partition behind it
_is() { local n="${1#/dev/}"; cat "${OWN_DEV}/${n%.eli}"; }

echo "=== ZFS next to another FreeBSD ==="
assert_eq "it goes on" "done" "$(_run FS_PROFILE=zfs efiboot0 da0p1 swap0 da0p3 zfs0 da0p4)"
assert_eq "the boot partition of the new disk is formatted, not that of the other" "formats da1p1" "$(grep formats "${CALLS}")"
assert_eq "no pool and no encrypted disk of the machine is taken away" "" "$(grep -E '^(zpool|geli)' "${CALLS}")"
assert_eq "the fstab names no disk" "/dev/gpt/efiboot0-ID /dev/gpt/swap-ID" "$(_fstab)"
assert_eq "…and means the new one" "da1p1 da1p3" "$(for _n in $(_fstab); do _is "${_n}"; done | paste -sd' ' -)"
assert_eq "every label has the number in it" "0" "$(grep '^gpart add' "${CALLS}" | grep -vc -- '-ID ')"
assert_eq "the copy of zfsboot is not left behind" "" "$(find "${T}/tmp" -name 'zfsboot*')"
assert_eq "…the one of the system is as it was" "0" "$(grep -c -- '-ID' "${ZFSBOOT_PROG}")"
assert_eq "the rest is up to bsdinstall" "bsdinstall mount" "$(grep '^bsdinstall' "${CALLS}" | paste -sd' ' -)"
assert_eq "zfsboot fails: it stops, and no copy is left either" "stopped" "$(sed -i.old 's|^disk=|exit 3; disk=|' "${ZFSBOOT_PROG}"; _run FS_PROFILE=zfs; mv "${ZFSBOOT_PROG}.old" "${ZFSBOOT_PROG}"; find "${T}/tmp" -name 'zfsboot*' | paste -sd' ' -)"
# It started over for ever, or waited for a key, also with nobody there
assert_eq "something is wrong with the layout: it ends" "stopped 1" "$(export WRONG_LAYOUT=1; _run FS_PROFILE=zfs) $(grep -c asked "${CALLS}")"
assert_eq "a message is printed, and nobody has to press a key" "da1 is too small stopped" "$(export TOO_SMALL=1; _run FS_PROFILE=zfs | sed 's/^zfsboot: //' | paste -sd' ' -)"
assert_eq "what is left in the environment does not count" "done /dev/gpt/efiboot-ID" "$(UFS_STEP='echo TAKEN' OWN_DEV=/nowhere _run FS_PROFILE=ufs | paste -sd' ' -) $(_fstab | cut -d' ' -f1)"
_run 'FS_PROFILE=zfs SWAP_ENCRYPTION=1' >/dev/null
assert_eq "encrypted swap" "/dev/gpt/efiboot0-ID /dev/gpt/swap-ID.eli" "$(_fstab)"
assert_eq "…the kernel can open it" "1" "$(cat "${T}/boot/loader.conf."* 2>/dev/null | grep -c geom_eli_load)"
printf ' two words ' > "${T}/pass"
assert_eq "the zfsboot of 15.1 takes our passphrase; one that asks in another way does not" "yes no" "$(zfsboot_takes_passphrase && echo yes) $(sed "s/f_dialog_input_password$/f_ask_secret/" "${ZFSBOOT_PROG}" > "${T}/other"; ZFSBOOT_PROG="${T}/other" zfsboot_takes_passphrase || echo no)"
assert_eq "…then the question is its own: ours has nothing to say" "done phrase [typed there]" "$(sed -i.old 's/^f_dialog_input_password() .*/f_dialog_input_password() { pw_password="typed there"; }/' "${ZFSBOOT_PROG}"; _run 'FS_PROFILE=zfs GELI_ROOT=1'; mv "${ZFSBOOT_PROG}.old" "${ZFSBOOT_PROG}") $(grep phrase "${CALLS}")"
# partedit writes it only on a medium that was started in BIOS mode: made on one with UEFI, that system did not start
_code() { grep bootcode "${CALLS}" | paste -sd'|' -; }
assert_eq "UFS for BIOS: with the boot code, whatever the medium was started with" "done gpart bootcode -b /boot/pmbr -p /boot/gptboot -i 1 da1" "$(_run 'FS_PROFILE=ufs BOOT_TYPE=BIOS') $(_code)"
assert_eq "…for both as well; for UEFI alone there is none" "done gpart bootcode -b /boot/pmbr -p /boot/gptboot -i 1 da1|done " "$(_run 'FS_PROFILE=ufs BOOT_TYPE=BIOS+UEFI') $(_code)|$(_run 'FS_PROFILE=ufs BOOT_TYPE=UEFI') $(_code)"
# The other way round: started in BIOS mode, partedit leaves the ESP out of the fstab, and bootconfig puts the loader only on one that is there
assert_eq "UFS for UEFI from a medium in BIOS mode: the ESP is in the fstab, so it gets the loader" "done formats da1p1 1" "$(NO_BOOT_PART=1 NO_ESP_LINE=1 _run 'FS_PROFILE=ufs BOOT_TYPE=UEFI') $(grep formats "${CALLS}") $(grep -cE '^/dev/gpt/efiboot-ID[[:space:]]+/boot/efi[[:space:]]+msdosfs' "${T}/etc/fstab")"
assert_eq "…behind the root: bsdinstall unmounts from the end" "/boot/efi" "$(awk 'END { print $2 }' "${T}/etc/fstab")"
assert_eq "…it is there already: once, and not formatted again" "done  1" "$(NO_BOOT_PART=1 _run 'FS_PROFILE=ufs BOOT_TYPE=UEFI') $(grep formats "${CALLS}") $(grep -c /boot/efi "${T}/etc/fstab")"
assert_eq "…FAT32, as the firmware wants it" "1" "$(NO_BOOT_PART=1 NO_ESP_LINE=1 _run 'FS_PROFILE=ufs BOOT_TYPE=UEFI' >/dev/null; grep -c 'how -F 32 -c 1 -L EFISYS' "${CALLS}")"
assert_eq "…for both: each in its own partition" "done -i 1 da1 formats da1p2" "$(BOTH=1 NO_ESP_LINE=1 _run 'FS_PROFILE=ufs BOOT_TYPE=BIOS+UEFI') $(grep -o -- '-i . da1' "${CALLS}") $(grep formats "${CALLS}")"
assert_eq "…the boot code cannot be written: stops there" "stopped 0" "$(BOTH=1 NO_ESP_LINE=1 BOOTCODE_FAILS=1 _run 'FS_PROFILE=ufs BOOT_TYPE=BIOS+UEFI') $(grep -c formats "${CALLS}")"
assert_eq "…there is no ESP to put it on: stops" "stopped" "$(NO_ESP_LINE=1 _run 'FS_PROFILE=ufs BOOT_TYPE=UEFI')"
assert_eq "…for BIOS alone there is no need of one" "done  0" "$(NO_ESP_LINE=1 _run 'FS_PROFILE=ufs BOOT_TYPE=BIOS') $(grep formats "${CALLS}") $(grep -c /boot/efi "${T}/etc/fstab")"
assert_eq "partedit fails: the boot code does not make a success of it" "1" "$( ( FS_PROFILE=ufs TARGET_DISK=da1; eval "$(_emit_partition_step 0 2>/dev/null | sed -n '/^ufs_plain_part() {/,/^own_part_of/p')"; bsdinstall() { return 1; }; command() { return 1; }; gpart() { echo ' 1 2 1 freebsd-boot'; }; OWN_BOOT=BIOS OWN_DISK=da1; ufs_plain_part x || echo "$?" ) 2>/dev/null)"
assert_eq "…nowhere to put it: stops" "stopped" "$(NO_BOOT_PART=1 _run 'FS_PROFILE=ufs BOOT_TYPE=BIOS')"
# ZFS for BIOS alone: no ESP, so nothing in the fstab has a mount point, and the last step of a finished installation failed
_no_esp() { sed -i.old '/efibootpart/d; /newfs_msdos/d; /^[[:space:]]*"\$efibootpart"$/d' "${ZFSBOOT_PROG}"; "$@"; mv "${ZFSBOOT_PROG}.old" "${ZFSBOOT_PROG}"; }
assert_eq "nothing to unmount is no failure" "done" "$(export UMOUNT=1; _no_esp _run 'FS_PROFILE=zfs')"
assert_eq "…something that stays mounted is one" "stopped" "$(export UMOUNT=1 UMOUNT_FAILS=1; _run 'FS_PROFILE=zfs')"
assert_eq "…the root of UFS as well" "stopped" "$(export UMOUNT=1 UMOUNT_FAILS=1 NO_ESP_LINE=1; _run 'FS_PROFILE=ufs BOOT_TYPE=BIOS')"
assert_eq "…and a list that cannot be read is not an empty one" "1" "$( ( FS_PROFILE=zfs TARGET_DISK=da1; eval "$(_emit_partition_step 0 2>/dev/null | sed -n '/^own_nothing_mounted/,/^}/p')"; PATH_FSTAB="${T}/no-such"; own_nothing_mounted || echo "$?" ) 2>/dev/null)"
assert_eq "encrypted root: it goes on, and waits for nobody" "done" "$(_run 'FS_PROFILE=zfs GELI_ROOT=1 _GELI_PASSFILE="${T}/pass"')"
assert_eq "…with the passphrase that was typed for us, spaces and all" "phrase [ two words ]" "$(grep phrase "${CALLS}")"
assert_eq "next to an encrypted root the swap is never in the clear" "/dev/gpt/swap-ID.eli" "$(_fstab | cut -d' ' -f2)"

echo "=== UFS ==="
assert_eq "it goes on" "done" "$(_run FS_PROFILE=ufs efiboot0 da0p1)"
assert_eq "the fstab names no disk" "/dev/gpt/efiboot-ID /dev/gpt/swap-ID /dev/ufs/rootID" "$(_fstab)"
assert_eq "…and means the new one" "da1p1 da1p2 da1p3" "$(for _n in $(_fstab); do _is "${_n}"; done | paste -sd' ' -)"

echo "=== Two installations do not get the same names ==="
_id() { ( FS_PROFILE=zfs TARGET_DISK=da1 BSDINSTALL_SCRIPT="${T}/s"; bsdinstall_generate_script >/dev/null 2>&1; sed -n 's/.* OWN_ID=\([0-9a-f]*\) .*/\1/p' "${T}/s" ); }
_a="$(_id)" _b="$(_id)"
assert_eq "eight digits" "yes" "$([[ "${_a}" =~ ^[0-9a-f]{8}$ ]] && echo yes || echo "no: ${_a}")"
assert_eq "…others the next time" "yes" "$([[ -n "${_a}" && "${_a}" != "${_b}" ]] && echo yes || echo no)"

echo "=== A zfsboot that is written in another way ==="
_known() { zfsboot_takes_names && echo known || echo unknown; }
assert_eq "this one is known" "known" "$(_known)"
cp "${ZFSBOOT_PROG}" "${T}/good"
_changed() { sed "$1" "${T}/good" > "${ZFSBOOT_PROG}"; _known; }
assert_eq "it goes by another label" "unknown" "$(_changed 's|efibootpart="/dev/gpt/efiboot$index"|efibootpart="/dev/gpt/efi$index"|')"
assert_eq "it formats something else" "unknown" "$(_changed 's|"$efibootpart"$|"/dev/gpt/efiboot0"|')"
assert_eq "a label in braces" "unknown" "$(_changed 's|gptboot$index|gptboot${index}|')"
assert_eq "one that is always the same" "unknown" "$(_changed 's|zfs$index|zfs0|')"
assert_eq "it lets go of the pools in another way" "unknown" "$(_changed 's|zpool list -Ho name|zpool list -H|')"
assert_eq "…of the encrypted disks" "unknown" "$(_changed 's|geli status .*while|geli list \| while|')"
assert_eq "there is none" "unknown" "$(ZFSBOOT_PROG=/no/such/file _known)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
