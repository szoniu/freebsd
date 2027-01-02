#!/usr/bin/env bash
# hardware.sh — Hardware detection on FreeBSD: CPU, GPU, WiFi, disks, ESP,
# installed OSes, device profile (Surface / GPD Pocket 4 via SMBIOS).
#
# FreeBSD primitives replace the Linux ones:
#   /proc/cpuinfo        -> sysctl hw.model / hw.ncpu / hw.physmem (BYTES)
#   lspci -nn            -> pciconf -lv   (TWO id formats: vendor=/device= OR chip=0xDDDDVVVV)
#   lsblk                -> sysctl kern.disks + geom disk list + gpart show -p
#   /sys/class/dmi/id    -> kenv -q smbios.system.maker / .product / smbios.planar.product
#   /sys/firmware/efi    -> sysctl machdep.bootmethod  (UEFI|BIOS)
source "${LIB_DIR}/protection.sh"

# PCI vendor IDs (lowercase, 4 hex digits — same constants as the Linux family)
readonly PCI_VENDOR_NVIDIA="10de"
readonly PCI_VENDOR_AMD="1002"
readonly PCI_VENDOR_INTEL="8086"

# --- low-level pciconf parsing -------------------------------------------------

# _pci_emit_class — Emit "bus vendorid deviceid name" for every PCI device whose
# class matches the egrep pattern in $1 (e.g. '0x03' for display, '0x0280' WiFi).
# Handles BOTH pciconf schemas: modern "vendor=0x.. device=0x.." and legacy
# "chip=0xDDDDVVVV" (device = high 16 bits, vendor = low 16 bits).
_pci_emit_class() {
    local class_pat="$1"
    pciconf -lv 2>/dev/null | awk -v cpat="${class_pat}" '
        # selector line, e.g.  vgapci0@pci0:0:2:0:  class=0x030000 ...
        # One that is not in the list of FreeBSD has no line with its name
        function unnamed() { if (cur==1) printf "%s %s %s unnamed device\n", cbus, cvid, cdid; cur=0 }
        END { unnamed() }
        /^[a-zA-Z].*@pci[0-9]+:/ {
            unnamed()
            sel=$1; line=$0; want=(line ~ "class="cpat)
            vid=""; did=""
            if (match(line, /vendor=0x[0-9a-fA-F]+/))  vid=substr(line, RSTART+9, 4)
            if (match(line, /device=0x[0-9a-fA-F]+/))  did=substr(line, RSTART+9, 4)
            if (vid=="" && match(line, /chip=0x[0-9a-fA-F]{8}/)) {
                c=substr(line, RSTART+7, 8); did=substr(c,1,4); vid=substr(c,5,4)
            }
            n=split(sel, a, ":"); bus=a[2]
            cur=want; cbus=bus; cvid=tolower(vid); cdid=tolower(did); cname=""
            next
        }
        # indented description line:  device = "Phoenix1"
        cur==1 && /(vendor|device) *=/ {
            if ($0 ~ /device *=/) {
                name=$0; sub(/^[^=]*= *./,"",name); sub(/.$/,"",name)
                printf "%s %s %s %s\n", cbus, cvid, cdid, name
                cur=0
            }
        }
    '
}

# --- CPU ----------------------------------------------------------------------

detect_cpu() {
    CPU_MODEL=$(sysctl -n hw.model 2>/dev/null) || CPU_MODEL="unknown"
    CPU_CORES=$(sysctl -n hw.ncpu 2>/dev/null) || CPU_CORES=4
    case "${CPU_MODEL}" in
        *AMD*)   CPU_VENDOR="amd" ;;
        *Intel*) CPU_VENDOR="intel" ;;
        *VIA*)   CPU_VENDOR="via" ;;
        *)       CPU_VENDOR="unknown" ;;
    esac

    # Total RAM in MiB (hw.physmem is BYTES; never use hw.realmem — PCI-hole shadow)
    local ram_bytes
    ram_bytes=$(sysctl -n hw.physmem 2>/dev/null) || ram_bytes=0
    RAM_BYTES="${ram_bytes}"
    RAM_MIB=$(( ram_bytes / 1024 / 1024 ))

    export CPU_VENDOR CPU_MODEL CPU_CORES RAM_BYTES RAM_MIB
    einfo "CPU: ${CPU_MODEL} (${CPU_CORES} cores, ${CPU_VENDOR})"
    einfo "RAM: ${RAM_MIB} MiB"
}

# --- GPU ----------------------------------------------------------------------

_classify_gpu_vendor() {
    case "$1" in
        "${PCI_VENDOR_NVIDIA}") echo "nvidia" ;;
        "${PCI_VENDOR_AMD}")    echo "amd" ;;
        "${PCI_VENDOR_INTEL}")  echo "intel" ;;
        *)                      echo "unknown" ;;
    esac
}

