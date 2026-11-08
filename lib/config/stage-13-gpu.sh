#!/usr/bin/env bash
# =============================================================================
# stage-13-gpu.sh - stage 13: GPU drivers (AMD / Intel / NVIDIA / Unknown)
# =============================================================================
# Plan reference: Config/Main/Plan-Main.md, section 13 (items 1-7).
#
# This is the stage that has to reboot, and a reboot is exactly where an
# installer turns into an infinite loop: if the stage is entered again after
# the reboot without a marker, it reinstalls the driver and asks to reboot
# again, forever.  Therefore:
#
#   * the done marker is written BEFORE any reboot or die (see _gpu13_finish_reboot),
#   * the Unknown branch also writes the marker (otherwise every boot retries),
#   * with no controlling terminal the stage never reboots on its own; it marks
#     itself done and tells the user to reboot by hand.
#
# Everything is idempotent: pacman runs with --needed, the kernel command line
# token is only appended when absent, and MODULES/HOOKS are rewritten only when
# the content actually has to change.
#
# Environment overrides exist for the test harness only; production leaves them
# unset and gets the real system paths.
# =============================================================================

# ---------------------------------------------------------------------------
# globals - appendix J-1, never return values through stdout
# ---------------------------------------------------------------------------
_GPU13_PACMAN=''
_GPU13_PACMAN_CONF=''
_GPU13_MKINITCPIO=''
_GPU13_MKINITCPIO_CONF=''
_GPU13_GRUB_MKCONFIG=''
_GPU13_GRUB_CFG=''
_GPU13_DEFAULT_GRUB=''
_GPU13_MODPROBE_CONF=''
_GPU13_HARDWARE_ENV=''
_GPU13_SYS_PCI=''
_GPU13_LSPCI=''
_GPU13_REBOOT=''
_GPU13_STATE_DIR=''
_GPU13_PREFIX=''
_GPU13_COUNTDOWN='10'

_GPU13_STATUS=0
_GPU13_CANCELLED=0
_GPU13_VALUE=''
_GPU13_VENDOR_NAME=''
_GPU13_ENV_GPU=''
_GPU13_ENV_VENDOR=''
_GPU13_PROBED_GPU=''
_GPU13_PROBED_VENDOR=''
_GPU13_PROBE_SOURCE=''
_GPU13_NORMALIZED=''
_GPU13_GPU=''
_GPU13_VENDOR=''
_GPU13_SOURCE=''
_GPU13_NVIDIA_DRIVER=''
_GPU13_CMDLINE_CHANGED=0
_GPU13_FILES_CHANGED=0
_GPU13_VERIFY_PACKAGES=()

# ---------------------------------------------------------------------------
# setup
# ---------------------------------------------------------------------------
# _gpu13_setup_paths - fill the path globals from the environment overrides.
_gpu13_setup_paths() {
    local stage2_root="${AIT_STAGE2_ROOT:-/var/lib/arch-auto-install}"

    _GPU13_PACMAN="${AIT_GPU13_PACMAN:-pacman}"
    _GPU13_PACMAN_CONF="${AIT_GPU13_PACMAN_CONF:-/etc/pacman.conf}"
    _GPU13_MKINITCPIO="${AIT_GPU13_MKINITCPIO:-mkinitcpio}"
    _GPU13_MKINITCPIO_CONF="${AIT_GPU13_MKINITCPIO_CONF:-/etc/mkinitcpio.conf}"
    _GPU13_GRUB_MKCONFIG="${AIT_GPU13_GRUB_MKCONFIG:-grub-mkconfig}"
    _GPU13_GRUB_CFG="${AIT_GPU13_GRUB_CFG:-}"
    _GPU13_DEFAULT_GRUB="${AIT_GPU13_DEFAULT_GRUB:-/etc/default/grub}"
    _GPU13_MODPROBE_CONF="${AIT_GPU13_MODPROBE_CONF:-/etc/modprobe.d/nvidia.conf}"
    _GPU13_HARDWARE_ENV="${AIT_GPU13_HARDWARE_ENV:-${stage2_root}/state/hardware.env}"
    _GPU13_SYS_PCI="${AIT_GPU13_SYS_PCI:-/sys/bus/pci/devices}"
    _GPU13_LSPCI="${AIT_GPU13_LSPCI:-lspci}"
    _GPU13_REBOOT="${AIT_GPU13_REBOOT:-reboot}"
    _GPU13_STATE_DIR="${AIT_STAGE2_STATE_DIR:-${stage2_root}/state}"
    _GPU13_PREFIX="${AIT_GPU13_PREFIX:-}"
    _GPU13_COUNTDOWN="${AIT_GPU13_COUNTDOWN:-10}"

    case "$_GPU13_COUNTDOWN" in
        ''|*[!0-9]*)
            log_warn "Ignoring the non-numeric countdown '${_GPU13_COUNTDOWN}'; using 10 seconds."
            _GPU13_COUNTDOWN=10
            ;;
    esac
}

