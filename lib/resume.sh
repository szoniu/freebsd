#!/usr/bin/env bash
# resume.sh — --resume after a restart: find the interrupted installation on a disk and go on
#
# From the moment the new system is mounted, its progress and the settings are kept on it,
# in RESUME_DIR_ON_TARGET. That directory exists only while the installation is unfinished.
#
# --resume never partitions and never formats. It looks at the disks read-only: what is on
# them can be somebody else's.
source "${LIB_DIR}/protection.sh"

# Set by this process only, never taken from the environment
_KEEP_DISK=0              # going on with what is on the disk: nothing may partition it
_RESUME_COPY=""           # private directory with the settings and checkpoints found
_PROBE_DIR="" _PROBE_POOL=""   # what is mounted for a look right now
RESUME_POOL_ID=""         # two disks can both have a pool called zroot
RESUME_ROOT_PART=""       # and one disk two partitions with UFS
_WHOLE=0                  # this process has written the state itself: what is on the target fits together
RESUME_WAS_STARTED=0      # the system on the disk has been started since the installer stopped

readonly _PROGRESS_CONFIG="freebsd-installer.conf"

# --- Written during the installation ------------------------------------------

# save_progress_on_target — Settings and checkpoints, on the new system from now on
save_progress_on_target() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    local dir="${MOUNTPOINT}${RESUME_DIR_ON_TARGET}"
    # The settings carry the password hashes
    mkdir -p "${dir}"
    chmod 700 "${dir}"
    # The only ones there are. Replaced when the new ones are on the disk, or a power cut
    # leaves an empty file under their name.
    config_save "${dir}/new.conf"
    if cmp -s "${dir}/new.conf" "${dir}/${_PROGRESS_CONFIG}"; then
        rm -f "${dir}/new.conf"
    else
        if [[ -s "${dir}/${_PROGRESS_CONFIG}" ]]; then make_it_last; fi
        mv -f "${dir}/new.conf" "${dir}/${_PROGRESS_CONFIG}"
    fi
    checkpoint_migrate_to_target
    save_state
    # Only now: whoever stops this run before, leaves what the one before it has left
    if [[ -e "${dir}/stopped" ]]; then rm -f "${dir}/stopped"; make_it_last; fi
    _WHOLE=1
}

# make_it_last — Wait until everything written to the new system is on the disk
#
# sync is not enough on UFS, it only starts the writing: a power cut took the last half a
# minute with it, three finished phases, and the package database was damaged. Turning the
# filesystem read-only and back waits for all of it. That is refused while something has a
# file open for writing; then fsync, one by one. What the disk keeps in a cache of its own
# is beyond this: UFS never asks it to write that.
make_it_last() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    if [[ "${FS_PROFILE:-zfs}" == "zfs" ]]; then
        zpool sync "${ZFS_POOL_NAME:-${ZFS_POOL_NAME_DEFAULT}}" 2>/dev/null || sync
    elif mount -u -o ro "${MOUNTPOINT}" 2>/dev/null; then
        must "Mounting the new system for writing again" mount -u -o rw "${MOUNTPOINT}"
    else
        # Not the other filesystems below it
        find "${MOUNTPOINT}" -xdev \( -type f -o -type d \) -exec fsync {} + || ewarn "Not everything was written to the disk at once"
    fi
}

# What the phases change besides installing packages, and which packages there are
readonly -a _STATE_PARTS=(etc usr/local/etc boot/loader.conf var/db/pkg/local.sqlite)

# _state_file — The copy that is whole. Its checksum is its name: one rename and it is
# there, and a copy that a power cut has damaged does not pass for a good one.
_state_file() {
    local f
    for f in "${MOUNTPOINT}${RESUME_DIR_ON_TARGET}"/state-*.tar; do
        if [[ -f "${f}" && ! -L "${f}" && "${f##*/}" == "state-$(_state_sum "${f}").tar" ]]; then echo "${f}"; return 0; fi
    done
    return 1
}
_state_sum() { cksum < "$1" | awk '{ print $1 "-" $2 }'; }