# _gpu_driver_for — set GPU_KMOD / DRM_PKG / GPU_DRIVER / GPU_FW_FLAVORS for a vendor+device.
# AMD Phoenix (Radeon 780M, device 0x15bf / 0x1900 family) needs the six explicit
# firmware flavors; a missing/wrong flavor PANICS the kernel at amdgpu load.
_gpu_driver_for() {
    local vname="$1" did="$2"
    case "${vname}" in
        amd)
            GPU_KMOD="amdgpu"; DRM_PKG="${DRM_KMOD_PKG}"; GPU_DRIVER="amdgpu"
            case "${did}" in
                15bf|15c8|1900|1901|150e)   # Phoenix / Phoenix2 APUs (780M etc.)
                    GPU_FW_FLAVORS="${AMD_PHOENIX_FW_FLAVORS[*]}" ;;
                *)
                    GPU_FW_FLAVORS="gpu-firmware-amd-kmod" ;;  # meta: pulls all flavors
            esac
            ;;
        intel)
            # There is NO single `gpu-firmware-intel-kmod` package — that port is
            # FLAVORized per GPU generation (skylake..meteorlake). Use the
            # vendor-agnostic `gpu-firmware-kmod` meta, which pulls every Intel
            # (and AMD) firmware flavor, so i915kms gets its GuC/HuC/DMC firmware
            # on any generation without a device->generation table.
            GPU_KMOD="i915kms"; DRM_PKG="${DRM_KMOD_PKG}"; GPU_DRIVER="i915kms"
            GPU_FW_FLAVORS="gpu-firmware-kmod" ;;
        nvidia)
            GPU_KMOD="nvidia-modeset"; DRM_PKG=""; GPU_DRIVER="nvidia-driver"
            GPU_FW_FLAVORS="" ;;
        none)
            GPU_KMOD=""; DRM_PKG=""; GPU_DRIVER="none"
            GPU_FW_FLAVORS="" ;;
        *)
            GPU_KMOD=""; DRM_PKG="${DRM_KMOD_PKG}"; GPU_DRIVER="drm-kmod"
            GPU_FW_FLAVORS="" ;;
    esac
}