# ---------------------------------------------------------------------------
# hardware detection - three levels, first success wins
# ---------------------------------------------------------------------------
# _gpu13_unquote <value> - strip the %q quoting stage 11 writes into hardware.env.
_gpu13_unquote() {
    local value="$1"

    case "$value" in
        \'*\')
            value="${value#\'}"
            value="${value%\'}"
            ;;
        \"*\")
            value="${value#\"}"
            value="${value%\"}"
            ;;
    esac
    _GPU13_VALUE="$value"
}

# _gpu13_read_hardware_env - read GPU and GPU_VENDOR out of hardware.env.
# Returns 0 only when the file is readable and carries a non-empty GPU value.
_gpu13_read_hardware_env() {
    local file="$_GPU13_HARDWARE_ENV"
    local line=''
    local key=''
    local value=''

    _GPU13_ENV_GPU=''
    _GPU13_ENV_VENDOR=''

    if [[ ! -r $file ]]; then
        return 1
    fi

    while IFS= read -r line || [[ -n $line ]]; do
        case "$line" in
            ''|'#'*)
                continue
                ;;
            *=*)
                key="${line%%=*}"
                value="${line#*=}"
                ;;
            *)
                continue
                ;;
        esac
        _gpu13_unquote "$value"
        case "$key" in
            GPU)
                _GPU13_ENV_GPU="$_GPU13_VALUE"
                ;;
            GPU_VENDOR)
                _GPU13_ENV_VENDOR="$_GPU13_VALUE"
                ;;
            *)
                ;;
        esac
    done <"$file"

    case "$_GPU13_ENV_GPU" in
        ''|Unset|unset|none)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# _gpu13_pci_vendor_name <vendor-id> - map a PCI vendor id to a vendor name.