# save_state — A point to go back to. After a power cut the package database is not what is
# on the disk: damaged on UFS, and on ZFS ahead of it. pkg has it written at once and the
# files seconds later, so 256 files were empty and their packages "installed".
#
# Every step waits until the one before is on the disk: the files of the packages, the copy
# that tells of them, the end of the older copy. So there is a whole one at any moment, and
# never one with packages in it that are not there.
save_state() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    local dir="${MOUNTPOINT}${RESUME_DIR_ON_TARGET}" name
    make_it_last
    if _pack_settings "${dir}/new.tar" && _boot_seed "${MOUNTPOINT}" > "${dir}/new.seed" &&
       name="state-$(_state_sum "${dir}/new.tar").tar" && mv -f "${dir}/new.tar" "${dir}/${name}" &&
       mv -f "${dir}/new.seed" "${dir}/boot-seed"; then
        make_it_last
        find "${dir}" -name 'state-*.tar' ! -name "${name}" -exec rm -f {} +
    else
        # An older one would take back phases that are done
        rm -f "${dir}/new.tar" "${dir}/new.seed" "${dir}/boot-seed" "${dir}"/state-*.tar
        ewarn "The state after this phase could not be kept (is the disk full?). It matters only if the power goes now."
    fi
    make_it_last
}

# _pack_settings <archive> — Password hashes are in it: for root only
_pack_settings() {
    local part
    local -a parts=()
    for part in "${_STATE_PARTS[@]}"; do if [[ -e "${MOUNTPOINT}/${part}" ]]; then parts+=("${part}"); fi; done
    ( umask 077; tar -C "${MOUNTPOINT}" --exclude etc/resolv.conf -cf "$1" "${parts[@]}" )
}

# _boot_seed <root of a system> — Changes with every start of it: FreeBSD writes /entropy
# anew. Not a date, the clock of the medium can be hours off.
_boot_seed() { if [[ -f "$1/entropy" ]]; then cksum < "$1/entropy"; else echo "none"; fi; }

# _was_started <root of a system> — Since the last finished phase?
_was_started() {
    local seed="$1${RESUME_DIR_ON_TARGET}/boot-seed"
    [[ -s "${seed}" && "$(_boot_seed "$1")" != "$(<"${seed}")" ]]
}

