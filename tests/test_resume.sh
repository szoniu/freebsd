#!/usr/bin/env bash
# tests/test_resume.sh — --resume after a restart (freebsd#2)
#
# The disks are directories, and zpool, zfs, mount... are functions that answer as the
# real ones did on FreeBSD 15.1 and write down what they were asked for.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
export _FREEBSD_INSTALLER=1 SCRIPT_DIR LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" CONFIG_FILE="${T}/tmp/session.conf" CHECKPOINT_DIR="${T}/tmp/cp" MOUNTPOINT="${T}/mnt" TMPDIR="${T}/tmp"
export DRY_RUN=0 NON_INTERACTIVE=1 GUM_BACKEND=0
unset ZFS_POOL_NAME HOSTNAME
export INSTALLER_PID_FILE="${T}/installer.pid"
mkdir -p "${T}/tmp"
for _m in constants logging utils dialog config resume hardware bsdinstall chroot; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

# --- Disks --------------------------------------------------------------------
# ${D}/<pool id or partition> is the tree of files; ${D}/pools has "<id> <name> <device>"
D="${T}/disks"
_reset() {
    rm -rf "${D}" "${T:?}/mnt" "${T:?}/tmp"; mkdir -p "${D}" "${T}/mnt" "${T}/tmp"
    : > "${D}/pools"; : > "${D}/ufs"; : > "${D}/geli"; : > "${T}/calls"; : > "${T}/imported"
}
# _system <pool id or partition> <settings: disk it was installed as, or -> <checkpoints>
_system() {
    local dir="${D}/$1/var/db/freebsd-installer"
    mkdir -p "${D}/$1/etc"
    if [[ "$2" == "-" ]]; then return 0; fi
    mkdir -p "${dir}/checkpoints"
    printf "TARGET_DISK='%s'\nHOSTNAME='box-%s'\nUSERNAME='jan'\nROOT_PASSWORD_HASH='\$6\$a\$b'\n" "$2" "$1" > "${dir}/freebsd-installer.conf"
    local c; for c in $3; do touch "${dir}/checkpoints/${c}"; done
}
_pool() { echo "$1 $2 $3" >> "${D}/pools"; _system "$1" "$4" "${5:-}"; }
_ufs() { echo "$1" >> "${D}/ufs"; _system "$1" "$2" "${3:-}"; }

