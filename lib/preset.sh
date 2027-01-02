#!/usr/bin/env bash
# preset.sh — Export/import presets with hardware overlay
source "${LIB_DIR}/protection.sh"

# Hardware-specific variables that should be re-detected, not imported
readonly -a PRESET_HW_VARS=(
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    GPU_USE_NVIDIA_OPEN
    TARGET_DISK
    ESP_PARTITION
    ROOT_PARTITION
    SWAP_PARTITION
    ESP_REUSE
)

# preset_export — Save configuration as a portable preset
# The password hashes only with PRESET_WITH_PASSWORDS=1
preset_export() {
    local file="$1"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}"

    # It carries password hashes: a new file (mktemp makes it 0600) in place of the old
    # one, which may belong to somebody else and stay readable for them.
    # A directory is no place for it: mv would put it inside, under a random name.
    local new
    if [[ -d "${file}" ]]; then eerror "${file} is a directory"; return 1; fi
    new=$(mktemp "${file}.XXXXXX") || return 1

    {
        echo "#!/usr/bin/env bash"
        echo "# FreeBSD TUI Installer Preset"
        echo "# Exported: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo "# Host: $(hostname 2>/dev/null || echo unknown)"
        echo "#"
        echo "# Hardware-specific values (will be re-detected on import):"
        local hw_var
        for hw_var in "${PRESET_HW_VARS[@]}"; do
            if [[ -n "${!hw_var+x}" ]]; then
                echo "# ${hw_var}=${!hw_var@Q}"
            fi
        done
        echo ""
        echo "# --- Portable configuration ---"

        local var
        for var in "${CONFIG_VARS[@]}"; do
            # Skip hardware-specific vars
            local is_hw=0
            for hw_var in "${PRESET_HW_VARS[@]}"; do
                if [[ "${var}" == "${hw_var}" ]]; then
                    is_hw=1
                    break
                fi
            done
            [[ ${is_hw} -eq 1 ]] && continue
            if [[ "${var}" == *_PASSWORD_HASH && "${PRESET_WITH_PASSWORDS:-0}" != "1" ]]; then continue; fi

            if [[ -n "${!var+x}" ]]; then
                echo "${var}=${!var@Q}"
            fi
        done
        echo "# end"
    } > "${new}" && [[ "$(tail -n 1 "${new}")" == "# end" ]] && mv -f "${new}" "${file}" || { rm -f "${new}"; return 1; }

    einfo "Preset exported to ${file}"
}

# preset_import — Load a preset and re-detect hardware
preset_import() {
    local file="$1"

    if [[ ! -f "${file}" ]]; then
        eerror "Preset file not found: ${file}"
        return 1
    fi

    # Save current hardware values
    local -A saved_hw=()
    local hw_var
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${!hw_var+x}" ]]; then
            saved_hw["${hw_var}"]="${!hw_var}"
        fi
    done

    # Of a preset that was loaded before this one. The account of the one with the password
    # of the other would pass for complete.
    unset ROOT_PASSWORD_HASH USER_PASSWORD_HASH

    # Load preset (only non-hardware values)
    config_load "${file}" || return 1

    # Restore hardware values (re-detected values take priority)
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${saved_hw[${hw_var}]+x}" ]]; then
            printf -v "${hw_var}" '%s' "${saved_hw[${hw_var}]}"
            # Intentional indirect export of the variable *named* by ${hw_var}.
            # shellcheck disable=SC2163
            export "${hw_var}"
        fi
    done

    einfo "Preset imported from ${file}"
    einfo "Hardware-specific values preserved from current detection"
}

# preset_compare — Compare preset with current config, return differences
#
# The preset is sourced in a subshell and compared there. Printing its values and reading
# them back line by line took the second line of a value for a name, and ${!name} runs a
# command standing in an index: FULLNAME=$'x\na[$(command)]=y'.
preset_compare() {
    local file="$1" safe_file var rc=0
    local -A now=()
    safe_file=$(mktemp "${TMPDIR:-/tmp}/freebsd-preset-cmp.XXXXXX") || return 1
    for var in "${CONFIG_VARS[@]}"; do now["${var}"]="${!var:-}"; done

    if _config_plain_lines "${file}" > "${safe_file}"; then
        (
            # shellcheck disable=SC1090
            source "${safe_file}" 2>/dev/null
            for var in "${CONFIG_VARS[@]}"; do
                if [[ "${!var:-}" != "${now[${var}]}" ]]; then
                    echo "DIFF: ${var}: preset='${!var:-}' current='${now[${var}]}'"
                fi
            done
        )
    else
        rc=1
    fi
    rm -f "${safe_file}"
    return "${rc}"
}