# restore_state — The other half, for --resume. Packages of the phase that was cut off are
# unknown again, so it installs all of them anew, over whatever half of them is there.
restore_state() {
    if [[ "${DRY_RUN:-0}" == "1" || "${_KEEP_DISK}" != "1" ]]; then return 0; fi
    # Every phase is done, and the system may have been in use since
    if [[ -f "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/finalize" ]]; then return 0; fi
    local dir="${MOUNTPOINT}${RESUME_DIR_ON_TARGET}" tar file lists
    if [[ -f "${dir}/stopped" ]] && ! _was_started "${MOUNTPOINT}"; then
        einfo "It was stopped, not cut off: settings and packages stay as they are"
        return 0
    fi
    if ! compgen -G "${dir}/state-*.tar" >/dev/null; then return 0; fi
    # What is in it is listed before anything is deleted for not being in it
    lists=$(mktemp -d "${_RESUME_COPY:-${TMPDIR:-/tmp}}/lists.XXXXXX")
    if ! tar=$(_state_file) || ! tar -tf "${tar}" > "${lists}/then"; then
        rm -rf "${lists}"
        ewarn "The copy of the state after the last finished phase is damaged. Going on with what is there."
        return 0
    fi
    # Somebody has used it: what they have set up is not ours to throw away
    if _was_started "${MOUNTPOINT}"; then
        local aside; aside="/root/before-resume-$(date '+%Y%m%d-%H%M%S').tar"
        mkdir -p "${MOUNTPOINT}/root"
        # Half an archive on a full disk is not empty: only a whole one gets the name
        try "Keeping the settings of the started system in ${aside}" _pack_settings "${MOUNTPOINT}${aside}.part" &&
            tar -tf "${MOUNTPOINT}${aside}.part" >/dev/null 2>&1 && mv -f "${MOUNTPOINT}${aside}.part" "${MOUNTPOINT}${aside}" || true
        if [[ ! -s "${MOUNTPOINT}${aside}" ]]; then
            rm -f "${MOUNTPOINT}${aside}.part"
            die "The settings of the started system could not be kept, so they are left as they are. Make room on it and run --resume again."
        fi
        ewarn "This system has been started since the installation stopped. Its settings go back to where it stopped, those of today are in ${aside} there."
    fi
    # What the phase that was cut off has added. A file of settings that is there stays as
    # it is when its package is installed again, also when it is empty.
    # Only what is in there by itself: not through a link, and no line that a name with a
    # line feed in it has made
    : > "${lists}/now"
    for file in etc usr/local/etc; do
        if _no_link_on_the_way "${file}"; then
            ( cd "${MOUNTPOINT}" && find "${file}" -xdev \( -type f -o -type l \) 2>/dev/null ) | grep -E "^${file}/" | grep -vE '/\.\.(/|$)' >> "${lists}/now" || true
        fi
    done
    LC_ALL=C sort -o "${lists}/then" "${lists}/then"
    LC_ALL=C sort "${lists}/now" | LC_ALL=C comm -13 "${lists}/then" - | while IFS= read -r file; do
        if [[ "${file}" == "etc/resolv.conf" ]]; then continue; fi
        if rm -f "${MOUNTPOINT}/${file}"; then elog "Removed, the phase that was cut off had added it: /${file}"; else ewarn "Left as it is: /${file}"; fi
    done
    rm -rf "${lists}"
    # The journal left by the damaged database would be applied to the good one. And when
    # there was no database yet, none is what there has to be.
    rm -f "${MOUNTPOINT}/var/db/pkg/local.sqlite"*
    must "Going back to the state after the last finished phase" tar -C "${MOUNTPOINT}" -xpf "${tar}"
}

# note_clean_stop — For the exit trap: ended by somebody or by an error, and everything is on
# the disk. There is nothing to go back for then, and a repair made by hand in the new system
# before --resume would be lost.
note_clean_stop() {
    local dir="${MOUNTPOINT}${RESUME_DIR_ON_TARGET}"
    if [[ "${DRY_RUN:-0}" == "1" || "${_WHOLE}" != "1" || ! -f "${dir}/checkpoints/bsdinstall" ]]; then return 0; fi
    make_it_last
    : > "${dir}/stopped"
    make_it_last
}