# Result goes to _GPU13_VENDOR_NAME; returns 1 for an unknown vendor.
_gpu13_pci_vendor_name() {
    local vendor="${1,,}"

    _GPU13_VENDOR_NAME=''
    case "$vendor" in
        0x10de)
            _GPU13_VENDOR_NAME='NVIDIA'
            ;;
        0x1002)
            _GPU13_VENDOR_NAME='AMD'
            ;;
        0x8086)
            _GPU13_VENDOR_NAME='Intel'
            ;;
        0x80ee)
            _GPU13_VENDOR_NAME='VirtualBox'
            ;;
        0x15ad)
            _GPU13_VENDOR_NAME='VMware'
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# _gpu13_probe_sysfs - same walk stage 11 does: /sys/bus/pci/devices.
_gpu13_probe_sysfs() {
    local device=''
    local class=''
    local vendor=''

    _GPU13_PROBED_GPU=''
    _GPU13_PROBED_VENDOR=''
    _GPU13_PROBE_SOURCE=''

    [[ -d $_GPU13_SYS_PCI ]] || return 1

    for device in "$_GPU13_SYS_PCI"/*; do
        [[ -r "${device}/class" ]] || continue
        [[ -r "${device}/vendor" ]] || continue
        class="$(<"${device}/class")"
        case "${class,,}" in
            0x0300*|0x0302*|0x0380*)
                ;;
            *)
                continue
                ;;
        esac
        vendor="$(<"${device}/vendor")"
        if _gpu13_pci_vendor_name "$vendor"; then
            _GPU13_PROBED_GPU="$_GPU13_VENDOR_NAME"
            _GPU13_PROBED_VENDOR="${vendor,,}"
            _GPU13_PROBE_SOURCE='sysfs'
            return 0
        fi
    done
    return 1
}

# _gpu13_probe_lspci - fallback used by stage 11 as well.
_gpu13_probe_lspci() {
    local line=''

    _GPU13_PROBED_GPU=''
    _GPU13_PROBED_VENDOR=''
    _GPU13_PROBE_SOURCE=''

    command -v "$_GPU13_LSPCI" >/dev/null 2>&1 || return 1

    line="$("$_GPU13_LSPCI" 2>/dev/null \
        | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
        | head -n 1)" || true
    [[ -n $line ]] || return 1

    case "$line" in
        *NVIDIA*)
            _GPU13_PROBED_GPU='NVIDIA'
            _GPU13_PROBED_VENDOR='0x10de'
            ;;
        *AMD*|*ATI*|*Radeon*|*RADEON*)
            _GPU13_PROBED_GPU='AMD'
            _GPU13_PROBED_VENDOR='0x1002'
            ;;
        *Intel*|*INTEL*)
            _GPU13_PROBED_GPU='Intel'
            _GPU13_PROBED_VENDOR='0x8086'
            ;;
        *VirtualBox*)
            _GPU13_PROBED_GPU='VirtualBox'
            _GPU13_PROBED_VENDOR='0x80ee'
            ;;
        *VMware*)
            _GPU13_PROBED_GPU='VMware'
            _GPU13_PROBED_VENDOR='0x15ad'
            ;;
        *)
            return 1
            ;;
    esac
    _GPU13_PROBE_SOURCE='lspci'
    return 0
}

# _gpu13_probe_gpu - level 2 of the fallback chain.
_gpu13_probe_gpu() {
    if _gpu13_probe_sysfs; then
        return 0
    fi
    if _gpu13_probe_lspci; then
        return 0
    fi
    return 1
}

# _gpu13_normalize <name> - collapse everything stage 11 can write into the
# four branches this stage knows.  Anything else becomes Unknown on purpose: a
# wrong NVIDIA guess would black-screen the machine.
_gpu13_normalize() {
    case "${1:-}" in
        NVIDIA|nvidia|Nvidia|0x10de)
            _GPU13_NORMALIZED='NVIDIA'
            ;;
        AMD|amd|Amd|ATI|ati|Radeon|0x1002)
            _GPU13_NORMALIZED='AMD'
            ;;
        Intel|intel|INTEL|0x8086)
            _GPU13_NORMALIZED='Intel'
            ;;
        *)
            _GPU13_NORMALIZED='Unknown'
            ;;
    esac
}

# _gpu13_detect_gpu - three-level fallback, first success wins:
#   1. state/hardware.env written by stage 11
#   2. re-probe the live system (sysfs, then lspci)
#   3. die - never guess
_gpu13_detect_gpu() {
    _GPU13_GPU=''
    _GPU13_VENDOR=''
    _GPU13_SOURCE=''

    if _gpu13_read_hardware_env; then
        _GPU13_SOURCE='hardware.env'
        log_info "GPU vendor from ${_GPU13_HARDWARE_ENV}: ${_GPU13_ENV_GPU}${_GPU13_ENV_VENDOR:+ (${_GPU13_ENV_VENDOR})}."
    elif _gpu13_probe_gpu; then
        _GPU13_SOURCE="probe:${_GPU13_PROBE_SOURCE}"
        _GPU13_ENV_GPU="$_GPU13_PROBED_GPU"
        _GPU13_ENV_VENDOR="$_GPU13_PROBED_VENDOR"
        log_warn "${_GPU13_HARDWARE_ENV} is missing or unusable; re-probed the GPU: ${_GPU13_ENV_GPU} (via ${_GPU13_PROBE_SOURCE})."
    else
        die 'Cannot determine the GPU vendor; refusing to guess which driver to install.'
    fi

    _gpu13_normalize "$_GPU13_ENV_GPU"
    _GPU13_GPU="$_GPU13_NORMALIZED"
    _GPU13_VENDOR="$_GPU13_ENV_VENDOR"
    log_info "GPU branch: ${_GPU13_GPU} (source: ${_GPU13_SOURCE})."
}

# ---------------------------------------------------------------------------
# pacman and file helpers
# ---------------------------------------------------------------------------
# _gpu13_multilib_enabled - is [multilib] enabled in pacman.conf?
_gpu13_multilib_enabled() {
    local file="$_GPU13_PACMAN_CONF"

    [[ -r $file ]] || return 1
    # A section header line "[multilib]" that is not commented out.
    grep -q '^[[:space:]]*\[multilib\][[:space:]]*$' -- "$file" 2>/dev/null || return 1
    return 0
}

# _gpu13_pacman <args...> - run pacman, keep its progress on stderr.
_gpu13_pacman() {
    local status=0

    "$_GPU13_PACMAN" "$@" >&2 || status=$?
    _GPU13_STATUS="$status"
    return "$status"
}

# _gpu13_install <package...> - pacman -S --needed --noconfirm.
_gpu13_install() {
    if (( $# == 0 )); then
        return 0
    fi
    log_info "Installing: $*"
    _gpu13_pacman -S --needed --noconfirm "$@"
}

# _gpu13_install_common - packages every GPU branch needs (plan items 1 and 5).
_gpu13_install_common() {
    _gpu13_install linux-zen-headers linux-lts-headers dkms pciutils hwdata \
        || die 'pacman failed while installing the kernel headers and the GPU tooling.'
    _gpu13_install libvdpau vulkan-icd-loader opencl-headers opencl-clhpp \
        || die 'pacman failed while installing the Vulkan and OpenCL loaders.'
    if _gpu13_multilib_enabled; then
        _gpu13_install lib32-vulkan-icd-loader \
            || die 'pacman failed while installing the 32-bit Vulkan loader.'
    fi
}

# _gpu13_write_modprobe - plan item 3-4.
_gpu13_write_modprobe() {
    local file="$_GPU13_MODPROBE_CONF"
    local want='options nvidia_drm modeset=1'
    local dir=''

    dir="${file%/*}"
    if [[ $dir != "$file" && ! -d $dir ]]; then
        mkdir -p -- "$dir" || return 1
    fi
    if [[ -r $file ]] && grep -qxF -- "$want" "$file"; then
        log_info "${file} already carries '${want}'."
        return 0
    fi
    if ! printf '%s\n' "$want" >"$file"; then
        log_error "Cannot write ${file}."
        return 1
    fi
    _GPU13_FILES_CHANGED=$(( _GPU13_FILES_CHANGED + 1 ))
    log_ok "Wrote ${file}."
}

# _gpu13_modules_ensure <module...>
# Append the missing modules to MODULES=() in mkinitcpio.conf, keep the order
# of what is already there, and never write when nothing is missing.
_gpu13_modules_ensure() {
    local file="$_GPU13_MKINITCPIO_CONF"
    local line=''
    local tmp=''
    local inner=''
    local merged=''
    local token=''
    local want=''
    local found=0
    local changed=0
    local seen_btrfs=0

    if [[ ! -r $file ]]; then
        log_error "Cannot read ${file}; refusing to guess the initramfs module list."
        return 1
    fi

    tmp="${file}.tmp.$$"
    if ! : >"$tmp"; then
        log_error "Cannot create ${tmp}."
        return 1
    fi

    while IFS= read -r line || [[ -n $line ]]; do
        if (( found == 0 )) && [[ $line == MODULES=* ]]; then
            found=1
            inner="${line#MODULES=(}"
            inner="${inner%)}"
            merged=''
            for token in $inner; do
                [[ -n $token ]] || continue
                merged="${merged} ${token}"
                if [[ $token == 'btrfs' ]]; then
                    seen_btrfs=1
                fi
            done
            for want in "$@"; do
                case " ${merged} " in
                    *" ${want} "*)
                        ;;
                    *)
                        merged="${merged} ${want}"
                        changed=1
                        ;;
                esac
            done
            if (( seen_btrfs == 0 )); then
                merged=" btrfs${merged}"
                changed=1
            fi
            # Collapse the leading/additive whitespace into a single spacing.
            merged="${merged#"${merged%%[![:space:]]*}"}"
            line="MODULES=(${merged})"
        fi
        printf '%s\n' "$line" >>"$tmp" || { rm -f -- "$tmp"; return 1; }
    done <"$file"

    if (( found == 0 )); then
        printf 'MODULES=(%s)\n' "$*" >>"$tmp" || { rm -f -- "$tmp"; return 1; }
        changed=1
    fi

    if (( changed == 0 )); then
        rm -f -- "$tmp"
        log_info "${file} already lists every NVIDIA module."
        return 0
    fi

    if ! mv -f -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        log_error "Cannot update ${file}."
        return 1
    fi
    _GPU13_FILES_CHANGED=$(( _GPU13_FILES_CHANGED + 1 ))
    log_ok "Updated MODULES in ${file}."
}

# _gpu13_hooks_drop_kms - plan item 3-6: nvidia_drm brings its own KMS, and a
# leftover kms hook fights simpledrm on the framebuffer (black screen).
_gpu13_hooks_drop_kms() {
    local file="$_GPU13_MKINITCPIO_CONF"
    local line=''
    local tmp=''
    local inner=''
    local merged=''
    local token=''
    local found=0
    local changed=0

    if [[ ! -r $file ]]; then
        log_error "Cannot read ${file}; refusing to guess the initramfs hook list."
        return 1
    fi

    tmp="${file}.tmp.$$"
    if ! : >"$tmp"; then
        log_error "Cannot create ${tmp}."
        return 1
    fi

    while IFS= read -r line || [[ -n $line ]]; do
        if (( found == 0 )) && [[ $line == HOOKS=* ]]; then
            found=1
            inner="${line#HOOKS=(}"
            inner="${inner%)}"
            merged=''
            for token in $inner; do
                [[ -n $token ]] || continue
                if [[ $token == 'kms' ]]; then
                    changed=1
                    continue
                fi
                merged="${merged} ${token}"
            done
            merged="${merged#"${merged%%[![:space:]]*}"}"
            if (( changed == 0 )); then
                rm -f -- "$tmp"
                log_info "${file} has no kms hook, nothing to remove."
                return 0
            fi
            line="HOOKS=(${merged})"
        fi
        printf '%s\n' "$line" >>"$tmp" || { rm -f -- "$tmp"; return 1; }
    done <"$file"

    if (( found == 0 )); then
        rm -f -- "$tmp"
        log_error "${file} has no HOOKS=() line; refusing to edit it blind."
        return 1
    fi

    if ! mv -f -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        log_error "Cannot update ${file}."
        return 1
    fi
    _GPU13_FILES_CHANGED=$(( _GPU13_FILES_CHANGED + 1 ))
    log_ok "Removed the kms hook from ${file} (nvidia_drm provides KMS)."
}

# _gpu13_cmdline_append <token> - plan item 3-7.
# Appends the token to GRUB_CMDLINE_LINUX_DEFAULT; never rewrites the line, so
# what stage 9 wrote there (nowatchdog modprobe.blacklist=...) survives.
_gpu13_cmdline_append() {
    local token="$1"
    local file="$_GPU13_DEFAULT_GRUB"
    local line=''
    local tmp=''
    local done=0

    _GPU13_CMDLINE_CHANGED=0

    if [[ ! -r $file ]]; then
        log_error "Cannot read ${file}; the kernel command line cannot be updated."
        return 1
    fi
    if grep -qF -- "$token" "$file" 2>/dev/null; then
        log_info "${file} already carries ${token}."
        return 0
    fi

    tmp="${file}.tmp.$$"
    if ! : >"$tmp"; then
        log_error "Cannot create ${tmp}."
        return 1
    fi

    while IFS= read -r line || [[ -n $line ]]; do
        if (( done == 0 )) && [[ $line == GRUB_CMDLINE_LINUX_DEFAULT=* ]]; then
            done=1
            case "$line" in
                *\")
                    line="${line%\"} ${token}\""
                    ;;
                *)
                    line="${line} ${token}"
                    ;;
            esac
        fi
        printf '%s\n' "$line" >>"$tmp" || { rm -f -- "$tmp"; return 1; }
    done <"$file"

    if (( done == 0 )); then
        rm -f -- "$tmp"
        log_error "${file} has no GRUB_CMDLINE_LINUX_DEFAULT line; cannot add ${token}."
        return 1
    fi

    if ! mv -f -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        log_error "Cannot update ${file}."
        return 1
    fi
    _GPU13_CMDLINE_CHANGED=1
    _GPU13_FILES_CHANGED=$(( _GPU13_FILES_CHANGED + 1 ))
    log_ok "Added ${token} to the kernel command line in ${file}."
}

# _gpu13_mkinitcpio - rebuild every initramfs.
_gpu13_mkinitcpio() {
    log_info 'Rebuilding the initramfs (mkinitcpio -P).'
    "$_GPU13_MKINITCPIO" -P >&2 || {
        log_error 'mkinitcpio -P failed; the initramfs does not match the new configuration.'
        return 1
    }
    log_ok 'initramfs rebuilt.'
}

# _gpu13_pick_grub_cfg - result in _GPU13_GRUB_CFG (plan item 3-9).
_gpu13_pick_grub_cfg() {
    local prefix="$_GPU13_PREFIX"

    if [[ -n $_GPU13_GRUB_CFG ]]; then
        return 0
    fi
    if [[ -e "${prefix}/efi/grub/grub.cfg" || -d "${prefix}/efi/grub" ]]; then
        _GPU13_GRUB_CFG="${prefix}/efi/grub/grub.cfg"
        return 0
    fi
    _GPU13_GRUB_CFG="${prefix}/boot/grub/grub.cfg"
}

# _gpu13_grub_mkconfig - regenerate grub.cfg and prove it carries the token.
_gpu13_grub_mkconfig() {
    local cfg=''

    _gpu13_pick_grub_cfg
    cfg="$_GPU13_GRUB_CFG"

    log_info "Regenerating ${cfg} (grub-mkconfig)."
    if ! "$_GPU13_GRUB_MKCONFIG" -o "$cfg" >&2; then
        log_error "grub-mkconfig -o ${cfg} failed."
        return 1
    fi
    if [[ ! -s $cfg ]]; then
        log_error "${cfg} is empty after grub-mkconfig."
        return 1
    fi
    if ! grep -qF -- 'nvidia_drm.modeset=1' "$cfg"; then
        log_error "${cfg} does not carry nvidia_drm.modeset=1; the driver would load without modesetting."
        return 1
    fi
    if ! grep -qF -- 'menuentry' "$cfg"; then
        log_error "${cfg} has no menuentry; GRUB would not boot anything."
        return 1
    fi
    log_ok "${cfg} regenerated and verified."
}

# ---------------------------------------------------------------------------
# verification - plan item 6, warnings only, never blocks the reboot
# ---------------------------------------------------------------------------
_gpu13_verify() {
    local pkg=''
    local module=''
    local found=0
    local dri=''
    local icd=''

    for pkg in "${_GPU13_VERIFY_PACKAGES[@]}"; do
        if ! "$_GPU13_PACMAN" -Q "$pkg" >/dev/null 2>&1; then
            log_warn "Verification: package ${pkg} is not installed although stage 13 asked for it."
        fi
    done

    for module in "${_GPU13_PREFIX}/usr/lib/modules"/*/; do
        [[ -d $module ]] || continue
        case "$_GPU13_GPU" in
            NVIDIA)
                if compgen -G "${module}nvidia.ko*" >/dev/null; then
                    found=1
                fi
                ;;
            *)
                if compgen -G "${module}amdgpu.ko*" >/dev/null; then
                    found=1
                fi
                ;;
        esac
    done
    if (( found == 0 )); then
        log_warn "Verification: no kernel module was found under ${_GPU13_PREFIX}/usr/lib/modules."
    fi

    case "$_GPU13_GPU" in
        NVIDIA)
            dri="${_GPU13_PREFIX}/usr/lib/dri/nvidia_drv_video.so"
            icd="${_GPU13_PREFIX}/usr/share/vulkan/icd.d/nvidia_icd.json"
            ;;
        AMD)
            dri="${_GPU13_PREFIX}/usr/lib/dri/radeonsi_dri.so"
            icd="${_GPU13_PREFIX}/usr/share/vulkan/icd.d/radeon_icd.x86_64.json"
            ;;
        Intel)
            dri="${_GPU13_PREFIX}/usr/lib/dri/iHD_drv_video.so"
            icd="${_GPU13_PREFIX}/usr/share/vulkan/icd.d/intel_icd.x86_64.json"
            ;;
        *)
            dri=''
            icd=''
            ;;
    esac
    if [[ -n $dri && ! -e $dri ]]; then
        log_warn "Verification: ${dri} is missing; hardware video decoding may not work."
    fi
    if [[ -n $icd && ! -e $icd ]]; then
        log_warn "Verification: ${icd} is missing; Vulkan may not find the driver."
    fi

    log_info 'Checks after the driver install are done; after the desktop is in place, run "vulkaninfo --summary" and "vainfo".'
}