zpool() {
    echo "zpool $*" >> "${T}/calls"
    case "$1" in
        import)
            if [[ $# -eq 1 ]]; then while read -r id name dev; do printf '   pool: %s\n     id: %s\n  state: ONLINE\n config:\n\n\t%s  ONLINE\n\t  %s  ONLINE\n' "${name}" "${id}" "${name}" "${dev}"; done < "${D}/pools"; return 0; fi
            local id="${*: -2:1}" as="${*: -1}" root="" a
            while [[ $# -gt 0 ]]; do a="$1"; shift; if [[ "${a}" == -R ]]; then root="$1"; fi; done
            grep -q "^${id} " "${D}/pools" || return 1
            [[ ! -e "${D}/${id}.broken" ]] || return 1
            echo "${as} ${id} ${root}" > "${T}/imported" ;;
        get)    echo "${*: -1}/ROOT/default" ;;
        list)   if [[ "$*" == "list -H -o name" ]]; then return 0; fi
                local id; id=$(cut -d' ' -f2 "${T}/imported"); printf '%s\t12G\n\t/dev/%s\t12G\n' "${*: -1}" "$(awk -v i="${id}" '$1 == i { print $3 }' "${D}/pools")" ;;
        export) if [[ "${*: -1}" == "$(cut -d' ' -f1 "${T}/imported")" ]]; then : > "${T}/imported"; else echo "EXPORTED ${*: -1}" >> "${T}/calls"; fi ;;
    esac
}
zfs() { echo "zfs $*" >> "${T}/calls"; local as id root; read -r as id root < "${T}/imported"; cp -a "${D}/${id}/." "${root}/"; }
mount() {
    echo "mount $*" >> "${T}/calls"
    if [[ $# -eq 0 ]]; then return 0; fi
    cp -a "${D}/$(basename "${*: -2:1}")/." "${*: -1}/"
}
umount() { echo "umount $*" >> "${T}/calls"; if [[ "${*: -1}" == "${T}"/tmp/* ]]; then find "${*: -1}" -mindepth 1 -delete; fi; }
gpart() {
    echo "gpart $*" >> "${T}/calls"
    if [[ -n "${TWICE:-}" ]]; then echo "  40 100 diskid/DISK-S4p2 freebsd-ufs (11G)"; fi
    local p; while read -r p; do echo "  40 100 ${p} freebsd-ufs (11G)"; done < "${D}/ufs"
    while read -r _ _ p; do echo "  40 100 ${p} freebsd-zfs (13G)"; done < "${D}/pools"
    while read -r p; do echo "  40 100 ${p} freebsd-zfs (13G)"; done < "${D}/geli"
}
glabel() { printf '%s\n' "  gpt/zfs0  N/A  nda1p3" "  diskid/DISK-S4  N/A  da0"; }      # of a disk only the whole
geli() { grep -qx "$(basename "${*: -1}")" "${D}/geli"; }
sync() { :; }
fstat() { echo "USER CMD PID FD MOUNT INUM MODE SZ|DV R/W"; if [[ -n "${RUNNING:-}" ]]; then echo "root pkg 4711 wd $2 2 drwxr-xr-x 512 r"; echo "root pkg 4711 5 $2 7 -rw-r--r-- 9 rw"; fi; }

# _resume — what is left of it: the state, or the reason for stopping
_resume() {
    (
        resume_interrupted > "${T}/out" 2>&1
        echo "keep=${_KEEP_DISK} disk=${TARGET_DISK:-} host=${HOSTNAME:-} done=$(command ls "${CHECKPOINT_DIR}" | paste -sd, -) pool=${RESUME_POOL_ID}"
    ) || sed -n 's/^\[ERROR\] //p' "${T}/out" | head -1
}
_writes() { grep -vE '^(zpool import$|zpool import -f -N -t -o readonly=on |zpool (get|list) |zpool export -f look_|zfs mount look_|mount -r -t ufs |umount -f '"${T}"'/tmp/|gpart show |mount -p$|mount$)' "${T}/calls" || true; }

# ------------------------------------------------------------------------------
echo "=== Found on a pool ==="
STARTED="bsdinstall gpu mount_target preflight"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"
assert_eq "settings and checkpoints; mounting and preflight are done again" "keep=1 disk=vtbd1 host=box-111 done=bsdinstall,gpu pool=111" "$(_resume)"
assert_eq "the disk was only read" "" "$(_writes)"
assert_eq "…and let go" "" "$(cat "${T}/imported")"
assert_eq "nothing is left in /tmp but the copy this run works on" "1" "$(find "${T}/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
_reset; _pool 111 zroot vtbd0p3 vtbd1 "${STARTED}"
assert_eq "the disk has another name after the restart" "keep=1 disk=vtbd0 host=box-111 done=bsdinstall,gpu pool=111" "$(_resume)"
_reset; _pool 111 zroot gpt/zfs0 ada0 "${STARTED}"
assert_eq "…also when the pool is on a label" "disk=nda1" "$(_resume | grep -o 'disk=[^ ]*')"
_reset; _pool 111 zroot ada1p4.eli ada0 "${STARTED}"
assert_eq "…and on an opened container" "disk=ada1" "$(_resume | grep -o 'disk=[^ ]*')"

_reset; _pool 111 zroot gptid/0c5f vtbd1 "${STARTED}"
assert_eq "a label that leads to no disk: the one in the settings may be another one by now" "It cannot be told which disk" "$(_resume | grep -o 'It cannot be told which disk')"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"
assert_eq "the same when the pool does not say" "It cannot be told which disk" "$(_disk_of_pool() { :; }; _resume | grep -o 'It cannot be told which disk')"

_reset; _pool 111 zroot diskid/DISK-S4p3 vtbd1 "${STARTED}"
assert_eq "…and on the serial number of the disk" "disk=da0" "$(_resume | grep -o 'disk=[^ ]*')"

echo "=== Found on UFS ==="
_reset; _ufs da0p2 da0 "${STARTED}"; ln -s da0p2 "${D}/DISK-S4p2"
assert_eq "one partition under two names is one installation" "keep=1 disk=da0 host=box-da0p2 done=bsdinstall,gpu pool=" "$(TWICE=1 _resume)"
_reset; _ufs vtbd0p5 -; _ufs da0p2 da0 "${STARTED}"
assert_eq "the partition itself is remembered, the disk can have two" "da0p2" "$( ( resume_interrupted >/dev/null 2>&1; echo "${RESUME_ROOT_PART}" ) )"
assert_eq "next to the medium it runs from" "keep=1 disk=da0 host=box-da0p2 done=bsdinstall,gpu pool=" "$(_resume)"
assert_eq "the disks were only read" "" "$(_writes)"

echo "=== Nothing to go on with: says why, changes nothing ==="
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED} desktop finalize"
assert_eq "cut off between the last phase and the cleaning up: only that is left to do" "keep=1 disk=vtbd1 host=box-111 done=bsdinstall,desktop,finalize,gpu pool=111" "$(_resume)"
_reset; _pool 111 tank vtbd1p3 -; _ufs da0p2 -
assert_eq "somebody else's systems" "No interrupted installation was found on any connected disk. Nothing was changed. To install, run ./install.sh" "$(_resume)"
assert_eq "…are only read" "" "$(_writes)"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "preflight"
assert_eq "settings, but no base system" "No interrupted installation was found" "$(_resume | cut -c1-37)"
_reset; echo vtbd1p4 > "${D}/geli"
assert_eq "a closed container is named" "yes" "$([[ "$(_resume)" == *"encrypted and closed: vtbd1p4."*"geli attach vtbd1p4"* ]] && echo yes || echo no)"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; echo 'HOSTNAME="$(id)"' >> "${D}/111/var/db/freebsd-installer/freebsd-installer.conf"
assert_eq "settings that cannot be trusted" "yes" "$([[ "$(cat <(_resume) "${T}/out")" == *"are damaged. Nothing was changed."* ]] && echo yes || echo no)"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; touch "${D}/111.broken"; _pool 222 zroot da0p3 da0 "${STARTED}"
assert_eq "the pool has another name than in the settings" "tank" "$(_reset; _pool 111 tank vtbd1p3 vtbd1 "${STARTED}"; resume_interrupted >/dev/null 2>&1; echo "${ZFS_POOL_NAME}")"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; touch "${D}/111.broken"; _pool 222 zroot da0p3 da0 "${STARTED}"
assert_eq "a pool that cannot be imported does not hide the next one" "keep=1 disk=da0 host=box-222 done=bsdinstall,gpu pool=222" "$(_resume)"

_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; mkdir "${D}/real"; mv "${D}/111/var" "${D}/real/var"; ln -s "${D}/real/var" "${D}/111/var"
assert_eq "a link on the way there is not followed either" "No interrupted installation" "$(_resume | cut -c1-27)"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; echo x > "${D}/111/var/db/freebsd-installer/checkpoints/strange"
assert_eq "of the checkpoints only the known names count" "done=bsdinstall,gpu" "$(_resume | grep -o 'done=[^ ]*')"
# Made by us there is none. Root would write through it, into the system it runs from.
_through=""
for _l in var var/db var/db/freebsd-installer var/db/freebsd-installer/checkpoints var/db/freebsd-installer/freebsd-installer.conf \
          var/db/freebsd-installer/checkpoints/bsdinstall var/db/freebsd-installer/checkpoints/desktop var/db/freebsd-installer/new.tar; do
    _reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; mkdir -p "${D}/real"
    if [[ -e "${D}/111/${_l}" ]]; then mv "${D}/111/${_l}" "${D}/real/x"; else echo x > "${D}/real/x"; fi
    ln -s "${D}/real/x" "${D}/111/${_l}"; [[ "$(_resume)" == "No interrupted installation"* ]] || _through+="${_l} "
done
assert_eq "a link anywhere in there: not made by us" "" "${_through}"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; echo "FS_PROFILE='ufs'" >> "${D}/111/var/db/freebsd-installer/freebsd-installer.conf"
assert_eq "settings that do not name the disk: the one it was found on" "keep=1 disk=vtbd1" "$(_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; sed -i.bak /TARGET_DISK/d "${D}/111/var/db/freebsd-installer/freebsd-installer.conf"; unset TARGET_DISK; _resume | cut -d' ' -f1-2)"
assert_eq "settings that do not name the filesystem: the one it was found on" "ufs zfs" "$(
    _fs() { ( unset FS_PROFILE; resume_interrupted >/dev/null 2>&1; echo "${FS_PROFILE:-unset}" ); }
    _reset; _ufs da0p2 da0 "${STARTED}"; a=$(_fs); _reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; echo "${a} $(_fs)")"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; echo "FS_PROFILE='ufs'" >> "${D}/111/var/db/freebsd-installer/freebsd-installer.conf"
assert_eq "settings for another filesystem than it was found on" "yes" "$([[ "$(_resume)" == *"do not fit"* ]] && echo yes || echo no)"
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; mv "${D}/111/var/db/freebsd-installer/freebsd-installer.conf" "${D}/elsewhere"; ln -s "${D}/elsewhere" "${D}/111/var/db/freebsd-installer/freebsd-installer.conf"
assert_eq "a link in the place of the settings is not followed" "No interrupted installation" "$(_resume | cut -c1-27)"

assert_eq "a pool that is imported, but not mounted here, is named" "yes" "$(_reset; _other_pools() { echo tank; }; [[ "$(_resume)" == *"zpool export tank"* ]] && echo yes || echo no)"
_reset; _ufs vtbd0p5 -; _ufs da0p2 da0 "${STARTED}"
assert_eq "the same for UFS that is mounted somewhere to look at it" "yes" "$(_probe_ufs() { return 1; }; mount() { if [[ "$*" == -p ]]; then printf '%s\n' "/dev/vtbd0p5 / ufs rw 1 1" "/dev/da0p2 /media ufs ro 0 0"; fi; }; [[ "$(_resume)" == *"mounted already"*"da0p2 at /media"* && "$(_resume)" != *vtbd0p5* ]] && echo yes || echo no)"
assert_eq "the pool the medium itself runs from is not" "tank" "$(zpool() { printf '%s\n' zroot tank; }; mount() { echo "zroot/ROOT/default / zfs rw 0 0"; }; _other_pools)"

echo "=== Two of them ==="
_reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; _pool 222 zroot da0p3 da0 "${STARTED}"
assert_eq "nobody to ask: stops" "More than one interrupted installation was found" "$(_resume | cut -c1-48)"
dialog_menu() { echo "$4"; }
assert_eq "asks which" "keep=1 disk=da0 host=box-222 done=bsdinstall,gpu pool=222" "$(NON_INTERACTIVE=0 _resume)"
dialog_menu() { return 1; }
assert_eq "no choice is no consent" "More than one interrupted installation was found" "$(NON_INTERACTIVE=0 _resume | cut -c1-48)"
unset -f dialog_menu
assert_eq "the chosen one is mounted by its number, both are called zroot" "zpool import -f -N -R ${MOUNTPOINT} 222" "$(
    _pool 1 x x -; : > "${T}/calls"; zpool() { echo "zpool $*" >> "${T}/calls"; if [[ "$1" == list ]]; then return 1; fi; }
    FS_PROFILE=zfs TARGET_DISK=da0 RESUME_POOL_ID=222; bsdinstall_mount_target >/dev/null 2>&1 || true; grep 'import' "${T}/calls")"

echo "=== Something else is in the way of the target ==="
# _mount <profile> <guid of an imported zroot, or -> <what is mounted at the target, or -> — what is mounted, or why not
_mount() {
    (
        : > "${T}/calls"; FS_PROFILE="$1" TARGET_DISK=da0 _KEEP_DISK=1 guid="$2" there="$3"
        if [[ "$1" == zfs ]]; then RESUME_POOL_ID=222; fi
        zpool() { echo "zpool $*" >> "${T}/calls"; case "$1" in list) [[ "${guid}" != - ]] ;; get) if [[ "$*" == *guid* ]]; then echo "${guid}"; else echo zroot/ROOT/default; fi ;; import) if [[ -n "${IMPORT_FAILS:-}" ]]; then return 1; fi; guid=222 ;; esac; }
        zfs() { echo "zfs $*" >> "${T}/calls"; }; fsck_ufs() { echo "fsck_ufs $*" >> "${T}/calls"; }
        _resolve_part_by_type() { if [[ "$1" == freebsd-ufs ]]; then echo da0p2; fi; }; RESUME_ROOT_PART="${PART:-}"
        mount() { if [[ $# -gt 0 && "$1" != -p ]]; then echo "mount $*" >> "${T}/calls"; elif [[ "${there}" != - ]]; then
            if [[ $# -eq 0 ]]; then echo "${there} on ${MOUNTPOINT} (${FS_PROFILE}, local)"; else echo "${there} ${MOUNTPOINT} fs rw 0 0"; fi; fi; }
        # As in install.sh: what this process has mounted is taken down on the way out
        trap 'echo "ours=${_TARGET_MOUNTED}" > "${T}/ours"' EXIT
        bsdinstall_mount_target > "${T}/out" 2>&1; grep -E '^(zpool import|zfs mount zroot|mount /dev/da0p[0-9]|fsck)' "${T}/calls" | cut -d' ' -f1-2 | paste -sd, -
    ) || { grep -oE 'Another pool|is mounted at' "${T}/out" | head -1; }
}
assert_eq "nothing: imported and mounted" "zpool import,zfs mount" "$(_mount zfs - -)"
# _fresh <labels: number, name, partition> [number of an imported zroot] — a new installation on da0
_fresh() {
    ( _reset; echo "$1" | grep . > "${D}/labels" || true; imported="${2:-}"
      FS_PROFILE=zfs ZFS_POOL_NAME=zroot TARGET_DISK=da0 _KEEP_DISK=0 RESUME_POOL_ID=""
      gpart() { awk -v d="$3" '{ p = $3; sub(/\.eli$/, "", p); if (index(p, d "p") == 1) print "40 100 " p " freebsd-zfs (13G)" }' "${D}/labels" | sort -u; }
      zdb() { local l; l=$(awk -v p="${2#/dev/}" '$3 == p' "${D}/labels"); if [[ -z "${l}" ]]; then echo "failed to unpack label 0"; return 2; fi
              printf "    version: 5000\n    name: '%s'\n    state: 1\n    pool_guid: %s\n    vdev_children: 1\n" "$(cut -d' ' -f2 <<< "${l}")" "$(cut -d' ' -f1 <<< "${l}")"; }
      zpool() { case "$1" in import) echo "imports ${*: -1}" >> "${T}/calls" ;; list) [[ -n "${imported}" ]] ;; get) if [[ "$*" == *guid* ]]; then echo "${imported}"; else echo "-"; fi ;; esac; }
      zfs() { :; }; mount() { :; }; set -Eeuo pipefail; shopt -s inherit_errexit; bsdinstall_mount_target >> "${T}/calls" 2>&1; echo "goes on" >> "${T}/calls" ) || true
    grep -oE 'imports .*|There is no pool zroot on da0|Another pool|goes on' "${T}/calls" | head -1
}
assert_eq "a new installation takes the pool on its own disk, not the first of that name" "imports 222" "$(_fresh $'111 zroot ada1p3\n222 zroot da0p3')"
assert_eq "…when it is encrypted, too" "imports 222" "$(_fresh $'111 zroot ada1p3\n222 zroot da0p3.eli')"
assert_eq "…and when there is none on it, no other" "There is no pool zroot on da0" "$(_fresh '111 zroot ada1p3')"
assert_eq "…nor one of another name" "There is no pool zroot on da0" "$(_fresh $'111 zroot ada1p3\n222 tank da0p3')"
assert_eq "one that is imported already: ours, and from another disk" "goes on Another pool" "$(_fresh '222 zroot da0p3' 222) $(_fresh $'111 zroot ada1p3\n222 zroot da0p3' 111)"
assert_eq "the same pool is imported already" "zfs mount" "$(_mount zfs 222 -)"
assert_eq "another pool with this name is imported: stops" "Another pool" "$(_mount zfs 999 -)"
assert_eq "…and does not count as ours, or it would be exported on the way out" "ours=0" "$(cat "${T}/ours")"
assert_eq "somebody else's filesystem at the mount point: stops" "is mounted at" "$(_mount zfs 222 tank/data)"
assert_eq "…and it is not unmounted on the way out" "ours=0" "$(cat "${T}/ours")"
assert_eq "the target itself: goes on" "" "$(_mount zfs 222 zroot/ROOT/default)"
assert_eq "…and that one is ours" "ours=1" "$(cat "${T}/ours")"
assert_eq "the import failed: nothing is ours to export on the way out" "ours=0" "$(IMPORT_FAILS=1 _mount zfs - - >/dev/null; cat "${T}/ours")"
assert_eq "UFS: checked, then mounted" "fsck_ufs -f,mount /dev/da0p2" "$(_mount ufs - -)"
assert_eq "…and nobody is asked about every repair" "fsck_ufs -f -y /dev/da0p2" "$(grep fsck "${T}/calls")"
assert_eq "UFS: two on one disk, the one it was found on, not the first" "fsck_ufs -f,mount /dev/da0p5" "$(PART=da0p5 _mount ufs - -)"
assert_eq "UFS: mounted already" "" "$(_mount ufs - /dev/da0p2)"
assert_eq "…by a run killed while it was read-only for a moment: written to again" "mount -u -o rw ${MOUNTPOINT}" "$(grep 'mount -u' "${T}/calls")"
assert_eq "UFS: something else is there: stops, before any fsck" "is mounted at" "$(_mount ufs - /dev/da9p1)"

echo "=== The same session ==="
_reset; mkdir -p "${T}/mnt/var/db"; cp -a "${D}/." "${T}/nothing" 2>/dev/null || true; _system killed vtbd1 "${STARTED}"; cp -a "${D}/killed/." "${T}/mnt/"
_there() { eval "mount() { echo \"mount \$*\" >> \"${T}/calls\"; if [[ \"\${1:-}\" == -p ]]; then echo \"$1 ${MOUNTPOINT} fs rw 0 0\"; fi; }"; }
assert_eq "killed, and the target is still mounted: nothing is imported" "keep=1 disk=da3 host=box-killed done=bsdinstall,gpu pool= |" "$( ( _there /dev/da3p2; _resume ) ) |$(grep 'zpool import -' "${T}/calls" || true)"
assert_eq "still mounted, and the settings do not name the filesystem: what is mounted" "ufs zfs" "$(
    _fs() { ( _there "$1"; _disk_of_pool() { echo da3; }; unset FS_PROFILE; resume_interrupted >/dev/null 2>&1; echo "${FS_PROFILE:-unset}" ); }; echo "$(_fs /dev/da3p2) $(_fs zroot/ROOT/default)")"
assert_eq "a checkpoint that is a link does not count" "no" "$(mkdir -p "${T}/l/var/db/freebsd-installer/checkpoints"; echo x > "${T}/l/var/db/freebsd-installer/freebsd-installer.conf"; ln -s /etc/passwd "${T}/l/var/db/freebsd-installer/checkpoints/bsdinstall"; has_progress "${T}/l" && echo yes || echo no)"
assert_eq "still mounted, the second UFS of the disk: that one" "da3p5" "$( ( _there /dev/da3p5; resume_interrupted >/dev/null 2>&1; echo "${RESUME_ROOT_PART}" ) )"
assert_eq "still mounted, because the installation is still running: hands off" "yes" "$([[ "$( _there /dev/da3p2; RUNNING=1 _resume )" == *"still running"*"pkg (4711)"* ]] && echo yes || echo no)"
# Waiting at a question it has nothing open there
assert_eq "still running, and just waiting for an answer: hands off" "yes" "$( _there /dev/da3p2; sleep 30 & _pid=$!; echo "${_pid}" > "${T}/pid"; INSTALLER_PID_FILE="${T}/pid"; ps() { echo "bash ./install.sh --install"; }
    [[ "$(_resume)" == *"still running"*"install.sh (${_pid})"* ]] && echo yes || echo no; kill "${_pid}")"
assert_eq "a number that is ours, somebody else's by now, or nobody's" "keep=1 keep=1 keep=1" "$( _there /dev/da3p2; INSTALLER_PID_FILE="${T}/pid"; ps() { echo "bash install.sh --resume"; }; echo $$ > "${T}/pid"; _resume | cut -d' ' -f1 | tr '\n' ' '
    ps() { echo "vim notes"; }; echo "${PPID}" > "${T}/pid"; _resume | cut -d' ' -f1 | tr '\n' ' '; echo 999999999 > "${T}/pid"; _resume | cut -d' ' -f1)"
assert_eq "the same files, but nothing is mounted there: not a system" "No interrupted installation" "$(_resume | cut -c1-27)"
_reset; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; printf "TARGET_DISK='da7'\n" > "${CONFIG_FILE}"; chmod 600 "${CONFIG_FILE}"
assert_eq "stopped before the first mount: --install goes on with that, not this" "The base system was installed in this session, and then never mounted. Go on with ./install.sh --install" "$(_resume | cut -c1-104)"
chmod 777 "${CHECKPOINT_DIR}"
assert_eq "checkpoints that anybody could have made are not used" "no" "$(is_own_dir "${CHECKPOINT_DIR}" && echo yes || echo no)"

echo "=== Somebody at the keyboard is asked, before anything is written ==="
# _asked <answer> — the last lines of install.sh --resume with the phases replaced
_asked() {
    (
        _reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"
        eval "resume_mode() { $(sed -n '/^        resume)$/,/^            ;;$/p' "${SCRIPT_DIR}/install.sh" | sed '1d;$d') ; }"
        CONFIG_GIVEN=0 NON_INTERACTIVE=0; is_root() { return 0; }; init_dialog() { :; }; deserialize_detected_oses() { :; }; finalize_config() { :; }
        dialog_yesno() { echo "asked: $2" | grep -o 'asked\|vtbd1\|box-111' | paste -sd' ' -; return "$1"; }; eval "$(declare -f dialog_yesno | sed "s/return \"\$1\"/return $1/")"
        screen_progress() { echo phases; }; run_post_install() { :; }
        resume_mode 2>"${T}/out"
    ) | paste -sd' ' - || true
}
assert_eq "Yes: goes on" "asked vtbd1 box-111 phases" "$(_asked 0)"
assert_eq "No: stops" "asked vtbd1 box-111" "$(_asked 1)"
assert_eq "Esc: stops" "asked vtbd1 box-111" "$(_asked 128)"

echo "=== --resume never partitions ==="
assert_eq "the phase that would refuses" "yes" "$( ( _KEEP_DISK=1 TARGET_DISK=da0; bsdinstall_run() { echo WIPED; }; _phase_bsdinstall ) > "${T}/out" 2>&1 || true; grep -q 'never partitions' "${T}/out" && ! grep -q WIPED "${T}/out" && echo yes || echo no)"
# _phases <keep> — which phases run, and whether there was a question
_phases() {
    (
        _KEEP_DISK="$1"; _reset; mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall" "${CHECKPOINT_DIR}/gpu"
        validate_config() { :; }; maybe_exec() { :; }; dialog_yesno() { echo QUESTION; return 1; }
        may_be_erased() { :; }      # tests/test_refusal.sh
        NON_INTERACTIVE=0; _target_is_there() { :; }      # tests/test_interrupted.sh
        for f in preflight_checks bsdinstall_run gpu_install desktop_install device_quirks_apply laptop_setup_apply install_extras system_finalize; do eval "${f}() { echo ${f}; }"; done
        bsdinstall_mount_target() { echo mount; }; TARGET_DISK=da0
        screen_progress 2>/dev/null | paste -sd' ' -
    )
}
assert_eq "goes on without the question whose No wipes the disk" "preflight_checks mount desktop_install device_quirks_apply laptop_setup_apply install_extras system_finalize" "$(_phases 1)"
assert_eq "without --resume the question is there, and No starts over" "QUESTION preflight_checks bsdinstall_run mount gpu_install desktop_install device_quirks_apply laptop_setup_apply install_extras system_finalize" "$(_phases 0)"

echo "=== What is kept on the disk ==="
_reset; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"
( TARGET_DISK=da0 HOSTNAME=box ROOT_PASSWORD_HASH='$6$a$b'; save_progress_on_target >/dev/null 2>&1; checkpoint_set gpu >/dev/null 2>&1; echo "${CHECKPOINT_DIR}" > "${T}/where" )
_kept="${T}/mnt/var/db/freebsd-installer"
assert_eq "from the first mount on, under a fixed name" "checkpoints/bsdinstall checkpoints/gpu freebsd-installer.conf" "$(cd "${_kept}" && find . -type f | sed 's|^\./||' | sort | paste -sd' ' -)"
assert_eq "for root only" "drwx------ -rw-------" "$(command ls -ld "${_kept}" "${_kept}/freebsd-installer.conf" | cut -c1-10 | paste -sd' ' -)"
assert_eq "which is what --resume looks for" "yes" "$(has_progress "${T}/mnt" && echo yes || echo no)"
touch "${_kept}/checkpoints/finalize"
assert_eq "finalized, but not cleaned up yet: still something to do" "yes" "$(has_progress "${T}/mnt" && echo yes || echo no)"
forget_progress_on_target
assert_eq "a finished system keeps no copy of the hashes" "" "$(command ls "${T}/mnt/var/db")"

echo "=== A finished phase is on the disk before it is called finished ==="
# _finish <profile> [remount refused] — what checkpoint_set does, in order
_finish() {
    (
        _reset; FS_PROFILE="$1" ZFS_POOL_NAME=zroot CHECKPOINT_DIR="${T}/mnt/var/db/freebsd-installer/checkpoints"; mkdir -p "${T}/mnt/etc" "${T}/mnt/var/db/pkg" "${CHECKPOINT_DIR}"
        echo one > "${T}/mnt/etc/rc.conf"; echo db > "${T}/mnt/var/db/pkg/local.sqlite"; busy="${2:-}"
        echo before > "${CHECKPOINT_DIR}/../state-1-1.tar"; : > "${T}/order"
        _seen() { echo "$1$([[ -f "${CHECKPOINT_DIR}/gpu" ]] && echo +mark)$([[ -f "${CHECKPOINT_DIR}/../state-1-1.tar" ]] && echo +old)$(compgen -G "${CHECKPOINT_DIR}/../state-[2-9]*.tar" >/dev/null && echo +new)" >> "${T}/order"; }
        _state_sum() { if [[ "$1" == *new.tar ]]; then echo 2-2; else echo 1-1; fi; }
        mount() { [[ -z "${busy}" ]] || return 1; _seen "$3"; }; zpool() { _seen "$*"; }; sync() { _seen sync; }; sleep() { :; }
        mkdir -p "${T}/bin"; cat > "${T}/bin/fsync" <<'SH'     # called by find, so it has to be a program
#!/usr/bin/env bash
seen="fsync:"; for f in etc/rc.conf var/db/pkg/local.sqlite var/db/pkg; do if [[ " $* " == *" ${T}/mnt/${f} "* ]]; then seen+="${f##*/},"; fi; done
if [[ " $* " == *"/checkpoints/gpu "* ]]; then seen+="+mark"; fi; if [[ " $* " == *"/state-1-1.tar "* ]]; then seen+="+old"; fi; if [[ " $* " == *"/state-2-2.tar "* ]]; then seen+="+new"; fi
echo "${seen}" >> "${T}/order"
SH
        chmod +x "${T}/bin/fsync"; PATH="${T}/bin:${PATH}"; export T PATH
        checkpoint_set gpu >/dev/null 2>&1; paste -sd' ' "${T}/order"
    )
}
# Each step waits for the one before: a copy of the state may never tell of packages that are
# not on the disk yet, there is a whole copy at every moment, and the mark comes last
assert_eq "UFS: packages, new copy, old copy, mark; sync alone does not wait there" "ro+old rw+old ro+old+new rw+old+new ro+new rw+new ro+mark+new rw+mark+new" "$(_finish ufs)"
# Measured on UFS: of 40 files sync saved none, also three times and after a while, fsync all
assert_eq "UFS with a file open for writing: every file and directory by itself" "fsync:rc.conf,local.sqlite,pkg,+old fsync:rc.conf,local.sqlite,pkg,+old+new fsync:rc.conf,local.sqlite,pkg,+new fsync:rc.conf,local.sqlite,pkg,+mark+new" "$(_finish ufs busy)"
assert_eq "ZFS: the pool is told to write" "sync zroot+old sync zroot+old+new sync zroot+new sync zroot+mark+new" "$(_finish zfs)"
assert_eq "in /tmp of the medium: nothing of that" "" "$(_reset; mkdir -m 700 "${CHECKPOINT_DIR}"; FS_PROFILE=ufs; mount() { echo mount; }; checkpoint_set gpu 2>/dev/null)"

echo "=== UFS after a power cut: back to the last finished phase ==="
_reset; ( FS_PROFILE=ufs; mkdir -p "${T}/mnt/etc" "${T}/mnt/usr/local/etc" "${T}/mnt/var/db/pkg" "${T}/mnt/boot"; umount() { :; }; mount() { :; }
    echo 'sshd_enable="YES"' > "${T}/mnt/etc/rc.conf"; echo good > "${T}/mnt/var/db/pkg/local.sqlite"; echo x > "${T}/mnt/boot/loader.conf"; echo y > "${T}/mnt/usr/local/etc/pkg.conf"
    TARGET_DISK=da0; save_progress_on_target; checkpoint_set gpu ) >/dev/null 2>&1
assert_eq "the copy has the hashes in it: for root only" "-rw-------" "$(command ls -l "${_kept}"/state*.tar | cut -c1-10)"
: > "${T}/mnt/etc/rc.conf"; echo damaged > "${T}/mnt/var/db/pkg/local.sqlite"; echo hot > "${T}/mnt/var/db/pkg/local.sqlite-journal"; echo new > "${T}/mnt/etc/new"
: > "${T}/mnt/boot/loader.conf"; : > "${T}/mnt/usr/local/etc/doas.conf"; : > "${T}/mnt/usr/local/etc/pkg.conf"
_state() { echo "$(cat "${T}/mnt/etc/rc.conf") $(cat "${T}/mnt/var/db/pkg/local.sqlite") $(command ls "${T}/mnt/var/db/pkg" | wc -l | tr -d ' ')"; }
( FS_PROFILE=ufs _KEEP_DISK=0; restore_state ) >/dev/null 2>&1
assert_eq "not outside --resume" " damaged 2" "$(_state)"
( FS_PROFILE=zfs _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "on ZFS as well: its database is on the disk before the files it tells of are" 'sshd_enable="YES" good 1' "$(_state)"
: > "${T}/mnt/etc/rc.conf"; echo damaged > "${T}/mnt/var/db/pkg/local.sqlite"; echo hot > "${T}/mnt/var/db/pkg/local.sqlite-journal"; echo new > "${T}/mnt/etc/new"
( FS_PROFILE=ufs _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "settings and package database; its journal would undo that" 'sshd_enable="YES" good 1' "$(_state)"
assert_eq "…of the loader and the packages too, and nothing empty is left there" "x y gone" "$(cat "${T}/mnt/boot/loader.conf" "${T}/mnt/usr/local/etc/pkg.conf" | paste -sd' ' -) $([[ -e "${T}/mnt/usr/local/etc/doas.conf" ]] && echo there || echo gone)"
assert_eq "a file the phase that was cut off has left: gone, the package would keep an empty one" "gone" "$([[ -e "${T}/mnt/etc/new" ]] && echo there || echo gone)"
echo "nameserver 1.1.1.1" > "${T}/mnt/etc/resolv.conf"; ( FS_PROFILE=ufs; mount() { :; }; save_state; echo "nameserver 9.9.9.9" > "${T}/mnt/etc/resolv.conf"; _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "the name servers are those of today" "nameserver 9.9.9.9" "$(cat "${T}/mnt/etc/resolv.conf")"
mkdir "${T}/elsewhere"; echo keep > "${T}/elsewhere/file"; ln -s "${T}/elsewhere" "${T}/mnt/etc/link"; ( FS_PROFILE=ufs _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "a link is removed, not what it leads to" "keep no" "$(cat "${T}/elsewhere/file") $([[ -L "${T}/mnt/etc/link" ]] && echo yes || echo no)"
assert_eq "no copy could be made: a warning, the phase is still done, and no older copy to go back to" "0 marked none" "$(
    cp -a "${_kept}" "${T}/kept.bak"; ( FS_PROFILE=ufs CHECKPOINT_DIR="${_kept}/checkpoints"; mount() { :; }; tar() { return 1; }; checkpoint_set extras ) >/dev/null 2>&1; rc=$?
    echo "${rc} $([[ -f "${_kept}/checkpoints/extras" ]] && echo marked) $(compgen -G "${_kept}/state*" >/dev/null && echo old || echo none)"; rm -rf "${_kept}"; mv "${T}/kept.bak" "${_kept}")"
# _broken <what happens to the copy> — is /etc still there after --resume?
_broken() {
    cp -a "${_kept}" "${T}/kept.bak"; echo mine > "${T}/mnt/etc/only-here"
    ( cd "${_kept}"; eval "$1" ); ( set -Eeuo pipefail; shopt -s inherit_errexit; FS_PROFILE=ufs _KEEP_DISK=1; restore_state ) > "${T}/out" 2>&1; local rc=$?
    echo "${rc} $(cat "${T}/mnt/etc/only-here" 2>/dev/null || echo deleted) $(grep -o 'is damaged' "${T}/out" | head -1)"; rm -rf "${_kept}" "${T}/mnt/etc/only-here"; mv "${T}/kept.bak" "${_kept}"
}
assert_eq "a copy cut short: nothing is deleted because of it, and it says so" "0 mine is damaged" "$(_broken 'f=$(ls state*.tar); head -c 3000 "${f}" > x; cat x > "${f}"; rm x')"
assert_eq "…the same with zeros in it" "0 mine is damaged" "$(_broken 'f=$(ls state*.tar); n=$(wc -c < "${f}"); head -c "${n}" /dev/zero > x; cat x > "${f}"; rm x')"
assert_eq "…and with a link in its place" "0 mine is damaged" "$(_broken 'f=$(ls state*.tar); mv "${f}" ../moved.tar; ln -s ../moved.tar "${f}"')"
assert_eq "a file that cannot be deleted does not end it" "0" "$(echo x > "${T}/mnt/etc/fixed"; ( set -Eeuo pipefail; FS_PROFILE=ufs _KEEP_DISK=1; rm() { [[ "$*" != *fixed* ]] && command rm "$@"; }; restore_state ) >/dev/null 2>&1; echo $?)"
rm -f "${T}/mnt/etc/fixed"
( FS_PROFILE=ufs; mount() { :; }; echo two > "${T}/mnt/etc/second"; save_state ) >/dev/null 2>&1
assert_eq "one copy at a time" "1" "$(compgen -G "${_kept}/state*" | wc -l | tr -d ' ')"
# No package yet when the copy was made: then no database is what there was
( cp -a "${_kept}" "${T}/kept.bak"; mv "${T}/mnt/var/db/pkg/local.sqlite" "${T}/db.bak"; FS_PROFILE=ufs; mount() { :; }; save_state; echo half > "${T}/mnt/var/db/pkg/local.sqlite"; echo hot > "${T}/mnt/var/db/pkg/local.sqlite-journal"; _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "a database newer than the copy goes together with its journal" "" "$(command ls "${T}/mnt/var/db/pkg")"
rm -rf "${_kept}"; mv "${T}/kept.bak" "${_kept}"; mv "${T}/db.bak" "${T}/mnt/var/db/pkg/local.sqlite"
# Names and links that lead out of the new system
mkdir -p "${T}/mnt/etc/a"$'\n'".." "${T}/outside/etc"; echo mine > "${T}/etc-live"; mkdir -p "${T}/mnt/etc/a"$'\n'"../.."; touch "${T}/mnt/etc/a"$'\n'"../etc-live" 2>/dev/null
mv "${T}/mnt/usr/local" "${T}/local.bak"; echo mine > "${T}/outside/etc/foreign"; ln -s "${T}/outside" "${T}/mnt/usr/local"; ( FS_PROFILE=ufs _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "nothing outside of the new system is deleted" "mine mine" "$(cat "${T}/etc-live" 2>/dev/null || echo deleted) $(cat "${T}/outside/etc/foreign" 2>/dev/null || echo deleted)"
rm "${T}/mnt/usr/local"; mv "${T}/local.bak" "${T}/mnt/usr/local"; rm -rf "${T}/mnt/etc/a"$'\n'".."
echo "=== Started between the power cut and --resume ==="
# _used <seed written by that start, or nothing> — what becomes of the settings made in it
_used() {
    ( FS_PROFILE=ufs; mount() { :; }; echo seed > "${T}/mnt/entropy"; echo 'a=1' > "${T}/mnt/etc/rc.conf"; save_state; mkdir -p "${T}/mnt/root"; rm -f "${T}/mnt/root/"*
      echo 'a=2' > "${T}/mnt/etc/rc.conf"; echo net > "${T}/mnt/etc/wpa_supplicant.conf"; if [[ -n "${1:-}" ]]; then echo "$1" > "${T}/mnt/entropy"; fi
      _was_started "${T}/mnt" && echo -n "started "; _KEEP_DISK=1; restore_state >/dev/null 2>&1
      local kept; kept=$(compgen -G "${T}/mnt/root/before-resume-*.tar") || true
      echo "$(cat "${T}/mnt/etc/rc.conf") $([[ -z "${kept}" ]] && echo nothing || echo "$(tar -xOf "${kept}" etc/rc.conf) $(tar -xOf "${kept}" etc/wpa_supplicant.conf) $(command ls -l "${kept}" | cut -c1-10)")" )
}
assert_eq "not started: nothing to keep" "a=1 nothing" "$(_used)"
assert_eq "started: what was set up in it is kept, for root only" "started a=1 a=2 net -rw-------" "$(_used other)"
# _no_aside <what is wrong> — what happens to the settings when there is no way to keep them
_no_aside() {
    ( FS_PROFILE=ufs; mount() { :; }; echo seed > "${T}/mnt/entropy"; echo 'a=1' > "${T}/mnt/etc/rc.conf"; save_state; mkdir -p "${T}/mnt/root"; rm -f "${T}/mnt/root/"*
      echo 'a=2' > "${T}/mnt/etc/rc.conf"; echo other > "${T}/mnt/entropy"; _KEEP_DISK=1
      case "$1" in full) tar() { if [[ "$*" == *before-resume* ]]; then echo "half of it" > "${T}/mnt/root/$(grep -oE 'before-resume-[^ ]*' <<< "$*" | head -1)"; return 1; fi; command tar "$@"; }; try() { shift; "$@" || true; } ;; damaged) for f in "${_kept}"/state-*.tar; do echo x >> "${f}"; done ;; esac
      restore_state ) >/dev/null 2>&1 || echo -n "stops "
    echo "$(cat "${T}/mnt/etc/rc.conf") $(compgen -G "${T}/mnt/root/before-resume-*" | wc -l | tr -d ' ')"
}
assert_eq "they cannot be kept, and somebody has chosen to continue: not over them" "stops a=2 0" "$(_no_aside full)"
assert_eq "there is nothing to go back to: nothing is put aside either" "a=2 0" "$(_no_aside damaged)"
( FS_PROFILE=ufs; mount() { :; }; save_state ) >/dev/null 2>&1
_reset; _ufs da0p2 da0 "${STARTED} finalize"; echo new > "${D}/da0p2/entropy"; echo "1 2" > "${D}/da0p2/var/db/freebsd-installer/boot-seed"
assert_eq "every phase is done: nothing will go back, so nobody is told it will" "0" "$( ( resume_interrupted >/dev/null 2>&1; echo "${RESUME_WAS_STARTED}" ) )"
_reset; ( FS_PROFILE=ufs; mkdir -p "${T}/mnt/etc" "${T}/mnt/var/db/pkg" "${T}/mnt/usr/local/etc" "${T}/mnt/boot"; mount() { :; }; TARGET_DISK=da0; save_progress_on_target ) >/dev/null 2>&1
assert_eq "and the question says so before anybody answers" "2" "$(sed -n '/^        resume)$/,/^            ;;$/p' "${SCRIPT_DIR}/install.sh" | grep -c 'RESUME_WAS_STARTED\|before-resume')"
_reset; _ufs da0p2 da0 "${STARTED}"; echo new > "${D}/da0p2/entropy"; echo "1 2" > "${D}/da0p2/var/db/freebsd-installer/boot-seed"
assert_eq "found out during the look at the disk" "1" "$( ( resume_interrupted >/dev/null 2>&1; echo "${RESUME_WAS_STARTED}" ) )"

echo "=== Stopped by somebody, not by a power cut ==="
# _stopped <how it ended: clean, killed, started, early> — what is left of a repair made in between
_stopped() {
    ( _reset; FS_PROFILE=ufs; mount() { :; }; umount() { :; }; mkdir -p "${T}/mnt/etc" "${T}/mnt/var/db/pkg" "${T}/mnt/root"; echo seed > "${T}/mnt/entropy"
      echo base > "${T}/mnt/var/db/pkg/local.sqlite"; echo a=1 > "${T}/mnt/etc/rc.conf"; TARGET_DISK=da0; touch "${T}/cp" 2>/dev/null; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; save_progress_on_target
      echo "base kde" > "${T}/mnt/var/db/pkg/local.sqlite"
      # early: this run was cut off, and the next one is stopped before it has gone back
      case "$1" in killed) ;; early) _WHOLE=0; note_clean_stop ;; *) note_clean_stop ;; esac
      echo a=2 > "${T}/mnt/etc/rc.conf"; echo proxy > "${T}/mnt/etc/hosts"; if [[ "$1" == started ]]; then echo other > "${T}/mnt/entropy"; fi
      _KEEP_DISK=1; restore_state; save_progress_on_target ) >/dev/null 2>&1
    echo "$(cat "${T}/mnt/etc/rc.conf") $(cat "${T}/mnt/etc/hosts" 2>/dev/null || echo -) $(cat "${T}/mnt/var/db/pkg/local.sqlite")$([[ -e "${_kept}/stopped" ]] && echo " still marked")"
}
assert_eq "everything was on the disk: a repair made by hand stays, and so do the packages" "a=2 proxy base kde" "$(_stopped clean)"
assert_eq "killed or cut off: back to the last finished phase" "a=1 - base" "$(_stopped killed)"
assert_eq "stopped, and then started: it may have been cut off in between" "a=1 - base" "$(_stopped started)"
assert_eq "cut off, and --resume stopped before it had gone back: that is still to be done" "a=1 - base" "$(_stopped early)"
assert_eq "whole only once this run has written the state itself" "0 1" "$( ( _reset; FS_PROFILE=ufs; mount() { :; }; mkdir -p "${T}/mnt/etc"; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; a="${_WHOLE}"; save_progress_on_target >/dev/null 2>&1; echo "${a} ${_WHOLE}" ) )"
assert_eq "the note is gone as soon as the phases go on" "no" "$( ( _reset; FS_PROFILE=ufs; mount() { :; }; mkdir -p "${T}/mnt/etc" "${_kept}/checkpoints"; CHECKPOINT_DIR="${_kept}/checkpoints"; touch "${_kept}/stopped"; save_progress_on_target >/dev/null 2>&1; [[ -e "${_kept}/stopped" ]] && echo yes || echo no ) )"
assert_eq "noted on the way out, before it is unmounted" "note_clean_stop chroot_teardown" "$(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -oE 'note_clean_stop|chroot_teardown' | paste -sd' ' -)"

echo "=== The settings on the disk are the only ones ==="
assert_eq "replaced only once the new ones are written, and not at all for nothing" "ro:one+new two / one" "$(
    _reset; mkdir -p "${T}/mnt/etc" "${_kept}/checkpoints"; ( FS_PROFILE=ufs CHECKPOINT_DIR="${_kept}/checkpoints"; config_save() { echo "${WHAT}" > "$1"; }; save_state() { :; }
    mount() { echo -n "$3:$(cat "${_kept}/freebsd-installer.conf")$([[ -s "${_kept}/new.conf" ]] && echo +new) "; }; echo one > "${_kept}/freebsd-installer.conf"
    WHAT=two save_progress_on_target; echo -n "$(cat "${_kept}/freebsd-installer.conf") / "; echo one > "${_kept}/freebsd-installer.conf"; WHAT=one save_progress_on_target; cat "${_kept}/freebsd-installer.conf" ) 2>/dev/null)"
_reset; ( FS_PROFILE=ufs; mkdir -p "${T}/mnt/etc" "${T}/mnt/var/db/pkg"; mount() { :; }; echo good > "${T}/mnt/var/db/pkg/local.sqlite"; TARGET_DISK=da0; save_progress_on_target ) >/dev/null 2>&1

touch "${_kept}/checkpoints/finalize"; echo later > "${T}/mnt/etc/rc.conf"; ( FS_PROFILE=ufs _KEEP_DISK=1; restore_state ) >/dev/null 2>&1
assert_eq "a system that is finished is not taken back" "later" "$(cat "${T}/mnt/etc/rc.conf")"
assert_eq "restored before the state is saved again" "restore_state save_progress_on_target" "$(declare -f _phase_mount_target | grep -oE 'restore_state|save_progress_on_target' | paste -sd' ' -)"

echo "=== \"Go on where it stopped?\" in the same session ==="
# _again <answer: 0 yes, 1 no, 128 Esc> — what is left of the progress, and whether the phases start
_again() {
    ( _reset; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; source "${SCRIPT_DIR}/tui/progress.sh"; _KEEP_DISK=0 answer="$1"
      may_be_erased() { :; }; _use_base_settings() { :; }; NON_INTERACTIVE=0      # tests/test_refusal.sh, test_interrupted.sh
      validate_config() { :; }; dialog_yesno() { return "${answer}"; }; _run_phase() { if [[ "$1" == bsdinstall ]]; then echo -n "$([[ -f "${CHECKPOINT_DIR}/bsdinstall" ]] && echo skip || echo wipe) "; fi; }
      screen_progress 2>/dev/null ) || echo -n "stops "
    [[ -f "${CHECKPOINT_DIR}/bsdinstall" ]] && echo kept || echo gone
}
assert_eq "yes, no" "skip kept wipe gone" "$(_again 0) $(_again 1)"
assert_eq "Esc is not a no: that would wipe the disk" "stops kept" "$(_again 128)"
# _plain <key> — the plain question, for a terminal that gum cannot cope with
_plain() {
    ( DIALOG_CMD=gum; gum() { return 1; }; _gum_drain_tty() { :; }; _gum_backtitle() { :; }; _gum_style_box() { :; }; stty() { :; }; _gum_time_ms() { echo 0; }
      n=0; key="$1"; read() { if [[ "$*" == *-t* ]]; then return 1; fi; n=$(( n + 1 )); if [[ ${n} -gt 1 ]]; then echo again; exit; fi; _key="${key}"; }
      eval "$(declare -f dialog_yesno | sed 's|/dev/tty|/dev/null|g')"      # there may be no terminal here
      dialog_yesno T x 2>/dev/null; echo $? ) | tail -1
}
# _late <answer of the terminal behind the ESC> — it came late, then "y" was pressed
_late() {
    ( DIALOG_CMD=gum; gum() { return 1; }; _gum_drain_tty() { :; }; _gum_backtitle() { :; }; _gum_style_box() { :; }; stty() { :; }; _gum_time_ms() { echo 0; }
      n=0; rest="$1"; read() { n=$(( n + 1 )); case "$*" in *-t*) local want="${1#-rsn}"; eval "${*: -1}=\${rest:0:\${want}}"; rest="${rest:${want}}"; return 0 ;; esac
        if [[ ${n} -eq 1 ]]; then _key=$'\e'; elif [[ -n "${rest}" ]]; then _key="${rest:0:1}"; rest="${rest:1}"; else _key=y; fi; }
      eval "$(declare -f dialog_yesno | sed 's|/dev/tty|/dev/null|g')"; dialog_yesno T x 2>/dev/null; echo $? ) | tail -1
}
assert_eq "what the terminal itself answers is not a key" "0 0" "$(_late '[3;1R') $(_late $']11;rgb:ffff/ffff/ffff\e\\')"
assert_eq "the plain question: yes, no, Esc; for Enter alone it asks again" "0 1 128 again" "$(_plain y) $(_plain n) $(_plain $'\e') $(_plain "")"

