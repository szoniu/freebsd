#!/usr/bin/env bash
# system.sh — Final system touch-ups for the FreeBSD installer.
#
# Almost ALL system config (hostname, /etc/hosts, base sysrc, timezone, console
# keymap, locale login.conf class + cap_mkdb, root/user accounts, pkg + shell
# layer, boot-critical loader.conf) is already done by the chrooted setup script
# that lib/bsdinstall.sh generates and bsdinstall(8) runs. We deliberately do NOT
# duplicate any of that here — re-doing it would only risk drift between the two
# code paths. This module is the LAST install phase ("finalize"): it re-asserts a
# couple of idempotent invariants, creates a ZFS rollback safety net, re-pins the
# EFI boot entry, writes a human-readable summary, and reclaims pkg cache.
#
# Everything here runs in the OUTER process and shells into the target via the
# chroot_* helpers (which honor DRY_RUN). Nothing in this file may hard-fail the
# install — by the time we reach finalize the system is already bootable, so a
# failure in any of these niceties must degrade to a warning, never an abort.
source "${LIB_DIR}/protection.sh"

# _system_efi_loader_path — echo the on-ESP path (chroot-relative) of the FreeBSD
# UEFI loader, probing the common locations bsdinstall lays down. The ESP is
# mounted at /boot/efi inside the target (see bsdinstall_mount_target). Newer
# bsdinstall installs efi/freebsd/loader.efi; the removable fallback is
# efi/boot/bootx64.efi. Returns empty if neither is present.
_system_efi_loader_path() {
    local p
    for p in /boot/efi/efi/freebsd/loader.efi /boot/efi/efi/boot/bootx64.efi; do
        if [[ "${DRY_RUN:-0}" == "1" ]] || [[ -f "${MOUNTPOINT}${p}" ]]; then
            printf '%s\n' "${p}"
            return 0
        fi
    done
    return 0
}

# _system_reassert_login_conf — make sure the login.conf capability DB is fresh.
# The setup script already ran cap_mkdb, but a re-run / --resume that re-entered
# finalize after a hand-edit (or a setup-script hiccup) could leave login.conf.db
# stale; the system reads the .db, not the text file, so a missing/old DB means
# the user's locale class silently does nothing. cap_mkdb is fully idempotent, so
# re-running it costs nothing and guarantees the class we appended is live.
_system_reassert_login_conf() {
    try "Rebuilding login.conf capability database (cap_mkdb)" \
        chroot_sh 'cap_mkdb /etc/login.conf'
}

# _system_verify_root_password — last line of defence for the "root with no
# password" failure: bsdinstall silently ignored ROOTPASS_ENC under
# nonInteractive=YES on 15.1 and shipped systems whose root logged in on the
# console without a password. The setup script now sets the hash explicitly
# (pw -H 0), so this only re-checks the RESULT — cheap insurance against a
# future bsdinstall/pw change breaking it again. Reads /etc/master.passwd
# directly because `pw usershow` masks the field, and never logs the hash
# itself, only its shape. Sets ROOT_PW_STATE for the POST-INSTALL notes.
_system_verify_root_password() {
    ROOT_PW_STATE="unknown"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] would verify the root password field in /etc/master.passwd"
        ROOT_PW_STATE="dry-run"
        return 0
    fi
    local field="" rc=0
    field=$(chroot_sh "grep '^root:' /etc/master.passwd | cut -d: -f2" 2>/dev/null) || rc=$?
    # Distinguish "read failed" from "field is empty": a failed chroot/read must
    # NOT be reported as a missing password (that would cry wolf on every broken
    # mount), and an empty field must not be hidden behind a read error either.
    if (( rc != 0 )); then
        eerror "Could not read /etc/master.passwd on the target (chroot exit ${rc}) — verify the root password by hand"
        return 0
    fi
    case "${field}" in
        '$'*)
            ROOT_PW_STATE="set"
            einfo "Root password is set (hashed)"
            ;;
        '')
            ROOT_PW_STATE="missing"
            eerror "SECURITY: the installed system has NO root password — root would log in without one"
            eerror "  Fix it on first boot:  passwd root"
            ;;
        '*'*)
            ROOT_PW_STATE="locked"
            ewarn "Root password login is disabled on the target (field '*') — log in as ${USERNAME:-your user} and use ${PRIV_TOOL:-doas}"
            ;;
        *)
            eerror "Unrecognised root password field on the target — check with: grep '^root:' /etc/master.passwd"
            ;;
    esac
    return 0
}