# ---------------------------------------------------------------------------
# branches
# ---------------------------------------------------------------------------
# _gpu13_branch_amd - plan item 4.
_gpu13_branch_amd() {
    log_info 'AMD GPU: amdgpu is part of the kernel, so neither the command line nor MODULES change.'

    _gpu13_install_common
    _gpu13_install mesa vulkan-radeon libva-mesa-driver \
        || die 'pacman failed while installing the AMD graphics stack.'
    if _gpu13_multilib_enabled; then
        _gpu13_install lib32-mesa lib32-vulkan-radeon \
            || die 'pacman failed while installing the 32-bit AMD graphics stack.'
    else
        log_info 'multilib is not enabled; skipping the 32-bit AMD packages.'
    fi
    _gpu13_mkinitcpio || die 'mkinitcpio -P failed; the initramfs was not rebuilt.'

    _GPU13_VERIFY_PACKAGES=(mesa vulkan-radeon)
}

# _gpu13_branch_intel - the plan has no Intel branch; mirrors the AMD one.
_gpu13_branch_intel() {
    log_info 'Intel GPU: i915/xe are part of the kernel, so neither the command line nor MODULES change.'

    _gpu13_install_common
    _gpu13_install mesa vulkan-intel intel-media-driver \
        || die 'pacman failed while installing the Intel graphics stack.'
    if _gpu13_multilib_enabled; then
        _gpu13_install lib32-mesa lib32-vulkan-intel \
            || die 'pacman failed while installing the 32-bit Intel graphics stack.'
    else
        log_info 'multilib is not enabled; skipping the 32-bit Intel packages.'
    fi
    _gpu13_mkinitcpio || die 'mkinitcpio -P failed; the initramfs was not rebuilt.'

    _GPU13_VERIFY_PACKAGES=(mesa vulkan-intel)
}