echo "=== A dry run is not progress ==="
_dry=$(cd "${T}" && TMPDIR="${T}/tmp" CHECKPOINT_DIR="${T}/real-progress" bash -c 'dir="$1"; shift
    eval "$(sed "/^main \"\$@\"/d; s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"${dir}\"|" "${dir}/install.sh")"; trap - EXIT INT TERM ERR
    DRY_RUN=1; own_dry_run_dir; checkpoint_set bsdinstall >/dev/null 2>&1; [[ -f "${CHECKPOINT_DIR}/bsdinstall" ]] && echo -n "inside "; remove_dry_run_dir; [[ -e "${CHECKPOINT_DIR}" ]] || echo gone' _ "${SCRIPT_DIR}" 2>/dev/null) || true
assert_eq "its phases are marked in a directory of its own, deleted at the end" "inside gone no" "${_dry} $([[ -e "${T}/real-progress" ]] && echo yes || echo no)"
assert_eq "…set up before anything is marked, taken away in the exit trap" "1 1" "$(sed -n '/^main()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c own_dry_run_dir) $(sed -n '/^cleanup()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c remove_dry_run_dir)"

echo "=== The way out ==="
_out=$(cd "${T}" && bash -c 'dir="$1"; T="$2"; shift 2
    eval "$(sed "/^main \"\$@\"/d; s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"${dir}\"|" "${dir}/install.sh")"; trap - EXIT INT TERM ERR
    zpool() { echo "zpool $*"; }; umount() { :; }; mkdir -p "${T}/copy" "${T}/look"; touch "${T}/copy/freebsd-installer.conf"; _RESUME_COPY="${T}/copy" _PROBE_DIR="${T}/look" _PROBE_POOL=look_1
    cleanup 2>/dev/null; [[ -e "${T}/copy" ]] || echo "no hashes"' _ "${SCRIPT_DIR}" "${T}" 2>/dev/null | paste -sd'|' -) || true