detect_gpu() {
    GPU_VENDOR=""; GPU_DEVICE_ID=""; GPU_DEVICE_NAME=""; GPU_DRIVER=""
    GPU_KMOD=""; DRM_PKG=""; GPU_FW_FLAVORS=""
    HYBRID_GPU="no"; IGPU_VENDOR=""; IGPU_DEVICE_NAME=""; DGPU_VENDOR=""; DGPU_DEVICE_NAME=""

    local -a buses=() vids=() dids=() names=() vendors=()
    local bus vid did name
    while read -r bus vid did name; do
        [[ -z "${bus}" ]] && continue
        buses+=("${bus}"); vids+=("${vid}"); dids+=("${did}"); names+=("${name}")
        vendors+=("$(_classify_gpu_vendor "${vid}")")
        einfo "GPU @pci bus ${bus}: ${name} [${vid}:${did}]"
    done < <(_pci_emit_class '0x03' || true)

    # A card nobody has a driver for (the one of a server board, of a virtual machine) must not
    # take the place of one that has. Nor one too new for FreeBSD to know its name, and maybe
    # for the driver as well, when there is another: screen_gpu_config can still choose it.
    local n with_driver=0 with_name=0
    for n in "${!vendors[@]}"; do
        if [[ "${vendors[$n]}" == "unknown" ]]; then continue; fi
        with_driver=1
        if [[ "${names[$n]}" != "unnamed device" ]]; then with_name=1; fi
    done
    if [[ ${with_driver} -eq 1 ]]; then
        for n in "${!vendors[@]}"; do
            if [[ "${vendors[$n]}" == "unknown" || ( ${with_name} -eq 1 && "${names[$n]}" == "unnamed device" ) ]]; then unset "buses[$n]" "vids[$n]" "dids[$n]" "names[$n]" "vendors[$n]"; fi
        done
        buses=("${buses[@]}"); vids=("${vids[@]}"); dids=("${dids[@]}"); names=("${names[@]}"); vendors=("${vendors[@]}")
    fi

    if [[ ${#buses[@]} -eq 0 ]]; then
        ewarn "No GPU detected via pciconf"
        GPU_VENDOR="unknown"; GPU_DRIVER="drm-kmod"; DRM_PKG="${DRM_KMOD_PKG}"
        export GPU_VENDOR GPU_DEVICE_ID GPU_DEVICE_NAME GPU_DRIVER GPU_KMOD DRM_PKG GPU_FW_FLAVORS
        export HYBRID_GPU IGPU_VENDOR IGPU_DEVICE_NAME DGPU_VENDOR DGPU_DEVICE_NAME
        return 0
    fi

    if [[ ${#buses[@]} -ge 2 ]]; then
        # Classify iGPU vs dGPU. NVIDIA=dGPU, Intel=iGPU, AMD by bus (0=on-die).
        local igpu=-1 dgpu=-1 i
        for (( i=0; i<${#buses[@]}; i++ )); do
            case "${vendors[$i]}" in
                nvidia) dgpu=${i} ;;
                intel)  igpu=${i} ;;
                *)      if [[ "${buses[$i]}" == "0" ]]; then igpu=${i}; else dgpu=${i}; fi ;;
            esac
        done
        if [[ ${igpu} -ge 0 && ${dgpu} -ge 0 && "${names[$dgpu]}" == "unnamed device" ]]; then
            # Both are new: the screen of a laptop is on the one of the processor
            GPU_VENDOR="${vendors[$igpu]}"; GPU_DEVICE_ID="${dids[$igpu]}"; GPU_DEVICE_NAME="${names[$igpu]}"
            _gpu_driver_for "${GPU_VENDOR}" "${GPU_DEVICE_ID}"
        elif [[ ${igpu} -ge 0 && ${dgpu} -ge 0 ]]; then
            HYBRID_GPU="yes"
            IGPU_VENDOR="${vendors[$igpu]}"; IGPU_DEVICE_NAME="${names[$igpu]}"
            DGPU_VENDOR="${vendors[$dgpu]}"; DGPU_DEVICE_NAME="${names[$dgpu]}"
            GPU_VENDOR="${DGPU_VENDOR}"; GPU_DEVICE_ID="${dids[$dgpu]}"; GPU_DEVICE_NAME="${DGPU_DEVICE_NAME}"
            _gpu_driver_for "${GPU_VENDOR}" "${GPU_DEVICE_ID}"
            einfo "Hybrid GPU: iGPU=${IGPU_DEVICE_NAME} + dGPU=${DGPU_DEVICE_NAME}"
        else
            GPU_VENDOR="${vendors[0]}"; GPU_DEVICE_ID="${dids[0]}"; GPU_DEVICE_NAME="${names[0]}"
            _gpu_driver_for "${GPU_VENDOR}" "${GPU_DEVICE_ID}"
        fi
    else
        GPU_VENDOR="${vendors[0]}"; GPU_DEVICE_ID="${dids[0]}"; GPU_DEVICE_NAME="${names[0]}"
        _gpu_driver_for "${GPU_VENDOR}" "${GPU_DEVICE_ID}"
    fi

    export GPU_VENDOR GPU_DEVICE_ID GPU_DEVICE_NAME GPU_DRIVER GPU_KMOD DRM_PKG GPU_FW_FLAVORS
    export HYBRID_GPU IGPU_VENDOR IGPU_DEVICE_NAME DGPU_VENDOR DGPU_DEVICE_NAME
    einfo "GPU: ${GPU_DEVICE_NAME} (${GPU_VENDOR}) -> kmod=${GPU_KMOD:-none}"
}

# --- WiFi (top GPD Pocket 4 risk: MediaTek MT7922 has no working FreeBSD driver) ---

detect_wifi() {
    WIFI_VENDOR=""; WIFI_DEVICE_ID=""; WIFI_SUPPORTED=1; WIFI_DEVICE_NAME=""; WIFI_INTEL_IWX=0
    local bus vid did name
    # WiFi class is 0x0280 (other network controller); ethernet is 0x0200.
    read -r bus vid did name < <(_pci_emit_class '0x0280' || true) || true
    if [[ -z "${vid:-}" ]]; then
        # No PCI WiFi (could be USB or absent). Leave supported unknown-ish.
        WIFI_SUPPORTED=1
        export WIFI_VENDOR WIFI_DEVICE_ID WIFI_SUPPORTED WIFI_DEVICE_NAME WIFI_INTEL_IWX
        return 0
    fi
    WIFI_DEVICE_ID="${vid}:${did}"
    WIFI_DEVICE_NAME="${name}"
    case "${vid}" in
        14c3)  # MediaTek — mt76 is in-tree but DISCONNECTED FROM BUILD as of 2026
            WIFI_VENDOR="mediatek"; WIFI_SUPPORTED=0
            ewarn "WiFi: MediaTek ${WIFI_DEVICE_ID} (${name}) — NO working FreeBSD driver (mt76 unbuilt)"
            ewarn "      Bootstrap via wired/USB-Ethernet; built-in WiFi will not associate." ;;
        8086)
            WIFI_VENDOR="intel"; WIFI_SUPPORTED=1
            # Two Intel drivers exist and the choice matters a lot (issue #19).
            #
            # iwlwifi(4) is the LinuxKPI wrapper: broad chip coverage, but on the
            # field-tested X1 Titanium (AX201) it needed a firmware package the
            # installer never pulled, and even WITH the firmware it failed to
            # attach (error 8). iwx(4) — the native driver in base — took the
            # same card immediately and negotiated VHT80, which is MORE than
            # iwlwifi promises (a/b/g/n/ac).
            #
            # iwx binds a bounded family: its iwx_devices[] table
            # (sys/dev/iwx/if_iwx.c) is exactly AX200, AX201, AX210 and AX211 —
            # 17 PCI ids hidden behind PCI_PRODUCT_INTEL_WL_22500_* macros.
            # We match on the marketing name instead of importing those macros:
            # the set is identical, it reads as the rule it is, and it does not
            # rot into a stale numeric table on the next FreeBSD release.
            #
            # NOT covered by iwx, deliberately: 9260, AX411, BE2xx. Those keep
            # the iwlwifi path — the issue asked whether "iwx instead of
            # iwlwifi" is safe for older chips, and for 9260 the answer is no:
            # it is absent from iwx_devices[], so blocklisting iwlwifi there
            # would leave the machine with no WiFi driver at all.
            if [[ "${name}" =~ AX2(00|01|10|11) ]]; then
                WIFI_INTEL_IWX=1
                einfo "WiFi: Intel ${WIFI_DEVICE_ID} (${name}) — native iwx(4) from base (VHT80; preferred over the iwlwifi LinuxKPI wrapper)"
            else
                einfo "WiFi: Intel ${WIFI_DEVICE_ID} (${name}) — iwlwifi via LinuxKPI (chip outside iwx_devices[]; needs wifi-firmware-iwlwifi-kmod)"
            fi ;;
        10ec|0bda)
            WIFI_VENDOR="realtek"; WIFI_SUPPORTED=1
            einfo "WiFi: Realtek ${WIFI_DEVICE_ID} (${name}) — rtw88/rtw89 (best-effort)" ;;
        168c)
            WIFI_VENDOR="atheros"; WIFI_SUPPORTED=1
            einfo "WiFi: Atheros ${WIFI_DEVICE_ID} (${name}) — ath/ath10k (QCA61xx may be unbuilt)" ;;
        *)
            WIFI_VENDOR="unknown"; WIFI_SUPPORTED=1
            einfo "WiFi: ${WIFI_DEVICE_ID} (${name}) — support unverified" ;;
    esac
    export WIFI_VENDOR WIFI_DEVICE_ID WIFI_SUPPORTED WIFI_DEVICE_NAME WIFI_INTEL_IWX
}

# --- Microsoft Surface (SMBIOS) -----------------------------------------------

detect_surface() {
    SURFACE_DETECTED=0; SURFACE_MODEL=""
    local maker product
    maker=$(kenv -q smbios.system.maker 2>/dev/null) || maker=""
    product=$(kenv -q smbios.system.product 2>/dev/null) || product=""
    if [[ "${maker}" == "Microsoft Corporation" && "${product}" == Surface* ]]; then
        SURFACE_DETECTED=1
        SURFACE_MODEL="${product}"
        einfo "Microsoft Surface detected: ${product}"
    fi
    export SURFACE_DETECTED SURFACE_MODEL
}

# --- UMPC / GPD (SMBIOS) ------------------------------------------------------
# Portrait-panel rotation on FreeBSD is DESKTOP-LAYER ONLY (no kern.vt.rotate);
# PANEL_ROTATION is the Wayland/xrandr transform applied post-login, not a
# console/loader fix. 90 == sway "transform 90" == xrandr "--rotate right".

detect_umpc() {
    UMPC_DETECTED=0; UMPC_VENDOR=""; UMPC_MODEL=""; PANEL_ROTATION=""
    local maker product board
    maker=$(kenv -q smbios.system.maker 2>/dev/null) || maker=""
    product=$(kenv -q smbios.system.product 2>/dev/null) || product=""
    board=$(kenv -q smbios.planar.product 2>/dev/null) || board=""

    if [[ "${maker}" == "GPD" ]]; then
        UMPC_VENDOR="GPD"
        case "${product}${board}" in
            *Pocket*4*|*G1628-04*) UMPC_DETECTED=1; UMPC_MODEL="Pocket 4"; PANEL_ROTATION="90" ;;
            *Pocket*3*|*G1618-03*) UMPC_DETECTED=1; UMPC_MODEL="Pocket 3"; PANEL_ROTATION="90" ;;
            *Win*Mini*|*G1617*)    UMPC_DETECTED=1; UMPC_MODEL="Win Mini" ;;
            *Win*Max*2*|*G1619*)   UMPC_DETECTED=1; UMPC_MODEL="Win Max 2" ;;
            *Win*4*|*G1618-04*)    UMPC_DETECTED=1; UMPC_MODEL="Win 4" ;;
        esac
    fi

    if [[ "${UMPC_DETECTED}" == "1" ]]; then
        einfo "UMPC detected: ${UMPC_VENDOR} ${UMPC_MODEL}"
        [[ -n "${PANEL_ROTATION}" ]] && einfo "  Portrait panel: desktop-layer rotation ${PANEL_ROTATION} (console stays sideways — no vt rotate on FreeBSD)"
    fi
    export UMPC_DETECTED UMPC_VENDOR UMPC_MODEL PANEL_ROTATION
}

