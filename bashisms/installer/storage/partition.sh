#!/usr/bin/env bash
set -Eeuo pipefail

_get_root_partition_num() {
    local use_swap="$1"
    if [[ "${use_swap}" == "yes" ]]; then
        echo 3
    else
        echo 2
    fi
}

_partition_wipe() {
    local disk="$1"
    log_info "Preparing disk ${disk}..."
    swapoff -a 2>/dev/null || true
    umount -R /mnt 2>/dev/null || true
    zpool export -a 2>/dev/null || true
    vgchange -an 2>/dev/null || true
    dmsetup remove_all 2>/dev/null || true

    log_info "Wiping existing signatures..."
    wipefs --all --force "${disk}"
    sgdisk --zap-all "${disk}" 2>/dev/null || true
    dd if=/dev/zero of="${disk}" bs=1M count=32 conv=fsync status=none 2>/dev/null || true
    partprobe "${disk}" 2>/dev/null || true
    udevadm settle
    sleep 1
    blockdev --rereadpt "${disk}" 2>/dev/null || true
}

_partition_layout_bios() {
    local disk="$1" use_swap="$2" swap_size_mb="$3"

    log_info "Creating MBR partition layout..."
    parted -s "${disk}" mklabel msdos
    parted -s "${disk}" mkpart primary 1MiB 2MiB
    if [[ "${use_swap}" == "yes" ]]; then
        local swap_end=$(( 2 + swap_size_mb ))MiB
        parted -s "${disk}" mkpart primary linux-swap 2MiB "${swap_end}"
        parted -s "${disk}" mkpart primary "${swap_end}" 100%
    else
        parted -s "${disk}" mkpart primary 2MiB 100%
    fi
    partprobe "${disk}" 2>/dev/null || true
    udevadm settle
    sleep 2

    local root_num
    root_num=$(_get_root_partition_num "${use_swap}")
    [[ -b "$(get_partition_name "${disk}" "${root_num}")" ]] || die 'root partition not created'
    if [[ "${use_swap}" == "yes" ]]; then
        [[ -b "$(get_partition_name "${disk}" 2)" ]] || die 'swap partition not created'
    fi
}

_partition_layout_uefi() {
    local disk="$1" use_swap="$2" swap_size_mb="$3"

    log_info "Creating GPT partition layout..."
    sgdisk -n 1:0:+1024M -t 1:ef00 "${disk}"
    if [[ "${use_swap}" == "yes" ]]; then
        sgdisk -n 2:0:+"${swap_size_mb}M" -t 2:8200 "${disk}"
        sgdisk -n 3:0:0 -t 3:8300 "${disk}"
    else
        sgdisk -n 2:0:0 -t 2:8300 "${disk}"
    fi

    partprobe "${disk}" 2>/dev/null || true
    udevadm settle
    sleep 2
    blockdev --rereadpt "${disk}" 2>/dev/null || true

    [[ -b "$(get_partition_name "${disk}" 1)" ]] || die 'EFI partition not created'
    local root_num
    root_num=$(_get_root_partition_num "${use_swap}")
    [[ -b "$(get_partition_name "${disk}" "${root_num}")" ]] || die 'root partition not created'
    if [[ "${use_swap}" == "yes" ]]; then
        [[ -b "$(get_partition_name "${disk}" 2)" ]] || die 'swap partition not created'
    fi
}

_mark_partition_lvm() {
    local disk="$1" part_num="$2"
    if [[ "${ARTIX_BOOT_MODE:-uefi}" == "bios" ]]; then
        parted -s "${disk}" set "${part_num}" lvm on
    else
        sgdisk -t "${part_num}:8e00" "${disk}"
    fi
    partprobe "${disk}" 2>/dev/null || true
    udevadm settle
}