# _gpu13_ask_nvidia_driver - plan item 3-2.
_gpu13_ask_nvidia_driver() {
    local answer=''
    local attempts=0

    _GPU13_NVIDIA_DRIVER=''

    if [[ -n ${AIT_GPU13_NVIDIA_DRIVER:-} ]]; then
        case "${AIT_GPU13_NVIDIA_DRIVER}" in
            nvidia-dkms|nvidia-open-dkms)
                _GPU13_NVIDIA_DRIVER="${AIT_GPU13_NVIDIA_DRIVER}"
                log_info "NVIDIA driver forced by AIT_GPU13_NVIDIA_DRIVER: ${_GPU13_NVIDIA_DRIVER}."
                return 0
                ;;
            *)
                die "AIT_GPU13_NVIDIA_DRIVER must be 'nvidia-dkms' or 'nvidia-open-dkms', got '${AIT_GPU13_NVIDIA_DRIVER}'."
                ;;
        esac
    fi

    while (( attempts < 5 )); do
        attempts=$(( attempts + 1 ))
        answer="$(read_answer 'Is this card Turing or newer (RTX 20 series / GTX 16 series and later)? [Y/n] ' 'y')"
        case "${answer,,}" in
            ''|y|yes)
                _GPU13_NVIDIA_DRIVER='nvidia-open-dkms'
                log_info 'Using nvidia-open-dkms (open kernel modules).'
                return 0
                ;;
            n|no)
                _GPU13_NVIDIA_DRIVER='nvidia-dkms'
                log_info 'Using nvidia-dkms (proprietary kernel modules).'
                return 0
                ;;
            *)
                log_warn "Please answer y or n (got '${answer}')."
                ;;
        esac
    done
    die 'No valid answer about the NVIDIA card generation after 5 attempts.'
}