# _system_account_layer — The shell of the user, and the tool that makes root of them
#
# The script in the chroot has installed them, if the network was there in that minute. It
# goes on without: then the account had a shell that is not there, and nobody could log in.
# And sudo comes with the line for the group wheel commented out: it let nobody in.
ACCOUNT_LAYER_MISSING=""
_system_account_layer() {
    ACCOUNT_LAYER_MISSING=""
    local tool="${PRIV_TOOL:-doas}" p
    if [[ "${DRY_RUN:-0}" == "1" ]]; then einfo "[DRY-RUN] would check bash, git and ${tool}"; return 0; fi
    for p in bash git "${tool}"; do
        if [[ -x "${MOUNTPOINT}/usr/local/bin/${p}" ]]; then continue; fi
        einfo "${p} is not there yet, trying again"
        chroot_pkg "${p}" || true
        if [[ ! -x "${MOUNTPOINT}/usr/local/bin/${p}" ]]; then ACCOUNT_LAYER_MISSING+=" ${p}"; fi
    done
    if [[ -n "${USERNAME:-}" && -x "${MOUNTPOINT}/usr/local/bin/bash" ]]; then
        try "Making bash the shell of ${USERNAME}" chroot_exec pw usermod -n "${USERNAME}" -s /usr/local/bin/bash
    fi
    try "Letting the group wheel use ${tool}" chroot_sh "$(_priv_tool_rules)"
    if [[ -n "${ACCOUNT_LAYER_MISSING}" ]]; then
        ewarn "Not installed:${ACCOUNT_LAYER_MISSING}. Log in as root and run: pkg install${ACCOUNT_LAYER_MISSING}"
        _SKIPPED_STEPS+=("Installing${ACCOUNT_LAYER_MISSING} (pkg install${ACCOUNT_LAYER_MISSING}, as root)")
    fi
}

# create_baseline_be — ZFS-only: snapshot the pristine install as a named
# boot environment. freebsd-update/pkg auto-create BEs on later upgrades, but a
# clean post-install baseline gives the user an immediate, known-good rollback
# target ("bectl activate freebsd-install-baseline" from the loader menu) before
# they ever touch the system. Creation is <1s (snapshot+clone). UFS has no bectl
# at all, so we only warn there — there is no equivalent to fabricate.
create_baseline_be() {
    if [[ "${FS_PROFILE:-zfs}" != "zfs" ]]; then
        ewarn "UFS profile: bectl/boot environments unavailable — skipping baseline BE"
        return 0
    fi
    # Best-effort: a pre-existing BE of the same name (e.g. a --resume that already
    # got here) makes bectl create fail; that is harmless, so don't let it abort.
    try "Creating baseline ZFS boot environment (freebsd-install-baseline)" \
        chroot_sh 'bectl create freebsd-install-baseline 2>/dev/null || true'
}