_partition_luks_on_lvm() {
    local target="$1"
    dmsetup remove cryptlvm 2>/dev/null || true
    wipefs -af "${target}" || true
    log_info "Formatting LUKS container on ${target}..."
    (
        set +x
        unset BASH_XTRACEFD
        printf '%s' "$(state_get LUKS_PASS)" | cryptsetup luksFormat --batch-mode --type luks2 --pbkdf pbkdf2 "${target}" -
    ) || die "LUKS format failed on ${target}"
    log_info "Opening LUKS container..."
    (
        set +x
        unset BASH_XTRACEFD
        printf '%s' "$(state_get LUKS_PASS)" | cryptsetup luksOpen "${target}" cryptlvm -
    ) || die "LUKS open failed on ${target}"
    [[ -b /dev/mapper/cryptlvm ]] || die "LUKS mapper /dev/mapper/cryptlvm not created"

    if [[ "$(state_get LUKS_KEYFILE no)" == "yes" ]]; then
        _create_luks_keyfile "${target}"
    fi
}

_partition_setup_lvm() {
    local disk="$1" root_part="$2" root_part_num="$3"

    log_info "Setting up LVM..."
    _mark_partition_lvm "${disk}" "${root_part_num}"

    local vg_name
    vg_name="$(state_get LVM_VG_NAME vg0)"
    if vgdisplay "${vg_name}" &>/dev/null; then
        vg_name=$(tui_input "LVM" "Volume group '${vg_name}' already exists. Enter new name:" "vg1") || die "LVM cancelled"
    fi
    state_set LVM_VG_NAME "${vg_name}"

    local lvm_target="${root_part}"
    if [[ "$(state_get USE_LUKS no)" == "yes" ]]; then
        _partition_luks_on_lvm "${root_part}"
        lvm_target="/dev/mapper/cryptlvm"
    fi

    xtrace_safe pvcreate -ff "${lvm_target}" || die "pvcreate failed"
    xtrace_safe vgcreate "${vg_name}" "${lvm_target}" || die "vgcreate failed"
    xtrace_safe lvcreate -L 20G -n root "${vg_name}" || die "lvcreate root failed"
    if ! xtrace_safe lvcreate -L 8G -n home "${vg_name}"; then
        log_warn "lvcreate home LV failed (likely insufficient VG space) — no /home LV will be created"
    fi
    if ! xtrace_safe lvcreate -l 100%FREE -n data "${vg_name}"; then
        log_warn "lvcreate data LV failed (no free space) — no /data LV will be created"
    fi
}

partition_disk() {
    local disk swap_type swap_size
    disk="$(state_get DISK)"
    [[ -n "${disk}" ]] || die 'no disk selected'
    [[ -b "${disk}" ]] || die 'invalid disk device'
    [[ "$(lsblk -dno TYPE "${disk}" 2>/dev/null)" == "disk" ]] || die "Target ${disk} is not a whole disk (type: $(lsblk -dno TYPE "${disk}" 2>/dev/null || echo unknown))"
    swap_type="$(state_get SWAP_ENABLED none)"
    swap_size="$(state_get SWAP_SIZE 0)"

    local use_swap="no"
    if [[ "${swap_type}" == "partition" ]]; then
        use_swap="yes"
        local _orig_swap="${swap_size}"
        swap_size="$(parse_size_to_mb "${swap_size}")"
        [[ -n "${swap_size}" && "${swap_size}" -gt 0 ]] || die "Invalid SWAP_SIZE: '${_orig_swap}' (could not parse to MB)"
    fi

    _partition_wipe "${disk}"

    if [[ "${ARTIX_BOOT_MODE:-uefi}" == "bios" ]]; then
        _partition_layout_bios "${disk}" "${use_swap}" "${swap_size}"
    else
        _partition_layout_uefi "${disk}" "${use_swap}" "${swap_size}"
    fi

    if [[ "$(state_get USE_LVM no)" == "yes" ]]; then
        local root_num root_part
        root_num=$(_get_root_partition_num "${use_swap}")
        root_part=$(get_partition_name "${disk}" "${root_num}")
        _partition_setup_lvm "${disk}" "${root_part}" "${root_num}"
    fi

    if [[ "${ARTIX_BOOT_MODE:-uefi}" != "bios" ]]; then
        state_set EFI_PART "$(get_partition_name "${disk}" 1)"
    fi
    local _root_num
    _root_num=$(_get_root_partition_num "${use_swap}")
    state_set ROOT_PART "$(get_partition_name "${disk}" "${_root_num}")"
    if [[ "${use_swap}" == "yes" ]]; then
        state_set SWAP_PART "$(get_partition_name "${disk}" 2)"
    fi

    log_info "Partitioning complete."
}