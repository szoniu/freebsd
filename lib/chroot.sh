#!/usr/bin/env bash
# chroot.sh — Run commands inside the freshly installed system at ${MOUNTPOINT}.
# The target is mounted by bsdinstall_mount_target (devfs + resolv.conf already
# in place). Unlike the Linux family there is NO installer re-invocation inside
# the chroot: our post-install phases run in the OUTER process and shell out via
# these helpers. pkg/sysrc/pw all exist in the installed base, so chroot works.
source "${LIB_DIR}/protection.sh"

# chroot_exec — run a command (argv form) inside the target.
chroot_exec() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] chroot ${MOUNTPOINT}: $*"
        return 0
    fi
    ( unset PKG_DBDIR PKG_CACHEDIR TMPDIR; chroot "${MOUNTPOINT}" "$@" )      # see chroot_pkg
}

# chroot_sh — run a /bin/sh -c script inside the target (pipes, redirects,
# sysrc sequences). Pass the script as a single string.
chroot_sh() {
    local script="$1"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] chroot ${MOUNTPOINT} sh -c: ${script}"
        return 0
    fi
    ( unset PKG_DBDIR PKG_CACHEDIR TMPDIR; chroot "${MOUNTPOINT}" /bin/sh -c "${script}" )      # see chroot_pkg
}

# chroot_loader_conf_set — set a /boot/loader.conf tunable on the target WITHOUT
# sysrc. sysrc(8) validates the variable name as a shell identifier and refuses
# anything with a dot ("name contains characters not allowed in shell"), even
# though dotted knobs are exactly what loader.conf is made of — that killed 4 of
# our 5 loader.conf writes (vfs.zfs.arc_max, hw.psm.synaptics_support,
# hw.usb.usbhid.enable, hw.nvidiadrm.modeset). Undotted names like zfs_load do
# work through sysrc and are left alone.
#
# Idempotent by rewrite, not by append-if-missing: any existing line for the same
# knob is dropped and the new one appended, so a --resume (or a changed value
# between runs) leaves exactly one line instead of accumulating duplicates.
# The name's dots are escaped before they reach grep, otherwise `.` would match
# any character and a knob like hw.psm.x could delete an unrelated hw_psm_x line.
chroot_loader_conf_set() {
    local name="$1" value="$2"
    # Full `if`, not `[[ ... ]] && return` — as a standalone statement the latter
    # returns 1 whenever the test is false, which trips set -e (CLAUDE.md).
    if [[ -z "${name}" ]]; then
        return 0
    fi
    local esc="${name//./\\.}"
    try "loader.conf: ${name}=${value}" \
        chroot_sh "f=/boot/loader.conf; touch \"\$f\"; \
n=\$(grep -vc '^${esc}=' \"\$f\"); \
case \"\$n\" in ''|*[!0-9]*) echo 'Cannot read loader.conf' >&2; exit 1 ;; esac; \
{ grep -v '^${esc}=' \"\$f\"; printf '%s=\"%s\"\\n' '${name}' '${value}'; } > \"\$f.new\" 2>/dev/null; \
if [ \"\$(wc -l < \"\$f.new\")\" -eq \$((n + 1)) ]; then mv \"\$f.new\" \"\$f\"; \
else rm -f \"\$f.new\"; echo 'No room for loader.conf' >&2; exit 1; fi"
}

# close_encrypted — At the very end, for who does not reboot. Not in the exit trap: --resume
# goes on with the disk that is open.
close_encrypted() {
    local part
    if [[ "${DRY_RUN:-0}" == "1" || "${_TARGET_MOUNTED:-0}" == "1" ]]; then return 0; fi
    for part in $(_tables_on "${TARGET_DISK}" -p | awk '$1 != "=>" && $3 != "-" && NF >= 4 { print $3 }'); do
        part=$(_real_part "${part}")
        if [[ -z "${part}" ]]; then continue; fi
        if [[ -e "${ELI_DIR}/${part}.eli" ]]; then geli detach "/dev/${part}.eli" 2>/dev/null || true; fi
    done
}

# chroot_devfs_rule_add — grant a group access to a /dev subtree on the target,
# persistently. devfs(8) permissions do NOT survive a reboot (devfs is rebuilt
# every boot), so a chmod/chown is pointless: the grant has to come from a
# ruleset applied at boot — a section in /etc/devfs.rules plus
# devfs_system_ruleset in rc.conf (devfs.rules(5); the [localrules=10]
# name/number follows the Handbook convention).
#
# All callers share ONE [localrules=10] section: a second section with the same
# name would be ambiguous, so the header is written once and every later rule is
# inserted right BELOW it (awk, not >>), which also keeps the rules inside the
# section if anything else ever appends to the file. Idempotent on both counts —
# the header and each individual rule are added only when absent.
chroot_devfs_rule_add() {
    local glob="$1" mode="${2:-0660}" group="${3:-video}"
    if [[ -z "${glob}" ]]; then
        return 0
    fi
    # The rule line needs literal single quotes around the glob; building it from
    # a $q variable inside the target script avoids a quoting thicket here.
    try "devfs.rules: ${glob} mode ${mode} group ${group}" chroot_sh "$(cat <<DEVFSRULE
q="'"
f=/etc/devfs.rules
rule="add path \${q}${glob}\${q} mode ${mode} group ${group}"
touch "\$f"
grep -q '^\[localrules=10\]' "\$f" || printf '\n[localrules=10]\n' >> "\$f"
if ! grep -qF "\$rule" "\$f"; then
    awk -v r="\$rule" '{ print } /^\[localrules=10\]/ && !d { print r; d = 1 }' "\$f" > "\$f.new" && mv "\$f.new" "\$f"
fi
sysrc devfs_system_ruleset=localrules
DEVFSRULE
)"
}

# chroot_pkg — pkg install -y inside the target (non-interactive).
chroot_pkg() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] chroot pkg install -y $*"
        return 0
    fi
    # env -u: strip the live-bootstrap pkg redirect (README sets PKG_DBDIR/
    # PKG_CACHEDIR onto a tmpfs so the small live /var doesn't overflow). If it
    # leaked into the chroot, the TARGET's package DB would land at a nonstandard
    # path and a freshly booted system would see zero installed packages.
    chroot "${MOUNTPOINT}" env -u PKG_DBDIR -u PKG_CACHEDIR -u TMPDIR ASSUME_ALWAYS_YES=yes pkg install -y "$@"
}

# chroot_teardown — unmount devfs + ESP and export the pool. Best-effort,
# idempotent; called from the EXIT trap and at the end of run_post_install.
chroot_teardown() {
    [[ "${DRY_RUN:-0}" == "1" ]] && { einfo "[DRY-RUN] would teardown target mounts"; return 0; }
    umount -f "${MOUNTPOINT}/dev" 2>/dev/null || true
    umount -f "${MOUNTPOINT}/boot/efi" 2>/dev/null || true
    if [[ "${FS_PROFILE:-zfs}" == "zfs" ]]; then
        # Exported once, it is not ours any more; one still in use is tried again on exit
        if zpool export "${ZFS_POOL_NAME:-${ZFS_POOL_NAME_DEFAULT}}" 2>/dev/null; then _TARGET_MOUNTED=0; fi
    else
        # Unmounted once, what is there later is somebody else's
        if ! _mounted_at "${MOUNTPOINT}" || umount -f "${MOUNTPOINT}" 2>/dev/null; then _TARGET_MOUNTED=0; fi
    fi
}