# _no_link_on_the_way <path in the new system>
_no_link_on_the_way() {
    local path="$1"
    while [[ -n "${path}" ]]; do
        if [[ -L "${MOUNTPOINT}/${path}" ]]; then return 1; fi
        if [[ "${path}" != */* ]]; then return 0; fi
        path="${path%/*}"
    done
}

# forget_progress_on_target — The installation is finished: nothing to go on with, and the
# system must not keep a copy of the hashes
forget_progress_on_target() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    rm -rf "${MOUNTPOINT:?}${RESUME_DIR_ON_TARGET:?}"
    make_it_last
}

# --- A look at the disks ------------------------------------------------------

# has_progress <root of a system> — Is there an installation to go on with? One that was
# cut off after its last phase counts as well: the hashes are still there to be removed.
has_progress() {
    local dir="$1${RESUME_DIR_ON_TARGET}"
    if [[ ! -s "${dir}/${_PROGRESS_CONFIG}" || ! -f "${dir}/checkpoints/bsdinstall" ]]; then return 1; fi
    # Made by us there is no link; on somebody else's disk one can lead anywhere, and root
    # would write through it
    if [[ -L "$1/var" || -L "$1/var/db" || -n "$(find "${dir}" -type l 2>/dev/null)" ]]; then return 1; fi
}

# release_probe — Let go of what was mounted for a look; also called on the way out
release_probe() {
    if [[ -n "${_PROBE_DIR}" ]]; then umount -f "${_PROBE_DIR}" 2>/dev/null || true; fi
    if [[ -n "${_PROBE_POOL}" ]]; then zpool export -f "${_PROBE_POOL}" 2>/dev/null || true; fi
    if [[ -n "${_PROBE_DIR}" ]]; then rmdir "${_PROBE_DIR}" 2>/dev/null || true; fi
    _PROBE_DIR="" _PROBE_POOL=""
}

# _probe_pool <id> — Mount the root of a pool read-only on _PROBE_DIR
# Under a name of our own: another pool with the same one may be imported.
_probe_pool() {
    local bootfs
    _PROBE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/freebsd-installer-look.XXXXXX") || return 1
    _PROBE_POOL="look_$$"
    if ! zpool import -f -N -t -o readonly=on -R "${_PROBE_DIR}" "$1" "${_PROBE_POOL}" 2>/dev/null; then
        _PROBE_POOL=""; return 1
    fi
    bootfs=$(zpool get -H -o value bootfs "${_PROBE_POOL}" 2>/dev/null) || return 1
    if [[ -z "${bootfs}" || "${bootfs}" == "-" ]]; then return 1; fi
    zfs mount "${bootfs}" 2>/dev/null
}

# _probe_ufs <partition> — Mount a UFS partition read-only on _PROBE_DIR
_probe_ufs() {
    _PROBE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/freebsd-installer-look.XXXXXX") || return 1
    mount -r -t ufs "/dev/$1" "${_PROBE_DIR}" 2>/dev/null
}

# _pools_to_look_into — "<id> <name>" of the pools that are not imported
_pools_to_look_into() { zpool import 2>/dev/null | awk '$1 == "pool:" { n = $2 } $1 == "id:" { print $2, n }' || true; }

# _parts_of_type <type> — Partitions of that type on all disks
# With labels by serial number on, gpart shows the table of a disk twice
_parts_of_type() {
    local part
    gpart show -p 2>/dev/null | awk -v t="$1" 'NF >= 4 && $4 == t { print $3 }' | while read -r part; do _real_part "${part}"; done | awk '!seen[$0]++' || true
}

# _real_part <partition or label, with or without /dev/> — nda0p3, whatever it is called
# there; nothing for a label nobody can resolve
_real_part() {
    local part="${1#/dev/}" eli="" labels="" real n
    # A label can be on something that goes by a label itself: ufs/root on diskid/DISK-S1p3.eli
    for n in 1 2 3 4; do
        if [[ "${part}" == *.eli ]]; then part="${part%.eli}"; eli=".eli"; fi
        if [[ "${part}" != */* ]]; then break; fi      # not gpt/zfs0
        if [[ "${n}" == 1 ]]; then labels=$(glabel status -s 2>/dev/null) || labels=""; fi
        real=$(awk -v l="${part}" '$1 == l { print $3; exit }' <<< "${labels}")
        # diskid/DISK-<serial>p3: only the disk is on the list
        if [[ -z "${real}" && "${part}" =~ ^(.*)(p[0-9]+|s[0-9]+[a-h]?)$ ]]; then
            real=$(awk -v l="${BASH_REMATCH[1]}" '$1 == l { print $3; exit }' <<< "${labels}")
            real="${real:+${real}${BASH_REMATCH[2]}}"
        fi
        part="${real}"
    done
    if [[ -n "${part}" && "${part}" != */* ]]; then echo "${part}${eli}"; fi
}

# _other_pools — Imported, and not what this system runs from
_other_pools() {
    local own
    own=$(_source_of /); own="${own%%/*}"
    zpool list -H -o name 2>/dev/null | awk -v own="${own}" '$1 != own { print $1 }' || true
}

# _disk_of <partition or label, with or without /dev/ and .eli> — nda0p3 -> nda0
_disk_of() {
    local part
    part=$(_real_part "$1")
    part="${part%.eli}"
    if [[ -n "${part}" ]]; then sed 's/[ps][0-9][0-9]*$//' <<< "${part}"; fi
}

# _disk_of_pool <pool> — The disk its first device is on
_disk_of_pool() {
    local dev
    dev=$(zpool list -v -H -P "$1" 2>/dev/null | awk '$1 ~ "^/dev/" { print $1; exit }') || dev=""
    if [[ -n "${dev}" ]]; then _disk_of "${dev}"; fi
}

# closed_containers — Partitions that hold a GELI container nobody has opened
closed_containers() {
    local p
    for p in $(_parts_of_type freebsd-zfs) $(_parts_of_type freebsd-ufs); do
        if [[ ! -e "${ELI_DIR}/${p}.eli" ]] && geli dump "/dev/${p}" >/dev/null 2>&1; then echo "${p}"; fi
    done
}

# _keep_copy <root of a system> — Its settings and checkpoints, in a private directory
_keep_copy() {
    local from="$1${RESUME_DIR_ON_TARGET}" cp
    _RESUME_COPY=$(mktemp -d "${TMPDIR:-/tmp}/freebsd-installer-resume.XXXXXX") || return 1
    mkdir -m 700 "${_RESUME_COPY}/checkpoints"      # is_own_dir, whatever the umask
    ( umask 077; cp "${from}/${_PROGRESS_CONFIG}" "${_RESUME_COPY}/${_PROGRESS_CONFIG}" ) || return 1
    for cp in "${CHECKPOINTS[@]}"; do      # their names say it all
        if [[ -f "${from}/checkpoints/${cp}" && ! -L "${from}/checkpoints/${cp}" ]]; then : > "${_RESUME_COPY}/checkpoints/${cp}"; fi
    done
}

# remove_resume_copy — It has the hashes in it
remove_resume_copy() {
    if [[ -n "${_RESUME_COPY}" ]]; then rm -rf "${_RESUME_COPY}"; fi
    _RESUME_COPY=""
}

# is_own_dir <directory> — Made by root or by whoever runs this, and nobody else can write
# to it. One of a fixed name in /tmp can be anybody's, and phases that are "done" are skipped.
is_own_dir() {
    local mode owner
    [[ -d "$1" && ! -L "$1" ]] || return 1
    read -r mode _ owner _ <<< "$(command ls -ldn "$1" 2>/dev/null)" || return 1
    if [[ "${mode:5:1}" == "w" || "${mode:8:1}" == "w" ]]; then return 1; fi
    [[ "${owner}" == "0" || "${owner}" == "${EUID}" ]]
}

# --- --resume -----------------------------------------------------------------

# _mounted_ufs — "da0p2 at /media": looking into it would need another mount
_mounted_ufs() {
    local part
    for part in $(_parts_of_type freebsd-ufs); do
        mount -p | awk -v p="/dev/${part}" '($1 == p || $1 == p ".eli") && $2 != "/" { print substr($1, 6) " at " $2 }' || true
    done
}

# _other_installer — "install.sh (4711)": waiting at a question it has nothing open there
_other_installer() {
    local pid=""
    if [[ -s "${INSTALLER_PID_FILE}" ]]; then pid=$(<"${INSTALLER_PID_FILE}"); fi
    if [[ "${pid}" =~ ^[0-9]+$ && "${pid}" != "$$" ]] && kill -0 "${pid}" 2>/dev/null &&
       [[ "$(ps -o command= -p "${pid}" 2>/dev/null)" =~ (^|/)(ba)?sh\ (.*/)?install\.sh(\ |$) ]]; then      # not an editor
        echo "install.sh (${pid}) "
    fi
}