# _gpu13_branch_nvidia - plan item 3.
_gpu13_branch_nvidia() {
    local driver=''
    local -a packages=()

    if command -v "$_GPU13_LSPCI" >/dev/null 2>&1; then
        "$_GPU13_LSPCI" -nn 2>/dev/null \
            | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
            | head -n 3 >&2 || true
    fi

    _gpu13_ask_nvidia_driver
    driver="$_GPU13_NVIDIA_DRIVER"

    packages=("$driver" nvidia-utils nvidia-settings libva-nvidia-driver libxnvctrl)
    if _gpu13_multilib_enabled; then
        packages+=(lib32-nvidia-utils lib32-opencl-nvidia)
    else
        log_info 'multilib is not enabled; skipping the 32-bit NVIDIA packages.'
    fi

    _gpu13_install_common
    _gpu13_install "${packages[@]}" \
        || die "pacman failed while installing ${driver} and its userspace tools."

    _gpu13_write_modprobe || die 'Cannot write /etc/modprobe.d/nvidia.conf.'
    _gpu13_modules_ensure btrfs nvidia nvidia_modeset nvidia_uvm nvidia_drm \
        || die 'Cannot add the NVIDIA modules to mkinitcpio MODULES.'
    _gpu13_hooks_drop_kms || die 'Cannot remove the kms hook from mkinitcpio HOOKS.'
    _gpu13_cmdline_append 'nvidia_drm.modeset=1' \
        || die 'Cannot add nvidia_drm.modeset=1 to the kernel command line.'
    _gpu13_mkinitcpio || die 'mkinitcpio -P failed; the initramfs was not rebuilt.'
    _gpu13_grub_mkconfig || die 'grub-mkconfig failed after the NVIDIA install.'

    _GPU13_VERIFY_PACKAGES=(nvidia-utils "$driver")
}

