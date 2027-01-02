#!/usr/bin/env bash
# config.sh — Save/load configuration using ${VAR@Q} quoting
source "${LIB_DIR}/protection.sh"

# config_save — Serialize all CONFIG_VARS to a sourceable bash file
config_save() {
    local file="${1:-${CONFIG_FILE}}"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}"

    # A new file put in place of the old one. The old one may be somebody else's: it
    # would keep its owner, who could read the password hashes and change the rest.
    # mktemp makes it 0600.
    local new
    new=$(mktemp "${file}.XXXXXX") || return 1
    {
        echo "#!/usr/bin/env bash"
        echo "# FreeBSD TUI Installer configuration"
        echo "# Generated: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo ""

        local var
        for var in "${CONFIG_VARS[@]}"; do
            if [[ -n "${!var+x}" ]]; then
                # Use ${VAR@Q} for safe quoting
                echo "${var}=${!var@Q}"
            fi
        done
        echo "# end"
    } > "${new}" || true
    # The last line is missing when there was no room for it. Half of the settings do not
    # replace the whole, and the hashes in them are not left behind.
    if [[ "$(tail -n 1 "${new}" 2>/dev/null)" != "# end" ]]; then
        rm -f "${new}"
        eerror "No room for ${file}"
        return 1
    fi
    mv -f "${new}" "${file}"

    einfo "Configuration saved to ${file}"
}