# detect_device_profile — collapse SMBIOS detection into one profile knob.
# Call AFTER detect_surface + detect_umpc.
detect_device_profile() {
    DEVICE_PROFILE="generic"
    if [[ "${UMPC_DETECTED:-0}" == "1" && "${UMPC_VENDOR:-}" == "GPD" && "${UMPC_MODEL:-}" == "Pocket 4" ]]; then
        DEVICE_PROFILE="gpd_pocket4"
    elif [[ "${SURFACE_DETECTED:-0}" == "1" ]]; then
        DEVICE_PROFILE="surface"
    fi
    export DEVICE_PROFILE
    einfo "Device profile: ${DEVICE_PROFILE}"
}

# --- Peripherals (best-effort) ------------------------------------------------

detect_bluetooth() {
    BLUETOOTH_DETECTED=0
    # USB BT advertises bDeviceClass 0xe0 (wireless controller); ng_ubt(4) attaches it.
    if usbconfig list 2>/dev/null | grep -qiE 'bluetooth'; then
        BLUETOOTH_DETECTED=1
    else
        local d desc
        for d in $(usbconfig list 2>/dev/null | awk -F: '/ugen/{print $1}'); do
            desc=$(usbconfig -d "${d}" dump_device_desc 2>/dev/null) || continue
            if printf '%s\n' "${desc}" | grep -qi 'bDeviceClass.*0x00e0'; then
                BLUETOOTH_DETECTED=1; break
            fi
        done
    fi
    [[ "${BLUETOOTH_DETECTED}" == "1" ]] && einfo "Bluetooth controller detected"
    export BLUETOOTH_DETECTED
}

detect_webcam() {
    WEBCAM_DETECTED=0
    # webcamd-backed UVC cams show as Video class on USB; cuse/webcamd needed.
    if usbconfig list 2>/dev/null | grep -qiE 'camera|webcam|UVC'; then
        WEBCAM_DETECTED=1; einfo "Webcam detected (USB UVC — needs multimedia/webcamd)"
    fi
    export WEBCAM_DETECTED
}

# detect_battery — ACPI battery count. Gates the generic "laptop" phase
# (lib/laptop.sh: powerd, suspend, backlight, touchpad). hw.acpi.battery.units
# does not exist on desktops/VMs (sysctl fails) -> 0. Sanitize to an integer so
# a weird sysctl output can never leak shell-significant text into the config.
detect_battery() {
    BATTERY_DETECTED=$(sysctl -n hw.acpi.battery.units 2>/dev/null) || BATTERY_DETECTED=0
    case "${BATTERY_DETECTED}" in
        ''|*[!0-9]*) BATTERY_DETECTED=0 ;;
    esac
    if [[ "${BATTERY_DETECTED}" != "0" ]]; then
        einfo "Battery: ${BATTERY_DETECTED} ACPI unit(s) detected — laptop phase will apply"
    fi
    export BATTERY_DETECTED
}

# --- Disk detection -----------------------------------------------------------

# _all_disks — Whole disks, by the names the kernel has for them
_all_disks() { sysctl -n kern.disks 2>/dev/null || true; }

# _whole_disk <partition or label> — nda0p3.eli, da0s2a, ufs/root -> nda0, da0
#
# Compared with the disks there are. Cutting the end off the name left da0s2a as it was, and
# the medium of FreeBSD 15.1 was offered as a disk to install to.
_whole_disk() {
    local part disk
    part=$(_real_part "$1")
    for disk in $(_all_disks); do
        if [[ "${part}" == "${disk}" || "${part}" == "${disk}"[!0-9]* ]]; then echo "${disk}"; return 0; fi
    done
}