# _gpu13_branch_unknown - plan: install nothing, but mark the stage done.
# Without the marker every reboot would re-enter this stage forever.
_gpu13_branch_unknown() {
    log_warn 'Stage 13 skipped driver installation because the GPU vendor is Unknown.'
    log_info 'Virtual machines and unrecognised adapters keep the kernel modesetting driver; install a driver by hand if you need one.'
    stage_mark_done 13 gpu \
        || die 'Cannot write the stage 13 marker; the installer would retry this stage on every boot.'
    return 0
}

# ---------------------------------------------------------------------------
# reboot strategy (user decision, 2026-11-08 15:21)
# ---------------------------------------------------------------------------
# _gpu13_countdown <seconds>
# Enter reboots immediately, "n" or Ctrl-C cancels.  Result: _GPU13_CANCELLED.
_gpu13_countdown() {
    local left="$1"
    local key=''
    local rc=0

    _GPU13_CANCELLED=0
    trap ' _GPU13_CANCELLED=1' INT
    while (( left > 0 )); do
        printf '\rRebooting in %2d s - Enter = now, n or Ctrl-C = cancel ' "$left" >/dev/tty
        key=''
        rc=0
        IFS= read -r -t 1 -n 1 key </dev/tty || rc=$?
        if (( _GPU13_CANCELLED == 1 )); then
            break
        fi
        case "$key" in
            n|N)
                _GPU13_CANCELLED=1
                break
                ;;
            '')
                if (( rc == 0 )); then
                    break
                fi
                ;;
            *)
                ;;
        esac
        if (( rc > 128 )); then
            left=$(( left - 1 ))
        fi
    done
    trap - INT
    printf '\n' >/dev/tty 2>/dev/null || true
}