# _system_reassert_efi_entry — a "FreeBSD" entry in the firmware for the loader on the ESP
#
# bsdinstall makes none when it is run from a script, and without one the machine starts only
# because of the fallback, efi/boot/bootx64.efi; next to another system that one may win.
#
# Not from inside the chroot, as everything else here: efibootmgr looks up where the ESP is
# mounted, gets the whole path (/mnt/boot/efi) and cuts that many characters off the path of
# the loader. The entry said \freebsd\loader.efi, which is not there (15.1, 31.12.2026).
#
# FreeBSD's efibootmgr(8) is NOT the Linux one: the loader by its path on the mounted ESP, no
# --disk/--part. No --bootnext, no change of BootOrder. Best-effort: the system is there.
_system_reassert_efi_entry() {
    if ! is_efi; then
        einfo "BIOS boot — no EFI boot entry to assert"
        return 0
    fi
    local loader esp
    loader="$(_system_efi_loader_path)"
    if [[ -z "${loader}" ]]; then
        ewarn "No FreeBSD loader found on the ESP — leaving the firmware boot entry as bsdinstall set it"
        return 0
    fi
    if [[ "${DRY_RUN:-0}" == "1" ]]; then einfo "[DRY-RUN] would add a FreeBSD entry for ${loader} to the firmware"; return 0; fi
    # Made by a run before this one: "nda0p1:/efi/freebsd/loader.efi", below an entry that is
    # switched on (*) and in the boot order. The firmware takes no other.
    esp="$(_resolve_part_by_type efi)"
    if efibootmgr -v 2>/dev/null | awk -v want="${esp:-none}:${loader#/boot/efi}" '
            /^Unreferenced/ { unused = 1 }
            /^[ +]*Boot[0-9A-Fa-f]+[* ]/ { on = ($1 ~ /[*]$/) }
            $1 == want && on && !unused { found = 1 }
            END { exit !found }'; then
        einfo "The firmware has an entry for this system already"
        return 0
    fi
    einfo "Adding a FreeBSD entry to the firmware (efibootmgr)"
    if ! efibootmgr --create --activate --loader "${MOUNTPOINT}${loader}" --label FreeBSD >> "${LOG_FILE}" 2>&1; then
        ewarn "The firmware took no entry for FreeBSD. It can still be started from the disk itself (efi/boot/bootx64.efi)."
    fi
}