assert_eq "the pool that was looked at is let go, the copy with the hashes deleted" "zpool export -f look_1|no hashes" "${_out}"
# _strangers <mode> [owner] — do checkpoints in /tmp that anybody could have made count?
_strangers() {
    ( _reset; mkdir -m "$1" "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"; _KEEP_DISK=0 NON_INTERACTIVE=0; _use_base_settings() { :; }; owner="${2:-}"; validate_config() { :; }; dialog_yesno() { echo -n "asked "; return 0; }
      if [[ -n "${owner}" ]]; then command() { if [[ "$1" == ls ]]; then builtin command "$@" | sed "s/ $(id -u) / ${owner} /"; else builtin command "$@"; fi; }; fi
      _run_phase() { if [[ "$1" == bsdinstall ]]; then [[ -f "${CHECKPOINT_DIR}/bsdinstall" ]] && echo skipped || echo "not skipped"; fi; }; screen_progress 2>/dev/null )
}
assert_eq "ours; writable for all; of somebody else" "asked skipped / not skipped / not skipped" "$(_strangers 700) / $(_strangers 777) / $(_strangers 700 4242)"

assert_eq "whatever the umask of root is: a directory of our own is ours" "yes yes" "$( ( umask 000; _reset; checkpoint_set gpu >/dev/null 2>&1; is_own_dir "${CHECKPOINT_DIR}" && echo -n "yes "
    _reset; _pool 111 zroot vtbd1p3 vtbd1 "${STARTED}"; resume_interrupted >/dev/null 2>&1; is_own_dir "${CHECKPOINT_DIR}" && echo yes ) )"

echo "=== What stays behind ==="
assert_eq "on UFS the hashes are gone for good only once that is written" "ro rw" "$(_reset; mkdir -p "${T}/mnt/var/db/freebsd-installer"; : > "${T}/order"; FS_PROFILE=ufs; mount() { echo "$3" >> "${T}/order"; }; sync() { :; }; forget_progress_on_target; paste -sd' ' "${T}/order")"
# bectl keeps a copy of the system as it is at that moment, for good
assert_eq "the baseline is made after the progress is gone, or it would keep the hashes" "forget_progress_on_target create_baseline_be chroot_teardown" \
    "$(sed -n '/^run_post_install()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -oE '^ *(forget_progress_on_target|create_baseline_be|chroot_teardown)' | tr -d ' ' | paste -sd' ' -)"
assert_eq "…and nowhere before" "0" "$(sed -n '/^system_finalize()/,/^}/p' "${LIB_DIR}/system.sh" | grep -c baseline || true)"
_reset; mkdir -m 700 "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/bsdinstall"
( cp() { return 1; }; checkpoint_migrate_to_target ) >/dev/null 2>&1 || true
assert_eq "checkpoints that could not be copied are not deleted" "bsdinstall" "$(command ls "${CHECKPOINT_DIR}")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