# _gpu13_finish_reboot - the marker is written FIRST, always.
_gpu13_finish_reboot() {
    local answer=''
    local attempts=0

    stage_mark_done 13 gpu \
        || die 'Cannot write the stage 13 marker; refusing to reboot into a stage that would run again.'
    rm -f -- "${_GPU13_STATE_DIR}/.running" 2>/dev/null || true

    if ! _ait_tty_usable; then
        log_warn 'No controlling terminal: the installer will not reboot on its own.'
        die 'GPU driver installed. A reboot is required. Re-run the installer after rebooting.'
    fi

    while (( attempts < 5 )); do
        attempts=$(( attempts + 1 ))
        answer="$(read_answer 'Reboot now? [Y/n] ' 'y')"
        case "${answer,,}" in
            ''|y|yes)
                _gpu13_countdown "$_GPU13_COUNTDOWN"
                if (( _GPU13_CANCELLED == 1 )); then
                    die 'Reboot cancelled. Re-run the installer after rebooting.'
                fi
                log_ok 'Rebooting now.'
                "$_GPU13_REBOOT" || die 'The reboot command failed; reboot by hand and re-run the installer.'
                die 'The reboot command returned without rebooting; reboot by hand and re-run the installer.'
                ;;
            n|no)
                die 'GPU driver installed. A reboot is required. Re-run the installer after rebooting.'
                ;;
            *)
                log_warn "Please answer y or n (got '${answer}')."
                ;;
        esac
    done
    die 'No valid answer about rebooting; not rebooting. Re-run the installer after rebooting.'
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------
# stage_13_gpu - runs inside the stage 2 session, scheduled by run_stage.
stage_13_gpu() {
    local uid=''

    printf '\n' >&2
    log_info 'Stage 13: GPU drivers (AMD / Intel / NVIDIA / Unknown).'

    uid="$(id -u)"
    if [[ $uid != '0' ]]; then
        die "Stage 13 must run as root (current uid is ${uid})."
    fi

    _gpu13_setup_paths
    _gpu13_detect_gpu

    case "$_GPU13_GPU" in
        AMD)
            _gpu13_branch_amd
            ;;
        Intel)
            _gpu13_branch_intel
            ;;
        NVIDIA)
            _gpu13_branch_nvidia
            ;;
        Unknown|*)
            _gpu13_branch_unknown
            return 0
            ;;
    esac

    _gpu13_verify
    _gpu13_finish_reboot

    log_ok 'Stage 13 finished.'
}