# _system_write_postinstall_notes — drop a plain-text summary the user can read
# after first boot. Device-specific caveats (UMPC rotation/audio, Surface SAM,
# fan control, MT7922 WiFi) are APPENDED by lib/umpc.sh's own section — we only
# seed the file + a generic header + whatever DEVICE_PROFILE tells us at a glance,
# then point at the per-device section. Written via a single heredoc piped into
# chroot_sh so it lands at /root/POST-INSTALL-NOTES.txt inside the target.
_system_write_postinstall_notes() {
    local profile="${DEVICE_PROFILE:-generic}"
    local fs="${FS_PROFILE:-zfs}"
    local de="${DESKTOP_TYPE:-none}"
    local gpu="${GPU_VENDOR:-none}"
    local priv="${PRIV_TOOL:-doas}"
    local user="${USERNAME:-}"

    # Per-profile one-liner shown in the summary; the heavy device docs come from
    # umpc.sh. Surface/UMPC blockers are surfaced here so they're impossible to miss.
    local device_note=""
    case "${profile}" in
        gpd_pocket4)
            device_note="GPD Pocket 4 (UMPC): see the 'UMPC Quirks' section below. WiFi/Bluetooth (MediaTek MT7922) has NO FreeBSD driver — use wired/USB-Ethernet."
            ;;
        surface)
            device_note="Microsoft Surface: see the 'Surface' section below. Keyboard/touchpad on Laptop/Book/Studio route through SAM (no driver) — an external USB keyboard+mouse may be required."
            ;;
        *)
            device_note="Generic profile — no device-specific quirks applied."
            ;;
    esac

    # WiFi caveat is profile-independent (set by hardware detection); the note must
    # mirror what _system_configure_wifi actually did (auto-wired intel vs left alone).
    local wifi_note="WiFi: detected driver present."
    if [[ "${WIFI_SUPPORTED:-1}" == "0" ]]; then
        wifi_note="WiFi: NO FreeBSD driver for the detected chip (${WIFI_VENDOR:-unknown} ${WIFI_DEVICE_ID:-}) — use wired/USB-Ethernet."
    elif [[ "${WIFI_VENDOR:-}" == "intel" && "${WIFI_INTEL_IWX:-0}" == "1" ]]; then
        wifi_note="WiFi: native iwx(4) + wlan0 wired into rc.conf (WPA/SYNCDHCP); if_iwlwifi is in devmatch_blocklist so devmatch loads iwx instead. Add your SSID/PSK to /etc/wpa_supplicant.conf, then 'service netif restart wlan0' (or reboot). Check with 'ifconfig iwx0' — if it is missing, 'kldload if_iwx' and report it."
    elif [[ "${WIFI_VENDOR:-}" == "intel" ]]; then
        wifi_note="WiFi: if_iwlwifi + wlan0 wired into rc.conf (WPA/SYNCDHCP), firmware from wifi-firmware-iwlwifi-kmod. Add your SSID/PSK to /etc/wpa_supplicant.conf, then 'service netif restart wlan0' (or reboot). This chip is outside iwx(4) coverage (iwx handles AX200/201/210/211 only), so it stays on the LinuxKPI wrapper: 802.11 a/b/g/n/ac."
    else
        wifi_note="WiFi: ${WIFI_VENDOR:-unknown} chip detected (a driver may exist) but NOT auto-configured — add the right module to kld_list + 'wlans_<dev>0=wlan0' + 'ifconfig_wlan0=\"WPA SYNCDHCP\"' by hand (FreeBSD Handbook ch. Wireless)."
    fi

    local be_note="ZFS boot environments: 'bectl list' to view, 'bectl activate freebsd-install-baseline' to roll back to the pristine install."
    [[ "${fs}" != "zfs" ]] && be_note="UFS root: boot environments (bectl) are not available on this filesystem."

    # XDG_RUNTIME_DIR for tty-started Wayland sessions: desktop_install
    # (lib/desktop.sh) wires pam_xdg ONLY when the module exists in base and
    # degrades to a note otherwise — so phrase this conditionally instead of
    # claiming the PAM line is always there, and give the manual fallback.
    # Root password state comes from _system_verify_root_password, which runs
    # earlier in system_finalize. Only the abnormal states get a line — a normal
    # install would just be noise.
    local root_pw_note=""
    case "${ROOT_PW_STATE:-unknown}" in
        missing) root_pw_note="- !! SECURITY: root has NO password on this system. Set one NOW: passwd root" ;;
        locked)  root_pw_note="- Root password login is disabled (master.passwd field '*'). Use '${priv}' from the '${user:-<none>}' account; 'passwd root' sets one if you want console root." ;;
        unknown) root_pw_note="- Could not read the root password field during install — verify by hand: grep '^root:' /etc/master.passwd" ;;
    esac

    # Input access is what makes a Wayland session usable at all; the grant is a
    # devfs ruleset tied to the `video` group, so a user added LATER (outside the
    # installer) will hit the same dead-keyboard symptom until they join it.
    local input_note=""
    if [[ "${de}" != "none" ]]; then
        input_note="- /dev/input/* is mode 0660 group 'video' via /etc/devfs.rules ([localrules=10]); ${user:-your user} is already in that group. A user added later needs: pw groupmod video -m <user> (then log out and back in), otherwise a Wayland session starts with no keyboard or pointer."
    fi

    local xdg_note=""
    if _de_is_wayland "${de}"; then
        xdg_note="- Wayland session (${de}) starts from a tty login (no display manager). XDG_RUNTIME_DIR=/var/run/xdg/<user> is created at login by pam_xdg (FreeBSD base) — the installer appends 'session optional pam_xdg.so' to /etc/pam.d/login when pam_xdg is present in base. Verify: grep pam_xdg /etc/pam.d/login — if missing (pam_xdg absent from this base), create the dir yourself before starting the compositor: mkdir -p /var/run/user/<uid>, chown it to your user, chmod 700 (e.g. from your shell profile)."
    fi

    einfo "Writing /root/POST-INSTALL-NOTES.txt..."
    # Body is built on the host and fed to the target via a quoted heredoc on the
    # chroot side, so no target-side expansion happens — the values are already
    # interpolated here. try() wraps it so a write failure just warns.
    try "Writing POST-INSTALL notes" chroot_sh "$(cat <<NOTESCRIPT