# _tables_on <disk> [options of gpart show] — Every partition table on it. One in a slice or
# in an extended partition is a table of its own, and that of the disk can go by another
# name: diskid/DISK-<serial>, once a pool has been opened through it.
_tables_on() {
    local geom
    for geom in $(gpart show 2>/dev/null | awk '$1 == "=>" { print $4 }' || true); do
        if [[ "$(_whole_disk "${geom}")" == "$1" ]]; then gpart show "${@:2}" "${geom}" 2>/dev/null || true; fi
    done
}

# _boot_disks — The disks this installer runs from, each with a space behind it
_boot_disks() {
    local source dev disk found
    for source in $(mount -p 2>/dev/null | awk -v d="${DIST_DIR}" '$2 == "/" || $2 == d { print $1 }' || true); do
        found=0 dev="${source}"
        # A dataset: every disk of its pool
        if [[ "${source}" != /dev/* ]]; then dev=$(zpool list -v -H -P "${source%%/*}" 2>/dev/null | awk '$1 ~ "^/dev/" { print $1 }' || true); fi
        for dev in ${dev}; do
            disk=$(_whole_disk "${dev}")
            if [[ -n "${disk}" ]]; then printf '%s ' "${disk}"; found=1; fi
        done
        if [[ ${found} -eq 0 ]]; then ewarn "It cannot be told which disk ${source} is on, and this installer runs from it. Look twice at the disk you choose."; fi
    done
}

# --- What must not be erased ---------------------------------------------------

# disk_refusal <disk> — Why nothing may be installed to it; prints nothing when it may
#
# Asked when the disk is chosen, and again right before it is erased: --install never comes
# past the first. Each reason goes when what is behind it is put right.
disk_refusal() {
    local disk="$1" medium
    if [[ -z "${disk}" || " $(_all_disks) " != *" ${disk} "* ]]; then
        echo "'${disk}' is not the name of a whole disk. There are: $(_all_disks)."
        return 0
    fi
    medium=" $(_boot_disks)"
    if [[ "${medium}" == *" ${disk} "* ]]; then
        echo "${disk} is the disk this installer runs from."
        return 0
    fi
}

# size_refusal <disk> [MiB of swap] — bsdinstall finds that out as well, once the disk is
# erased. Without the swap when the disk is chosen: that comes later, and can be made smaller.
size_refusal() {
    local size swap="${2:-0}" need
    size=$(geom disk list "$1" 2>/dev/null | awk '$1 == "Mediasize:" && !n++ { print $2 }' || true)
    if [[ ! "${swap}" =~ ^[0-9]+$ ]]; then swap=0; fi
    need=$(( FREEBSD_MIN_SIZE_MIB + swap ))
    if [[ "${size}" =~ ^[0-9]+$ ]] && (( size / 1048576 < need )); then
        echo "$1 has $(( size / 1048576 )) MiB, and ${need} are needed (${swap} of them for the swap)."
    fi
}

# zfs_refusal <disk> — The same for ZFS. Asked when that is chosen, and before the disk is erased
#
# The zfsboot of 15.1 gets labels of our own (own_zfsboot in lib/bsdinstall.sh). One that is
# written in another way would format the partition that goes by its label, and that can be
# the one of another FreeBSD, whatever the label is there.
zfs_refusal() {
    local disk="$1" other medium what
    if zfsboot_takes_names; then return 0; fi
    medium=" $(_boot_disks)"
    for other in $(_all_disks); do
        if [[ "${other}" == "${disk}" ]]; then continue; fi
        what=""
        if [[ "$(_whole_disk gpt/efiboot0)" == "${other}" ]] || _tables_on "${other}" -l | awk '$4 == "efiboot0" { found = 1 } END { exit !found }'; then
            what="The boot partition of another disk, ${other}, is called efiboot0"
        elif [[ "${medium}" != *" ${other} "* ]] && _tables_on "${other}" | awk '$4 ~ /^freebsd/ { found = 1 } END { exit !found }'; then
            what="There is a FreeBSD on another disk, ${other}"
        fi
        if [[ -n "${what}" ]]; then
            echo "${what}, and the zfsboot of this FreeBSD is not the one this installer knows: it could format the boot partition of ${other} instead of the one on ${disk}. Choose UFS, or disconnect ${other} and run the installer again."
            return 0
        fi
    done
}

# disk_is_blank <disk> — No partitions, and nothing but zeros at both ends. LUKS, LVM and
# ZFS can be on a disk without any partition; RAID, gmirror and GELI keep what they need in
# its last sectors. One that cannot be read is not blank.
disk_is_blank() {
    local size at rest
    if [[ -n "$(_tables_on "$1")" ]]; then return 1; fi
    size=$(geom disk list "$1" 2>/dev/null | awk '$1 == "Mediasize:" && !n++ { print $2 }') || return 1
    if [[ ! "${size}" =~ ^[0-9]+$ ]]; then return 1; fi
    for at in 0 $(( size / 1048576 - 1 )); do      # two, or what is behind the last whole MiB is missed
        rest=$(dd if="/dev/$1" bs=1048576 skip="${at}" count=2 2>/dev/null | LC_ALL=C tr -d '\000' | wc -c) || return 1
        if [[ ! "${rest}" =~ ^[[:space:]]*0[[:space:]]*$ ]]; then return 1; fi
    done
}

# _plain — What a disk says about itself goes into windows that act on \n and on escape
# sequences: a made-up name of a pool could rewrite the question whether to erase it
_plain() { LC_ALL=C tr -cd 'A-Za-z0-9_./:!+(), -'; }

# disk_description <disk> — Enough to tell it from the one next to it. For a window
disk_description() {
    local info part type size seen=" " parts=""
    info=$(geom disk list "$1" 2>/dev/null || true)
    printf '/dev/%s  %s  %s\\nSerial number: %s\\n\\n' "$1" \
        "$(sed -n 's/.*Mediasize:[^(]*(\([^)]*\)).*/\1/p' <<< "${info}")" \
        "$(sed -n 's/^[[:space:]]*descr:[[:space:]]*//p' <<< "${info}" | _plain)" \
        "$(sed -n 's/^[[:space:]]*ident:[[:space:]]*//p' <<< "${info}" | _plain)"
    while read -r part type size; do
        part=$(_real_part "${part}")
        if [[ -z "${part}" || "${seen}" == *" ${part} "* ]]; then continue; fi
        seen+="${part} " parts+="  ${part}  ${type}  ${size}\\n"
    done <<< "$(_tables_on "$1" -p | awk '$1 != "=>" && $3 != "-" && NF >= 4 { print $3, $4, $NF }')"
    if [[ -z "${parts}" ]]; then
        parts="  no partitions"
        if ! disk_is_blank "$1"; then parts+=", but it is not empty$(_content_without_partitions "$1")"; fi
        parts+="\\n"
    fi
    printf '%s%s' "${parts}" "$(_zfs_and_in_use "$1")"
}

# _content_without_partitions <disk> — " (ufs)", or nothing when nobody knows
_content_without_partitions() {
    local kind
    kind=$(fstyp "/dev/$1" 2>/dev/null) || kind=""
    if [[ -z "${kind}" ]]; then
        case "$(dd if="/dev/$1" bs=1048576 count=1 2>/dev/null | head -c 1024 | LC_ALL=C tr -cd '[:print:]')" in
            LUKS*)      kind="Linux, encrypted with LUKS" ;;
            *LABELONE*) kind="Linux LVM" ;;
        esac
    fi
    if [[ -n "${kind}" ]]; then printf ' (%s)' "$(_plain <<< "${kind}")"; fi
}