# _used_by <mount point> — "pkg (4711)": programs that have something open there
_used_by() { fstat -f "$1" 2>/dev/null | awk 'NR > 1 && !seen[$3]++ { print $2 " (" $3 ")" }' | paste -sd, - || true; }

# _id_of_pool_on <disk> <name> — The number of the pool of this name on this disk
#
# From the label on the disk itself: it is there whether the pool is imported or not, and no
# name that a device goes by has to be recognised for it. Nothing found is nothing there.
_id_of_pool_on() {
    local part dev id
    for part in $(gpart show -p "$1" 2>/dev/null | awk '$4 == "freebsd-zfs" { print $3 }' || true); do
        for dev in "${part}" "${part}.eli"; do
            id=$(zdb -l "/dev/${dev}" 2>/dev/null | awk -v want="'$2'" '$1 == "name:" { ours = ($2 == want) } $1 == "pool_guid:" && ours && !n++ { print $2 }') || true
            if [[ "${id}" =~ ^[0-9]+$ ]]; then echo "${id}"; return 0; fi
        done
    done
    return 1
}

# find_interrupted — Look for an unfinished installation; sets FOUND, one line each:
# <kind> <what to import or mount> <disk> <name of the pool>
_found() { FOUND+=("$1 $2 ${3:--} ${4:-}"); }      # "-": the disk is not known
find_interrupted() {
    FOUND=()
    local id name part source

    # Still mounted, by a run that was killed: nothing to import
    source=$(_source_of "${MOUNTPOINT}")
    if [[ -n "${source}" ]] && has_progress "${MOUNTPOINT}"; then
        # A lost connection does not always end it, and two of them ruin the system
        local users; users="$(_other_installer)$(_used_by "${MOUNTPOINT}")"
        if [[ -n "${users}" ]]; then
            die "The installation at ${MOUNTPOINT} is still running, or something else is using it: ${users}. Wait for it, or end it, and run --resume again. Nothing was changed."
        fi
        if [[ "${source}" == /dev/* ]]; then _found mounted "$(_real_part "${source}")" "$(_disk_of "${source}")"
        else _found mounted "${source}" "$(_disk_of_pool "${source%%/*}")" "${source%%/*}"; fi
        return 0
    fi

    while read -r id name; do
        if [[ -n "${id}" ]] && _probe_pool "${id}" && has_progress "${_PROBE_DIR}"; then
            _found zfs "${id}" "$(_disk_of_pool "${_PROBE_POOL}")" "${name}"
        fi
        release_probe
    done <<< "$(_pools_to_look_into)"
    for part in $(_parts_of_type freebsd-ufs); do
        if [[ -e "${ELI_DIR}/${part}.eli" ]]; then part="${part}.eli"; fi
        if _probe_ufs "${part}" && has_progress "${_PROBE_DIR}"; then _found ufs "${part}" "$(_disk_of "${part}")"; fi
        release_probe
    done
}

# _choose_found — Which of several; prints the line
_choose_found() {
    local -a items=()
    local entry kind what disk name
    if [[ ${#FOUND[@]} -eq 1 ]]; then echo "${FOUND[0]}"; return 0; fi
    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then return 1; fi
    for entry in "${FOUND[@]}"; do
        read -r kind what disk name <<< "${entry}"
        items+=("${entry}" "interrupted installation on ${disk} (${kind})")
    done
    dialog_menu "Which Installation Should Be Resumed" "${items[@]}"
}

# _look_closer <root of a system> — The one that was chosen, while it can be read
_look_closer() {
    _keep_copy "$1" || return 1
    # After the last phase nothing goes back any more
    if _was_started "$1" && [[ ! -f "$1${CHECKPOINT_DIR_SUFFIX}/finalize" ]]; then RESUME_WAS_STARTED=1; fi
}

# resume_interrupted — Everything --resume needs before the phases go on. Dies with the
# reason when there is nothing to go on with; nothing is changed until it returns.
resume_interrupted() {
    local entry kind what disk name closed pools mounted
    # Before its first mount there is nothing at /mnt to know it by
    mounted=$(_other_installer)
    if [[ -n "${mounted}" ]]; then die "The installer is still running: ${mounted% }. Go back to it (tmux attach), or end it, and run --resume again. Nothing was changed."; fi
    find_interrupted

    if [[ ${#FOUND[@]} -eq 0 ]]; then
        # Only from the first mount on is it kept on the disk
        if is_own_dir "${CHECKPOINT_DIR}" && [[ -f "${CHECKPOINT_DIR}/bsdinstall" ]]; then
            die "The base system was installed in this session, and then never mounted. Go on with ./install.sh --install, and answer Yes to going on where it left off: the disk is not erased then. Nothing was changed."
        fi
        closed=$(closed_containers | paste -sd' ' -)
        if [[ -n "${closed}" ]]; then
            die "No interrupted installation was found, but these partitions are encrypted and closed: ${closed}. Nothing was changed. Open the right one (geli attach ${closed%% *}) and run --resume again."
        fi
        pools=$(_other_pools | paste -sd' ' -)
        if [[ -n "${pools}" ]]; then
            die "No interrupted installation was found, but a pool that is imported already is not looked into: ${pools}. Nothing was changed. If it is that one: zpool export ${pools%% *}, and run --resume again."
        fi
        mounted=$(_mounted_ufs | paste -sd, -)
        if [[ -n "${mounted}" ]]; then
            die "No interrupted installation was found, but these partitions are mounted already and were not looked into: ${mounted}. Nothing was changed. If it is one of them: unmount it, and run --resume again."
        fi
        die "No interrupted installation was found on any connected disk. Nothing was changed. To install, run ./install.sh"
    fi

    entry=$(_choose_found) || die "More than one interrupted installation was found, and none was chosen: $(printf '%s; ' "${FOUND[@]}")nothing was changed."
    read -r kind what disk name <<< "${entry}"
    case "${kind}" in
        mounted) _look_closer "${MOUNTPOINT}" ;;
        zfs)     _probe_pool "${what}" && _look_closer "${_PROBE_DIR}" && RESUME_POOL_ID="${what}" ;;
        ufs)     _probe_ufs "${what}" && _look_closer "${_PROBE_DIR}" && RESUME_ROOT_PART="${what}" ;;
        *)       false ;;
    esac || { release_probe; die "The settings of the interrupted installation cannot be read. Nothing was changed."; }
    release_probe

    CONFIG_FILE="${_RESUME_COPY}/${_PROGRESS_CONFIG}"
    CHECKPOINT_DIR="${_RESUME_COPY}/checkpoints"
    export CONFIG_FILE CHECKPOINT_DIR
    # Checked again and mounted again, whatever was done before the restart
    rm -f "${CHECKPOINT_DIR}/preflight" "${CHECKPOINT_DIR}/mount_target"
    config_load "${CONFIG_FILE}" || die "The settings of the interrupted installation are damaged. Nothing was changed."
    # Only a pool has a name
    if [[ "${kind}" == "mounted" ]]; then
        if [[ -n "${name}" ]]; then kind="zfs"; else kind="ufs"; RESUME_ROOT_PART="${what}"; fi
    fi
    : "${FS_PROFILE:=${kind}}"      # not named: finalize_config would take ZFS for granted
    export FS_PROFILE
    if [[ "${FS_PROFILE}" != "${kind}" ]]; then
        die "The settings found on ${disk} are for ${FS_PROFILE}, and the system is on ${kind}: they do not fit together. Nothing was changed."
    fi
    if [[ -n "${name}" ]]; then ZFS_POOL_NAME="${name}"; export ZFS_POOL_NAME; fi
    # Names of disks are given anew at every start
    if [[ "${disk}" == "-" ]]; then
        die "It cannot be told which disk the interrupted installation (${what}) is on. Nothing was changed."
    fi
    if [[ "${TARGET_DISK:-}" != "${disk}" && "${TARGET_DISK:-}" != "/dev/${disk}" ]]; then
        if [[ -n "${TARGET_DISK:-}" ]]; then ewarn "The disk that was ${TARGET_DISK} is ${disk} now"; fi
        TARGET_DISK="${disk}"
        export TARGET_DISK
    fi
    _KEEP_DISK=1
    # Not which phases are done: a pool imported read-only does not show what was still in
    # its log when the power went. Mounted for writing it does.
    einfo "Resuming the installation on ${TARGET_DISK}"
}