umask 077
# What the phases before this one have written about this very machine goes behind it. From
# an earlier attempt at this phase there is a general part already: only what follows it.
f=/root/POST-INSTALL-NOTES.txt
touch "\$f"
if grep -q '^  (Device-specific details' "\$f"; then rest=\$(sed '1,/^  (Device-specific details/d' "\$f"); else rest=\$(cat "\$f"); fi
# On a full disk the old one stays
cat > "\$f.new" <<'NOTESEOF' && { [ -z "\$rest" ] || printf '%s\n' "\$rest" >> "\$f.new"; } && mv "\$f.new" "\$f" || { rm -f "\$f.new"; exit 1; }
================================================================
 ${INSTALLER_NAME} v${INSTALLER_VERSION} — POST-INSTALL NOTES
================================================================

What was configured
-------------------
- Filesystem profile : ${fs}
- Desktop / DE       : ${de}
- Graphics (GPU)     : ${gpu}
- Privilege tool     : ${priv}
- Primary user       : ${user:-<none>}
- Device profile     : ${profile}

System notes
------------
- ${be_note}
- ${wifi_note}
- Privilege escalation uses ${priv} (members of the 'wheel' group).${ACCOUNT_LAYER_MISSING:+
- !! Not installed, the repository could not be reached:${ACCOUNT_LAYER_MISSING}. As root: pkg install${ACCOUNT_LAYER_MISSING}}
- Locale is set via an /etc/login.conf class (FreeBSD has no /etc/locale.conf);
  cap_mkdb /etc/login.conf was run so the change is live.
${input_note}
${root_pw_note}
${xdg_note}

Device
------
- ${device_note}
  (Device-specific details, if any, are appended in the section(s) below.)
NOTESEOF
NOTESCRIPT
)"
}

# _system_configure_wifi — wire a SUPPORTED WiFi chip into the target's rc.conf so
# it actually comes up on first boot. Hardware detection (lib/hardware.sh) only SETS
# WIFI_VENDOR/WIFI_SUPPORTED — nothing else turns the driver on. So a generic laptop
# with e.g. Intel iwlwifi is detected, the user is (correctly) NOT pushed to wired
# bootstrap, yet the installed system boots with NO wlan interface: WiFi silently dead
# until hand-configured. We map the vendor to its kernel module, load it via kld_list,
# build wlan0 over it, and arm WPA+SYNCDHCP. We do NOT know the user's SSID/PSK, so we
# drop a 0600 /etc/wpa_supplicant.conf TEMPLATE — the plumbing is done, the user only
# fills in credentials. Only vendors we can map UNAMBIGUOUSLY to a single module are
# auto-wired (Intel iwlwifi today); realtek/atheros are left to the POST-INSTALL note
# because the module is ambiguous (rtw88 vs rtw89, ath vs ath10k) and a wrong kld is
# worse than none. All sysrc here is idempotent, so a --resume re-run is harmless.
# Best-effort: a failure must never abort an already-bootable install.
_system_configure_wifi() {
    # Unsupported chip (e.g. MT7922): nothing to wire — notes already say "use wired".
    if [[ "${WIFI_SUPPORTED:-1}" == "0" ]]; then
        einfo "WiFi: detected chip has no FreeBSD driver — leaving rc.conf untouched (wired bootstrap)"
        return 0
    fi

    # Intel splits two ways (issue #19, field-tested on X1 Titanium / AX201):
    #
    #   iwx(4)     — native, in base, covers AX200/AX201/AX210/AX211. Needs NO
    #                firmware package and NO kld_list entry: devmatch(8) loads it
    #                automatically once the LinuxKPI wrapper is out of the way.
    #   iwlwifi(4) — LinuxKPI wrapper for everything else (9260, AX411, BE2xx).
    #                Needs wifi-firmware-iwlwifi-kmod, which this installer never
    #                pulled — so the driver attached, found the card, and died on
    #                "no suitable firmware found".
    #
    # The parent interface name differs (iwx0 vs iwlwifi0) and `wlans_<parent>`
    # must name the right one — generating wlans_iwlwifi0 when the card actually
    # comes up as iwx0 yields no wlan interface at all, which is precisely how
    # this was found.
    local kmod="" parent="" blocklist="" fw_pkg=""
    case "${WIFI_VENDOR:-}" in
        intel)
            if [[ "${WIFI_INTEL_IWX:-0}" == "1" ]]; then
                parent="iwx0"
                # devmatch only reaches for iwx if the LinuxKPI wrapper is out of
                # its way. NB the knob is devmatch_blocklist — rc.conf(5) marks
                # devmatch_blacklist DEPRECATED (it still works, appended to the
                # blocklist, but new code should not use the old spelling).
                blocklist="if_iwlwifi"
            else
                kmod="if_iwlwifi"; parent="iwlwifi0"
                fw_pkg="wifi-firmware-iwlwifi-kmod"
            fi ;;
        *)
            ewarn "WiFi: ${WIFI_VENDOR:-unknown} chip detected but not auto-wired (driver ambiguous) — see POST-INSTALL notes"
            return 0 ;;
    esac

    # Firmware for the LinuxKPI path. Without it iwlwifi loads, prints
    # "Detected Intel(R) Wi-Fi ...", fails to find its .ucode and gives up —
    # the exact log from the field test. Best-effort: a missing package must not
    # abort an otherwise bootable install.
    if [[ -n "${fw_pkg}" ]]; then
        einfo "WiFi: installing ${fw_pkg} (iwlwifi has no firmware in base)"
        chroot_pkg "${fw_pkg}" || \
            ewarn "WiFi: ${fw_pkg} not installed — iwlwifi will fail with 'no suitable firmware found'"
    fi

    einfo "WiFi: wiring ${WIFI_VENDOR} (${kmod:-iwx (base, via devmatch)} -> wlan0) into rc.conf..."
    # Outer heredoc is UNQUOTED so ${kmod}/${parent} interpolate on the host; the inner
    # wpa_supplicant template uses a QUOTED heredoc so its body lands verbatim.
    try "Enabling WiFi driver ${kmod} + wlan0 (WPA/DHCP)" chroot_sh "$(cat <<WIFISCRIPT