# _config_plain_lines <file> — Its assignments to known variables, safe to source
#
# The file can be somebody else's preset and the installer runs as root, so the value
# must be text and nothing else: what config_save writes ('…' and $'…'), "…" with
# nothing to expand in it, or a plain word. Checking the name alone let
# HOSTNAME="$(command)" through (void#40). Returns 1 when any line is not like that.
#
# Blank means space and tab here, not [[:space:]]: to bash a CR is part of the word, so
# after it "#" starts no comment. Comments are not passed on at all.
# Names of the options that the last file had and this version does not, for a window
_CONFIG_DROPPED=""
_config_plain_lines() {
    _CONFIG_DROPPED=""
    local file="$1" line name bad=0 line_num=0 off=""
    local q="'" value assignment
    value="([[:alnum:]_@%+=:,./^-]|\\\\${q}|${q}[^${q}]*${q}|[\$]${q}([^${q}\\\\]|\\\\.)*${q}|\"[^\"\$\`\\\\]*\")*"
    assignment="^[ "$'\t'"]*(export[ "$'\t'"]+)?([A-Z_][A-Z0-9_]*)=(${value})([ "$'\t'"]+#.*)?[ "$'\t'"]*\$"

    [[ -r "${file}" ]] || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        (( line_num++ )) || true
        line="${line%$'\r'}"     # a file saved on Windows
        if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then continue; fi

        name="${line#"${line%%[![:space:]]*}"}"
        if [[ "${name}" =~ ^export[[:space:]]+(.*)$ ]]; then name="${BASH_REMATCH[1]}"; fi
        name="${name%%[!A-Za-z0-9_]*}"
        if [[ " ${CONFIG_VARS[*]} " != *" ${name} "* ]]; then
            # An option of an older version that was off anyway is not worth a warning
            if [[ "${line#*=}" =~ ^(\'\'|\"\"|\'no\'|\"no\"|no)?[[:blank:]]*(#.*)?$ ]]; then
                if [[ "${name}" == ENABLE_* ]]; then off+=" ${name#ENABLE_}"; fi
                elog "Unknown variable at line ${line_num}: ${name}, not in use (skipping)"
            elif [[ -n "${off}" && " ${off} " == *" ${name%%_*} "* ]]; then     # X_SOMETHING after ENABLE_X=no
                elog "Unknown variable at line ${line_num}: ${name}, not in use (skipping)"
            else
                ewarn "Unknown variable at line ${line_num}: ${name} (skipping)"
                _CONFIG_DROPPED+="  ${name:-line ${line_num}}\n"
            fi
        elif [[ "${line}" =~ ${assignment} ]]; then
            # Half of the settings are not to pass for all of them
            printf '%s=%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" || { eerror "No room left in ${TMPDIR:-/tmp}"; return 1; }
        else
            eerror "Line ${line_num} of ${file}: the value of ${name} is not plain text. Write it in single quotes, without \$( ) and variables"
            bad=1
        fi
    done < "${file}"
    return "${bad}"
}

# _config_values_fit <plain lines> — Do the values stay text where they are used?
#
# Sizes are compared as numbers, and bash works those out, a command in an index
# included. The rest is put into the script for bsdinstall and into commands for the
# shell of the new system. So: digits, one plain word, or nothing a shell would act on.
# Free text (names of people, systems and devices) only has to stay on its line.
_config_values_fit() (
    bad=0
    # shellcheck disable=SC1090  # assignments of plain text only, and in a subshell
    source "$1"
    while IFS='=' read -r name _; do
        value="${!name}"
        # A word starting with "-" is an option to the package manager, another
        # repository for instance
        if [[ "${name}" =~ ^(EXTRA_PACKAGES|DESKTOP_EXTRAS|GPU_FW_FLAVORS|DRM_PKG)$ && " ${value}" == *[[:space:]]-* ]]; then
            eerror "${name} must not contain options, only names"
            bad=1; continue
        fi
        case "${name}" in
            SWAP_SIZE_MIB|ARC_MAX_BYTES)
                if [[ "${value}" =~ ^(0|[1-9][0-9]*)?$ ]]; then continue; fi
                eerror "${name} has to be a number" ;;
            *_PASSWORD_HASH)
                if [[ "${value}" =~ ^[]A-Za-z0-9./\$=,\!*_[-]*$ ]]; then continue; fi
                eerror "${name} has to be a password hash" ;;
            USERNAME|LOCALE_CLASS|ZFS_POOL_NAME|PRIV_TOOL)
                if [[ "${value}" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*)?$ ]]; then continue; fi
                eerror "${name} has to be one plain word" ;;
            TIMEZONE)     # copied from below zoneinfo: "../" would put any file into /etc/localtime
                if [[ "${value}" =~ ^([A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*)?$ ]]; then continue; fi
                eerror "${name} has to be a name like Europe/Warsaw" ;;
            TARGET_DISK|*_PARTITION)
                if [[ "${value}" =~ ^((/dev/)?[A-Za-z0-9_][A-Za-z0-9_./:@+=,-]*)?$ ]]; then continue; fi
                eerror "${name} has to be the name of a device" ;;
            FULLNAME|DETECTED_OSES_SERIALIZED|*_DEVICE_NAME|*_MODEL|UMPC_VENDOR|WIFI_VENDOR)
                if [[ "${value}" != *[$'\n\r']* ]]; then continue; fi
                eerror "${name} has to be a single line" ;;
            *)  if [[ "${value}" != *[][\$\`\"\\\'\;\&\|\<\>\(\)\{\}*?#[:cntrl:]]* ]]; then continue; fi
                eerror "${name} must not contain quotes, brackets, control characters or any of \$ \` \\ ; & | < > * ? #" ;;
        esac
        bad=1
    done < "$1"
    exit "${bad}"
)

# config_is_ours <file> — Was it put there by root, or by whoever runs this?
#
# The file of a fixed name in /tmp can be anybody's, and plain values are enough for harm:
# another disk, the hash of somebody else's password. sudo and doas say who has asked, so
# --configure as a user and then "sudo ./install.sh --install" works. ls, because every
# system has its own stat.
config_is_ours() {
    local mode owner asked="${SUDO_UID:-}"
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r mode _ owner _ <<< "$(command ls -ldn "$1" 2>/dev/null)" || return 1
    if [[ "${mode:5:1}" == "w" || "${mode:8:1}" == "w" ]]; then return 1; fi     # others can write to it
    if [[ -z "${asked}" && -n "${DOAS_USER:-}" ]]; then asked=$(id -u "${DOAS_USER}" 2>/dev/null) || asked=""; fi
    [[ "${owner}" == "0" || "${owner}" == "${EUID}" ]] || [[ "${EUID}" == "0" && -n "${asked}" && "${owner}" == "${asked}" ]]
}

# require_own_config — Stop at a config nobody has named and somebody else has written
#
# One that is not there stops it as well: let through, it could be put there by somebody
# else before config_load reads it.
require_own_config() {
    if [[ ! -e "${CONFIG_FILE}" && ! -L "${CONFIG_FILE}" ]]; then die "Configuration file not found: ${CONFIG_FILE}. Make one with ./install.sh --configure, or name yours with --config"; fi
    if config_is_ours "${CONFIG_FILE}"; then return 0; fi
    die "${CONFIG_FILE} was not written by root or by you, or others can change it. Nothing was changed. If it is the one you want, look into it and name it: ./install.sh --install --config ${CONFIG_FILE}"
}

# say_dropped_options <file> — After config_load: a window with what was chosen in an older
# version and is gone, or a slip of the pen. Nobody is there to close it in an unattended
# run, the warning is in the log.
say_dropped_options() {
    if [[ -z "${_CONFIG_DROPPED}" || "${NON_INTERACTIVE:-0}" == "1" ]]; then return 0; fi
    dialog_msgbox "Not in This Installer" "$1 is loaded, except for what this version does not have:\n\n${_CONFIG_DROPPED%\\n}" || true
}

# config_load — Load configuration from file
config_load() {
    local file="${1:-${CONFIG_FILE}}"

    if [[ ! -f "${file}" ]]; then
        eerror "Configuration file not found: ${file}"
        return 1
    fi

    # Only what has passed the check is sourced, and nothing of the file is taken when
    # a single line has not: half a configuration is worse than none.
    local safe_file
    safe_file=$(mktemp "${TMPDIR:-/tmp}/freebsd-config-safe.XXXXXX") || return 1
    if ! _config_plain_lines "${file}" > "${safe_file}" || ! _config_values_fit "${safe_file}"; then
        rm -f "${safe_file}"
        eerror "Nothing was loaded from ${file}"
        return 1
    fi
    # shellcheck disable=SC1090
    source "${safe_file}"
    rm -f "${safe_file}"

    einfo "Configuration loaded from ${file}"
}

# config_get — Get a config variable value (for external scripts)
config_get() {
    local var="$1"
    echo "${!var:-}"
}

# config_set — Set a config variable
config_set() {
    local var="$1" value="$2"

    # Validate variable name is in CONFIG_VARS
    local found=0
    local known_var
    for known_var in "${CONFIG_VARS[@]}"; do
        if [[ "${var}" == "${known_var}" ]]; then
            found=1
            break
        fi
    done

    if [[ ${found} -eq 0 ]]; then
        ewarn "Setting unknown config variable: ${var}"
    fi

    printf -v "${var}" '%s' "${value}"
    # Intentional indirect export of the variable *named* by ${var}.
    # shellcheck disable=SC2163
    export "${var}"
}

# config_dump — Print current configuration to stdout
config_dump() {
    local var
    for var in "${CONFIG_VARS[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            echo "${var}=${!var@Q}"
        fi
    done
}

# config_diff — Compare two config files, showing differences
config_diff() {
    local file1="$1" file2="$2"
    diff --unified=0 \
        <(sort "${file1}" | grep -v '^#' | grep -v '^$') \
        <(sort "${file2}" | grep -v '^#' | grep -v '^$') || true
}

# account_problem <USERNAME|FULLNAME|USER_GROUPS|KEYMAP> <value> — What the new system would
# not take, or take in another way than it was meant. Prints nothing when it is fine.
#
# The medium is the same base system: the accounts and groups that are there already. pw
# refused an unknown group after the disk had been erased, and again at every "retry". The
# name of an account that is there was taken, and its password replaced: that of root, too.
# Run from an installed FreeBSD there are more: its own users, which are no reason to refuse
# a name, and groups of its packages, which the new system does not have.
: "${BASE_ETC:=/etc}"
BASE_GROUPS=" wheel daemon kmem sys tty operator mail bin news man games ftp staff sshd smmsp mailnull guest video realtime idletime bind unbound proxy authpf _pflogd _dhcp uucp dialer network audit www u2f ntpd _ypldap hast tests nogroup nobody "
account_problem() {
    local group; local -a groups
    case "$1" in
        USERNAME)
            if [[ ${#2} -gt 32 || "$2" == -* ]]; then
                echo "A user name has 32 characters at most, and no '-' at the beginning."
            elif [[ -e "${BASE_ETC}/master.passwd" ]] && awk -F: '$3 < 1000 || $3 == 65534 { print $1 }' "${BASE_ETC}/passwd" | grep -qxF -- "$2"; then
                echo "'$2' is an account of the system itself. Choose another name."
            fi ;;
        FULLNAME)
            if [[ "$2" == *:* ]]; then echo "The full name cannot have a colon in it."; fi ;;
        USER_GROUPS)
            if [[ ! -e "${BASE_ETC}/master.passwd" ]]; then return 0; fi
            IFS=',' read -r -a groups <<< "${2// /}"
            for group in "${groups[@]}"; do
                if [[ -z "${group}" ]]; then continue; fi
                if [[ "${BASE_GROUPS}" != *" ${group} "* ]] || ! cut -d: -f1 "${BASE_ETC}/group" | grep -qxF -- "${group}"; then
                    echo "There is no group '${group}' on FreeBSD. Usual ones: wheel, operator, video."
                    return 0
                fi
            done ;;
        KEYMAP)
            if [[ -n "$2" && -d "${KEYMAP_DIR:-/usr/share/vt/keymaps}" && ! -f "${KEYMAP_DIR:-/usr/share/vt/keymaps}/${2%.kbd}.kbd" ]]; then
                echo "There is no keymap '$2' in ${KEYMAP_DIR:-/usr/share/vt/keymaps}."
            fi ;;
    esac
}

# validate_config — Check configuration consistency before installation
# Prints error messages to stdout. Returns 0 if valid, 1 if errors found.
# Non-fatal advisories (e.g. UFS has no boot environments) are emitted with
# ewarn and do NOT count toward the failure return code.
validate_config() {
    local -a errors=()

    # --- Required variables (must be non-empty) ---
    # FreeBSD set: no KERNEL_TYPE (single GENERIC kernel), no MIRROR_URL (dist
    # sets ship on the install media). FS_PROFILE replaces Void's FILESYSTEM.
    local -a required=(
        TARGET_DISK FS_PROFILE HOSTNAME TIMEZONE LOCALE
        "${ACCOUNT_VARS[@]}"
    )
    local var
    for var in "${required[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            errors+=("${var} is required but not set")
        fi
    done

    # --- Enum validation (only check if non-empty) ---
    # Filesystem profile drives the whole partition/boot story: zfs gets a pool
    # + boot environments, ufs is a plain GPT+UFS root.
    if [[ -n "${FS_PROFILE:-}" ]] && \
       [[ "${FS_PROFILE}" != "zfs" && "${FS_PROFILE}" != "ufs" ]]; then
        errors+=("FS_PROFILE='${FS_PROFILE}' — must be zfs or ufs")
    fi

    # Nothing reads any other value: with dual-boot, which used to pass here, the whole disk
    # was erased all the same. --resume erases nothing, and may find one of those.
    if [[ "${_KEEP_DISK:-0}" != "1" && -n "${PARTITION_SCHEME:-}" && "${PARTITION_SCHEME}" != "auto" ]]; then
        errors+=("PARTITION_SCHEME='${PARTITION_SCHEME}' — must be auto: this version erases the whole disk, with every system on it")
    fi

    # One disk, one vdev. With mirror or raidz zfsboot found too few disks, after the wipe.
    # Nothing reads it with UFS, and --resume makes no pool.
    if [[ "${_KEEP_DISK:-0}" != "1" && "${FS_PROFILE:-}" == "zfs" && -n "${ZFS_VDEV_TYPE:-}" && "${ZFS_VDEV_TYPE}" != "stripe" ]]; then
        errors+=("ZFS_VDEV_TYPE='${ZFS_VDEV_TYPE}' — must be stripe: this version installs to one disk")
    fi

    # PKG_BRANCH lands INSIDE a heredoc in the generated setup script, which runs
    # chrooted as root. A preset value carrying a newline plus "PKGREPO" closes
    # that heredoc early and everything after it executes as shell. config_load
    # filters variable NAMES, not values, so this enum check is the gate.
    if [[ -n "${PKG_BRANCH:-}" ]] && \
       [[ "${PKG_BRANCH}" != "quarterly" && "${PKG_BRANCH}" != "latest" ]]; then
        errors+=("PKG_BRANCH — must be quarterly or latest (got a value that is neither)")
    fi

    # FreeBSD has no zram/swap-file path in this installer: swap is either a
    # GPT freebsd-swap partition (optionally .eli-encrypted) or nothing.
    if [[ -n "${SWAP_TYPE:-}" ]] && \
       [[ "${SWAP_TYPE}" != "partition" && "${SWAP_TYPE}" != "none" ]]; then
        errors+=("SWAP_TYPE='${SWAP_TYPE}' — must be partition or none")
    fi

    # BOOT_TYPE maps to machdep.bootmethod / loader install. 'auto' lets the
    # installer pick from is_efi at install time.
    if [[ -n "${BOOT_TYPE:-}" ]] && \
       [[ "${BOOT_TYPE}" != "UEFI" && "${BOOT_TYPE}" != "BIOS" && "${BOOT_TYPE}" != "BIOS+UEFI" && "${BOOT_TYPE}" != "auto" ]]; then
        errors+=("BOOT_TYPE='${BOOT_TYPE}' — must be UEFI, BIOS, BIOS+UEFI, or auto")
    fi

    if [[ -n "${DESKTOP_TYPE:-}" ]]; then
        case "${DESKTOP_TYPE}" in
            none|kde|gnome|xfce|mate|cinnamon|lxqt|sway|niri|hyprland|mango) ;;
            *)
                errors+=("DESKTOP_TYPE='${DESKTOP_TYPE}' — must be one of none, kde, gnome, xfce, mate, cinnamon, lxqt, sway, niri, hyprland, mango")
                ;;
        esac
    fi

    # Display manager: only sddm/gdm/lightdm/none are wired (desktop.sh enables
    # ${dm}_enable). A garbage value would `sysrc <garbage>_enable=YES`.
    if [[ -n "${DISPLAY_MANAGER:-}" ]] && \
       [[ "${DISPLAY_MANAGER}" != "ly" && "${DISPLAY_MANAGER}" != "sddm" && "${DISPLAY_MANAGER}" != "gdm" && "${DISPLAY_MANAGER}" != "lightdm" && "${DISPLAY_MANAGER}" != "none" ]]; then
        errors+=("DISPLAY_MANAGER='${DISPLAY_MANAGER}' — must be ly, sddm, gdm, lightdm, or none")
    fi

    if [[ -n "${GPU_VENDOR:-}" ]] && \
       [[ "${GPU_VENDOR}" != "amd" && "${GPU_VENDOR}" != "intel" && "${GPU_VENDOR}" != "nvidia" && "${GPU_VENDOR}" != "none" && "${GPU_VENDOR}" != "unknown" ]]; then
        errors+=("GPU_VENDOR='${GPU_VENDOR}' — must be amd, intel, nvidia, none, or unknown")
    fi

    # Privilege escalation tool: FreeBSD ships doas in base since 14, sudo is a pkg.
    if [[ -n "${PRIV_TOOL:-}" ]] && \
       [[ "${PRIV_TOOL}" != "doas" && "${PRIV_TOOL}" != "sudo" ]]; then
        errors+=("PRIV_TOOL='${PRIV_TOOL}' — must be doas or sudo")
    fi

    # --- Format validation ---
    # Hostname: RFC 1123 (goes into /etc/rc.conf hostname= and /etc/hosts)
    if [[ -n "${HOSTNAME:-}" ]] && \
       [[ ! "${HOSTNAME}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        errors+=("HOSTNAME='${HOSTNAME}' — invalid (RFC 1123: alphanumeric + hyphens, 1-63 chars)")
    fi

    # Locale: xx_XX.UTF-8 (used to derive the /etc/login.conf class via cap_mkdb)
    if [[ -n "${LOCALE:-}" ]] && \
       [[ ! "${LOCALE}" =~ ^[a-z]{2}_[A-Z]{2}\.UTF-8$ ]]; then
        errors+=("LOCALE='${LOCALE}' — must match xx_XX.UTF-8 format")
    fi

    # --resume has the accounts already, and the name of the user is one of them by then
    local problem
    if [[ "${_KEEP_DISK:-0}" != "1" ]]; then
        for var in USERNAME FULLNAME USER_GROUPS KEYMAP; do
            problem=$(account_problem "${var}" "${!var:-}")
            if [[ -n "${problem}" ]]; then errors+=("${var}: ${problem}"); fi
        done
    fi

    # Integer / boolean knobs that flow into the generated bsdinstall script. A
    # hand-edited config must not push "4G" (rejected by vfs.zfs.arc_max) or a
    # non-numeric swap size into loader.conf / the PARTITIONS line.
    if [[ -n "${ARC_MAX_BYTES:-}" ]] && [[ ! "${ARC_MAX_BYTES}" =~ ^[0-9]+$ ]]; then
        errors+=("ARC_MAX_BYTES='${ARC_MAX_BYTES}' — must be an integer byte count (vfs.zfs.arc_max is in BYTES, never '4G')")
    fi
    if [[ -n "${SWAP_SIZE_MIB:-}" ]] && [[ ! "${SWAP_SIZE_MIB}" =~ ^[0-9]+$ ]]; then
        errors+=("SWAP_SIZE_MIB='${SWAP_SIZE_MIB}' — must be an integer (MiB)")
    fi
    if [[ -n "${SWAP_ENCRYPTION:-}" ]] && \
       [[ "${SWAP_ENCRYPTION}" != "0" && "${SWAP_ENCRYPTION}" != "1" ]]; then
        errors+=("SWAP_ENCRYPTION='${SWAP_ENCRYPTION}' — must be 0 or 1")
    fi
    if [[ -n "${GELI_ROOT:-}" ]] && \
       [[ "${GELI_ROOT}" != "0" && "${GELI_ROOT}" != "1" ]]; then
        errors+=("GELI_ROOT='${GELI_ROOT}' — must be 0 or 1")
    fi

    # --- Block device checks (skip in DRY_RUN) ---
    # FreeBSD disks are /dev/nda0, /dev/ada0, ... — character devices, not block
    # devices, so test -c (not -b). TARGET_DISK may be stored bare (nda0) or
    # fully-qualified (/dev/nda0); normalize before the existence test.
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -n "${TARGET_DISK:-}" ]]; then
            local target_dev="${TARGET_DISK}"
            [[ "${target_dev}" != /dev/* ]] && target_dev="/dev/${target_dev}"
            if [[ ! -c "${target_dev}" ]]; then
                errors+=("TARGET_DISK='${TARGET_DISK}' — device ${target_dev} does not exist")
            fi
        fi
    fi

    # --- Cross-field logic ---
    # A freebsd-swap partition with no size is meaningless. Guard the arithmetic
    # behind an integer test so a non-numeric SWAP_SIZE_MIB doesn't hit `(( ))`
    # under set -u (the bad-value case is already reported by the format check).
    if [[ "${SWAP_TYPE:-}" == "partition" ]] && \
       { [[ -z "${SWAP_SIZE_MIB:-}" ]] || [[ ! "${SWAP_SIZE_MIB}" =~ ^[0-9]+$ ]] || (( SWAP_SIZE_MIB <= 0 )); }; then
        errors+=("SWAP_TYPE=partition requires SWAP_SIZE_MIB > 0")
    fi

    # --- Can it be read back? ---
    # --install and --resume take the saved file only when every value fits. Found out
    # there, it would be too late to go back to the screen where it was typed.
    local plain line
    if plain=$(mktemp "${TMPDIR:-/tmp}/config-check.XXXXXX"); then
        config_dump > "${plain}" || true
        while IFS= read -r line; do
            if [[ "${line}" == *"[ERROR]"* ]]; then errors+=("${line#*"[ERROR] "}"); fi
        done < <(_config_values_fit "${plain}" 2>&1 || true)
        rm -f "${plain}"
    fi

    # --- Output ---
    if [[ ${#errors[@]} -gt 0 ]]; then
        local err
        for err in "${errors[@]}"; do
            echo "- ${err}"
        done
        return 1
    fi

    # --- Non-fatal advisories (emitted only when config is otherwise valid) ---
    # UFS has no boot environments: freebsd-update/pkg won't auto-snapshot, and
    # bectl is unavailable for one-shot rollback. Warn but do not fail.
    if [[ "${FS_PROFILE:-}" == "ufs" ]]; then
        ewarn "FS_PROFILE=ufs: bectl boot environments are unavailable (no automatic pre-upgrade snapshots / one-shot rollback). Choose zfs if you want them."
    fi

    return 0
}