# _zfs_and_in_use <disk> — What the table of partitions does not say: a pool that has more
# disks than this one and is lost without it, and what is open right now. For a window.
_zfs_and_in_use() {
    local TARGET_DISK="$1" part label pool others disks seen="|" text=""      # the functions below go by TARGET_DISK
    for part in "$1" $(_tables_on "$1" -p | awk '$1 != "=>" && $3 != "-" && NF >= 4 { print $3 }'); do
        part=$(_real_part "${part}")
        if [[ -z "${part}" ]]; then continue; fi
        if [[ -e "${ELI_DIR}/${part}.eli" ]]; then part+=".eli"; text+="\\nIn use right now: the encrypted ${part%.eli} is open"; fi
        label=$(zdb -l "/dev/${part}" 2>/dev/null) || continue
        pool=$(awk -F"'" '$1 ~ /^ *name: $/ { print $2; exit }' <<< "${label}" | _plain)
        if [[ -z "${pool}" || "${seen}" == *"|${pool}|"* ]]; then continue; fi      # _plain leaves no "|" in a name
        seen+="${pool}|"
        others=$(awk -F"'" '$1 ~ /^ *path: $/ { print $2 }' <<< "${label}")
        # A name with a line feed in it can say anything here, and bash works out part[$(...)]:
        # a made-up disk would run commands as root while it is being looked at. Numbers only,
        # and the largest: the name comes first, and could say that there is one disk.
        disks=$(awk '$1 == "vdev_children:" && $2 ~ /^[0-9]+$/ && length($2) < 10 && $2 + 0 > n { n = $2 + 0 } END { print n + 0 }' <<< "${label}")
        if [[ ${disks} -gt 1 || "$(grep -c . <<< "${others}" || true)" -gt 1 ]]; then
            text+="\\nThe ZFS pool ${pool} is on more disks than this one, and may be lost without it: $(paste -sd' ' - <<< "${others}" | _plain)"
        fi
    done
    for pool in $(zpool list -H -o name 2>/dev/null || true); do
        if _pool_uses_target "${pool}"; then text+="\\nIn use right now: the ZFS pool $(_plain <<< "${pool}")"; fi
    done
    while read -r part label; do
        if [[ "${part}" == /dev/* ]] && _is_on_target "${part}"; then text+="\\nIn use right now: $(_plain <<< "${part}") is mounted at $(_plain <<< "${label}")"; fi
    done <<< "$(mount -p 2>/dev/null | awk '{ print $1, $2 }')"
    if [[ -n "${text}" ]]; then printf '%s\\n' "${text}"; fi
}

# detect_disks — populate AVAILABLE_DISKS: "device|size|model|transport"
detect_disks() {
    declare -ga AVAILABLE_DISKS=()
    local boot_excl disks d
    boot_excl=" $(_boot_disks)"
    disks=$(sysctl -n kern.disks 2>/dev/null) || disks=""

    for d in ${disks}; do
        case "${d}" in cd*|md*|fd*) continue ;; esac
        case "${boot_excl}" in *" ${d} "*) einfo "Skipping boot medium: ${d}"; continue ;; esac

        local info bytes human model rot tran
        info=$(geom disk list "${d}" 2>/dev/null) || info=""
        bytes=$(printf '%s\n' "${info}" | awk '/Mediasize:/{print $2; exit}') || bytes=""
        human=$(printf '%s\n' "${info}" | sed -n 's/.*Mediasize:[^(]*(\([^)]*\)).*/\1/p' | head -1) || human=""
        model=$(printf '%s\n' "${info}" | sed -n 's/^[[:space:]]*descr:[[:space:]]*//p' | head -1 | _plain) || model=""
        rot=$(printf '%s\n' "${info}" | awk '/rotationrate:/{print $2; exit}') || rot=""
        if [[ -z "${human}" && "${bytes}" =~ ^[0-9]+$ ]]; then human="$(( bytes / 1024 / 1024 / 1024 ))G"; fi
        case "${d}" in
            nda*|nvd*) tran="nvme" ;;
            ada*)      tran="sata" ;;
            da*)       tran="usb/scsi" ;;
            vtbd*)     tran="virtio" ;;
            *)         tran="disk" ;;
        esac
        [[ "${rot}" == "0" || "${rot}" == "Unknown" ]] && tran="${tran}/ssd"

        AVAILABLE_DISKS+=("${d}|${human:-?}|${model:-unknown}|${tran}")
        einfo "Disk: /dev/${d} -- ${human:-?} -- ${model:-unknown} (${tran})"
    done

    export AVAILABLE_DISKS
    if [[ ${#AVAILABLE_DISKS[@]} -eq 0 ]]; then ewarn "No suitable disks detected"; fi
}

# get_disk_list_for_dialog — emit tag/description pairs for dialog_menu
get_disk_list_for_dialog() {
    local entry name size model tran serial
    for entry in "${AVAILABLE_DISKS[@]}"; do
        IFS='|' read -r name size model tran <<< "${entry}"
        serial=$(geom disk list "${name}" 2>/dev/null | sed -n 's/^[[:space:]]*ident:[[:space:]]*//p' | head -1) || serial=""
        echo "/dev/${name}"
        # Two of the same model differ in nothing else
        echo "$(_plain <<< "${size} ${model} (${tran})${serial:+  ${serial}}")"
    done
}

# --- ESP / installed OS detection ---------------------------------------------

detect_esp() {
    declare -ga ESP_PARTITIONS=()
    WINDOWS_DETECTED=0; WINDOWS_ESP=""
    local entry name size model tran prov
    for entry in "${AVAILABLE_DISKS[@]}"; do
        IFS='|' read -r name size model tran <<< "${entry}"
        # provider name(s) of type 'efi' on this disk
        while read -r prov; do
            [[ -z "${prov}" ]] && continue
            ESP_PARTITIONS+=("/dev/${prov}")
            einfo "Found ESP: /dev/${prov}"
            local tmp
            tmp=$(mktemp -d /tmp/esp-check-XXXXXX) || continue
            if mount -t msdosfs -o ro "/dev/${prov}" "${tmp}" 2>/dev/null; then
                if [[ -f "${tmp}/EFI/Microsoft/Boot/bootmgfw.efi" ]]; then
                    WINDOWS_DETECTED=1; WINDOWS_ESP="/dev/${prov}"
                    einfo "Windows Boot Manager found on /dev/${prov}"
                fi
                umount "${tmp}" 2>/dev/null || true
            fi
            rmdir "${tmp}" 2>/dev/null || true
        done < <(gpart show -p "${name}" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="efi") print $(i-1)}' || true)
    done
    export ESP_PARTITIONS WINDOWS_DETECTED WINDOWS_ESP
}

# detect_installed_oses — best-effort scan of GPT partition types for other OSes.
# FreeBSD auto-ZFS is whole-disk destructive, so this mainly drives WARNINGS and
# the dual-boot ERASE gate; we do not deep-mount NTFS (no ntfs-3g on the ISO).
detect_installed_oses() {
    declare -gA DETECTED_OSES=()
    LINUX_DETECTED=0
    einfo "Scanning for installed operating systems..."

    local entry name size model tran prov ptype
    for entry in "${AVAILABLE_DISKS[@]}"; do
        IFS='|' read -r name size model tran <<< "${entry}"
        while read -r prov ptype; do
            [[ -z "${prov}" || -z "${ptype}" ]] && continue
            case "${ptype}" in
                ms-basic-data)
                    [[ "${WINDOWS_DETECTED:-0}" == "1" ]] && DETECTED_OSES["/dev/${prov}"]="Windows (data)" ;;
                ms-recovery)   DETECTED_OSES["/dev/${prov}"]="Windows (recovery)" ;;
                ntfs)          DETECTED_OSES["/dev/${prov}"]="Windows (NTFS)" ;;
                # The second one: a root file system as systemd names it, with its architecture
                linux-data|'!4f68bce3-e8cd-4db1-96e7-fbcaf984b709')
                               DETECTED_OSES["/dev/${prov}"]="Linux"; LINUX_DETECTED=1 ;;
                linux-lvm)     DETECTED_OSES["/dev/${prov}"]="Linux (LVM)"; LINUX_DETECTED=1 ;;
                linux-raid)    DETECTED_OSES["/dev/${prov}"]="Linux (RAID)"; LINUX_DETECTED=1 ;;
                '!ca7d7ccb-63ed-4c53-861c-1742536059cc')
                               DETECTED_OSES["/dev/${prov}"]="Linux (encrypted)"; LINUX_DETECTED=1 ;;
                apple-apfs|apple-hfs)
                               DETECTED_OSES["/dev/${prov}"]="macOS" ;;
                linux-swap)    DETECTED_OSES["/dev/${prov}"]="Linux (swap)" ;;
                freebsd-zfs|freebsd-ufs|freebsd-boot)
                    DETECTED_OSES["/dev/${prov}"]="FreeBSD" ;;
            esac
        done < <(gpart show -p "${name}" 2>/dev/null | awk 'NF>=4 && $3 ~ /[ps][0-9]+$/ {print $3, $4}' || true)
    done

    if [[ "${WINDOWS_DETECTED:-0}" == "1" && -n "${WINDOWS_ESP:-}" ]]; then
        DETECTED_OSES["${WINDOWS_ESP}"]="Windows Boot Manager"
    fi

    export LINUX_DETECTED DETECTED_OSES
    if [[ ${#DETECTED_OSES[@]} -gt 0 ]]; then
        local p
        for p in "${!DETECTED_OSES[@]}"; do einfo "Detected OS: ${p} -> ${DETECTED_OSES[${p}]}"; done
    else
        einfo "No other operating systems detected"
    fi
    serialize_detected_oses
}

# serialize_detected_oses — DETECTED_OSES -> "/dev/p1=Windows|/dev/p3=Linux"
serialize_detected_oses() {
    local result="" part name
    for part in "${!DETECTED_OSES[@]}"; do
        name="${DETECTED_OSES[${part}]}"
        name="${name//|/-}"; name="${name//=/-}"
        [[ -n "${result}" ]] && result+="|"
        result+="${part}=${name}"
    done
    DETECTED_OSES_SERIALIZED="${result}"
    export DETECTED_OSES_SERIALIZED
}

deserialize_detected_oses() {
    declare -gA DETECTED_OSES=()
    WINDOWS_DETECTED="${WINDOWS_DETECTED:-0}"
    LINUX_DETECTED="${LINUX_DETECTED:-0}"
    local serialized="${DETECTED_OSES_SERIALIZED:-}"
    [[ -z "${serialized}" ]] && return 0
    local IFS='|' entry part name
    for entry in ${serialized}; do
        part="${entry%%=*}"; name="${entry#*=}"
        [[ -z "${part}" || -z "${name}" ]] && continue
        DETECTED_OSES["${part}"]="${name}"
        if [[ "${name}" == *"Windows"* ]]; then WINDOWS_DETECTED=1; else LINUX_DETECTED=1; fi
    done
    export DETECTED_OSES WINDOWS_DETECTED LINUX_DETECTED
}

# --- EFI / arch ---------------------------------------------------------------

# is_arm64_surface — Snapdragon Surface (Pro 11th / Laptop 7th) is out of scope.
is_unsupported_arch() {
    local m
    m=$(uname -m 2>/dev/null) || m=""
    [[ "${m}" != "amd64" && "${m}" != "x86_64" ]]
}

# --- Full detection -----------------------------------------------------------

detect_all_hardware() {
    einfo "=== Hardware Detection ==="
    detect_cpu
    detect_gpu
    detect_wifi
    detect_surface
    detect_umpc
    detect_device_profile
    detect_bluetooth
    detect_webcam
    detect_battery
    detect_disks
    detect_esp
    detect_installed_oses
    einfo "=== Hardware Detection Complete ==="
}

# get_hardware_summary — multi-line summary for the hw_detect screen
get_hardware_summary() {
    local summary=""
    summary+="CPU: ${CPU_MODEL:-unknown}\n"
    summary+="  Cores: ${CPU_CORES:-?}   RAM: ${RAM_MIB:-?} MiB\n\n"
    if [[ "${HYBRID_GPU:-no}" == "yes" ]]; then
        summary+="GPU: Hybrid\n"
        summary+="  iGPU: ${IGPU_DEVICE_NAME:-unknown} (${IGPU_VENDOR:-unknown})\n"
        summary+="  dGPU: ${DGPU_DEVICE_NAME:-unknown} (${DGPU_VENDOR:-unknown})\n"
    else
        summary+="GPU: ${GPU_DEVICE_NAME:-unknown} (${GPU_VENDOR:-unknown})\n"
    fi
    summary+="  Driver: ${GPU_DRIVER:-none} (kmod ${GPU_KMOD:-none})\n"
    if [[ -n "${WIFI_VENDOR:-}" ]]; then
        if [[ "${WIFI_SUPPORTED:-1}" == "0" ]]; then
            summary+="WiFi: ${WIFI_VENDOR} ${WIFI_DEVICE_ID} -- NO FreeBSD driver! Use wired/USB-Ethernet\n"
        else
            summary+="WiFi: ${WIFI_VENDOR} ${WIFI_DEVICE_ID} (best-effort)\n"
        fi
    fi
    [[ "${BLUETOOTH_DETECTED:-0}" == "1" ]] && summary+="Bluetooth: detected\n"
    [[ "${BATTERY_DETECTED:-0}" != "0" ]] && summary+="Battery: ${BATTERY_DETECTED} ACPI unit(s) — laptop phase (powerd/suspend/backlight/touchpad) will apply\n"
    [[ "${SURFACE_DETECTED:-0}" == "1" ]] && summary+="Microsoft Surface: ${SURFACE_MODEL:-detected} (best-effort — see README)\n"
    if [[ "${UMPC_DETECTED:-0}" == "1" ]]; then
        summary+="UMPC: ${UMPC_VENDOR} ${UMPC_MODEL}\n"
        [[ -n "${PANEL_ROTATION:-}" ]] && summary+="  Portrait panel: desktop rotation ${PANEL_ROTATION} (console stays sideways)\n"
    fi
    summary+="Device profile: ${DEVICE_PROFILE:-generic}\n\n"
    summary+="Disks:\n"
    local entry name size model tran
    for entry in "${AVAILABLE_DISKS[@]}"; do
        IFS='|' read -r name size model tran <<< "${entry}"
        summary+="  /dev/${name}: ${size} ${model} (${tran})\n"
    done
    summary+="\n"
    [[ ${#ESP_PARTITIONS[@]} -gt 0 ]] && summary+="ESP partitions: ${ESP_PARTITIONS[*]}\n"
    if [[ ${#DETECTED_OSES[@]} -gt 0 ]]; then
        summary+="Detected operating systems:\n"
        local p
        for p in "${!DETECTED_OSES[@]}"; do summary+="  ${p}: ${DETECTED_OSES[${p}]}\n"; done
    else
        summary+="Detected operating systems: none\n"
    fi
    echo -e "${summary}"
}