${kmod:+sysrc kld_list+=${kmod}}
${blocklist:+sysrc devmatch_blocklist+=${blocklist}}
sysrc wlans_${parent}=wlan0
sysrc ifconfig_wlan0="WPA SYNCDHCP"
if [ ! -e /etc/wpa_supplicant.conf ]; then
    ( umask 077; cat > /etc/wpa_supplicant.conf <<'WPAEOF'
# wpa_supplicant.conf -- fill in your network, then bring wlan0 up:
#     service netif restart wlan0      (or just reboot)
# Scan for visible SSIDs first with:   ifconfig wlan0 up scan
#
# network={
#     ssid="YOUR_SSID"
#     psk="YOUR_PASSWORD"
# }
WPAEOF
    )
fi
WIFISCRIPT
)"
}

# _system_pkg_clean — reclaim the pkg(8) download cache on the target. The gpu/
# desktop/extras phases pulled a lot of packages; their cached tarballs are dead
# weight on a fresh install. -a all, -y yes. Best-effort: a clean failure must
# not abort an otherwise finished install.
_system_pkg_clean() {
    try "Cleaning pkg cache (pkg clean -ay)" \
        chroot_sh 'pkg clean -ay 2>/dev/null || true
rm -rf /usr/freebsd-dist      # the sets bsdinstall has downloaded, it leaves them there'
}

# system_finalize — the "finalize" install phase (last in screen_progress).
# Short, robust, best-effort: every step degrades to a warning rather than
# aborting, because the system is already bootable by the time we get here.
system_finalize() {
    einfo "Finalizing system..."

    _system_reassert_login_conf
    _system_verify_root_password
    _system_account_layer
    _system_reassert_efi_entry
    _system_configure_wifi
    _system_write_postinstall_notes
    _system_pkg_clean

    einfo "System finalization complete (see /root/POST-INSTALL-NOTES.txt on the target)"
    return 0
}
