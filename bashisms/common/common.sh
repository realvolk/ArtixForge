#!/usr/bin/env bash
set -Eeuo pipefail;

LOG_FILE="/tmp/artix-installer/install.log"
CHROOT_LOG="/mnt/var/log/artix-installer.log"
WARNING_LOG=""

_ensure_log_dirs() {
    mkdir -p "$(dirname "${LOG_FILE}")"
    [[ -d /mnt ]] && mkdir -p "$(dirname "${CHROOT_LOG}")" 2>/dev/null || true
}

theme_ansi() {
    local gum_code="${1:-212}"
    case "${gum_code}" in
        212) printf '\e[38;5;212m' ;;
        39)  printf '\e[38;5;39m' ;;
        245) printf '\e[38;5;245m' ;;
        250) printf '\e[38;5;250m' ;;
        3)   printf '\e[38;5;3m' ;;
        34)  printf '\e[38;5;34m' ;;
        117) printf '\e[38;5;117m' ;;
        196) printf '\e[38;5;196m' ;;
        255) printf '\e[38;5;255m' ;;
        11)  printf '\e[38;5;11m' ;;
        *)   printf '\e[38;5;%sm' "${gum_code}" ;;
    esac
}

log_info() {
    local msg="${1}"
    local colour
    colour=$(theme_ansi "${GUM_ACCENT_COLOR:-34}")
    _ensure_log_dirs
    printf '%s[*] %s\e[0m\n' "${colour}" "${msg}" | tee -a "${LOG_FILE}" >&2
    [[ -d /mnt ]] && printf '[*] %s\n' "${msg}" >> "${CHROOT_LOG}" 2>/dev/null || true
}

log_warn() {
    local msg="${1}"
    local colour
    colour=$(theme_ansi "${GUM_TITLE_COLOR:-212}")
    _ensure_log_dirs
    printf '%s[!] %s\e[0m\n' "${colour}" "${msg}" | tee -a "${LOG_FILE}" >&2
    [[ -d /mnt ]] && printf '[!] %s\n' "${msg}" >> "${CHROOT_LOG}" 2>/dev/null || true
}

log_error() {
    local msg="${1}"
    _ensure_log_dirs
    printf '\e[1;31m[✗] %s\e[0m\n' "${msg}" | tee -a "${LOG_FILE}" >&2
}

die() {
    local reason="${1:-unknown error}"
    log_error "${reason^}"
    exit 1
}

warn() {
    local message="${1:-warning}"
    log_warn "${message^}"
}

warn_collect() {
    local msg="${1}"
    WARNING_LOG="${WARNING_LOG}  - ${msg}\n"
    log_warn "${msg}"
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die 'must be run as root'
}

_enable_debug_mode() {
    export ARTIX_DEBUG='true'
    mkdir -p /tmp/artix-installer/logs
    exec 19> "/tmp/artix-installer/logs/artix-debug.log"
    export BASH_XTRACEFD=19
    export PS4='+ ${BASH_SOURCE##*/}:${LINENO}:${FUNCNAME[*]:-}: '
    set -x
    trap '_rc=$?; printf "!!! ERROR at %s:%s in %s (rc=%s)\n" "${BASH_SOURCE##*/}" "${LINENO}" "${FUNCNAME[*]:-main}" "$_rc" >&19; installer_error "$_rc" "${LINENO}"' ERR
}

_refresh_mirrors() {
    log_info "Refreshing mirrors and retrying..."
    if [[ -f /etc/pacman.d/mirrorlist.orig ]]; then
        cp /etc/pacman.d/mirrorlist.orig /etc/pacman.d/mirrorlist
    fi
    pacman -Syy --noconfirm 2>/dev/null || true
}

_self_update_and_reexec() {
    local origin="${ARTIX_ORIGIN_DIR:-${BASE_DIR:-}}"
    local update_dir="/tmp/artixforge-update"

    if [[ -z "${origin}" || ! -d "${origin}" ]]; then
        log_error "Cannot determine installer origin directory; update manually."
        return 1
    fi

    if [[ ! -d "${origin}/.git" ]]; then
        log_warn "Installed from a package (no .git at ${origin})."
        log_warn "Update via: sudo pacman -Syu artixforge"
        return 1
    fi

    local current_branch
    current_branch="$(git -C "${origin}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"

    log_info "Updating ArtixForge from GitHub..."
    rm -rf "${update_dir}"
    git clone --depth 1 --branch "${current_branch}" \
        https://github.com/realvolk/ArtixForge.git "${update_dir}" || {
        log_warn "Update failed – check network"
        return 1
    }
    if [[ ! -f "${update_dir}/install" ]]; then
        log_warn "Update failed – invalid payload (no install script)"
        rm -rf "${update_dir}"
        return 1
    fi
    find "${origin}" -mindepth 1 -maxdepth 1 ! -name '.git' -exec rm -rf {} +
    cp -a "${update_dir}/." "${origin}/"
    chmod +x "${origin}/install"
    rm -rf "${update_dir}"

    log_info "ArtixForge updated at ${origin}. Restarting..."
    unset ARTIX_RUNTIME_DIR
    exec "${origin}/install"
}

recoverable_error() {
    local msg="${1}"
    log_error "${msg}"

    if ! command -v gum &>/dev/null || [[ ! -c /dev/tty ]]; then
        return 1
    fi

    local action
    action=$(tui_menu "Error" "${msg}" \
        "Retry" \
        "Retry with Debug Mode (writes detailed log)" \
        "Refresh mirrors and retry" \
        "Update ArtixForge and retry" \
        "Abort") || return 1

    case "${action}" in
        "Retry")
            return 0
            ;;
        "Retry with Debug"*)
            _enable_debug_mode
            log_info "Debug mode enabled — retrying..."
            return 0
            ;;
        "Refresh mirrors"*)
            _refresh_mirrors
            return 0
            ;;
        "Update ArtixForge"*)
            if _self_update_and_reexec; then
                return 0
            fi
            return 1
            ;;
        "Abort")
            die "Installation aborted by user"
            ;;
        *)
            return 1
            ;;
    esac
}

_probe_internet() {
    if [[ -d /mnt/repo || -d /run/artix/repo ]]; then
        export ALLOW_OFFLINE=yes
        log_info "Local repository detected – enabling offline mode"
        return 0
    fi

    if command -v dig &>/dev/null && dig +short +timeout=3 cloudflare.com &>/dev/null; then
        return 0
    fi
    if command -v nslookup &>/dev/null && nslookup -timeout=3 cloudflare.com &>/dev/null; then
        return 0
    fi
    if command -v curl &>/dev/null && curl -fsSL --max-time 5 https://1.1.1.1 &>/dev/null; then
        return 0
    fi
    if command -v ping &>/dev/null && ping -c 1 -W 3 1.1.1.1 &>/dev/null; then
        return 0
    fi
    return 1
}

require_internet() {
    _probe_internet && return 0

    if [[ "${ALLOW_OFFLINE:-no}" == "yes" ]]; then
        warn 'continuing in offline mode'
        return 0
    fi

    warn 'no internet connection detected'

    while true; do
        if ! tui_yesno "Network Setup" "No internet detected. Configure network now?"; then
            recoverable_error 'no internet connection' && continue
            return 1
        fi

        local net_type
        net_type=$(tui_menu "Network Type" "Select connection type:" \
            "DHCP (automatic)" \
            "WiFi" \
            "Static IP") || { recoverable_error 'no internet connection' && continue; return 1; }

        case "${net_type}" in
            *DHCP*)
                dhcpcd -q 2>/dev/null || true
                ;;
            *WiFi*)
                command -v iwctl &>/dev/null || pacman -S --noconfirm iwd || {
                    log_warn "Could not install iwd."
                    recoverable_error 'WiFi setup failed' && continue
                    return 1
                }
                iwctl station list
                local wifi_iface wifi_ssid wifi_pass
                wifi_iface=$(iwctl station list | grep -oP 'wlan\S+' | head -n1)
                [[ -n "${wifi_iface}" ]] || wifi_iface=$(tui_input "WiFi" "Enter wireless interface:" "wlan0")
                wifi_ssid=$(tui_input "WiFi" "Enter SSID:")
                wifi_pass=$(tui_password "WiFi" "Enter passphrase:")
                if ! iwctl station "${wifi_iface}" connect "${wifi_ssid}" --passphrase "${wifi_pass}"; then
                    log_warn "WiFi connection failed."
                    recoverable_error 'WiFi connection failed' && continue
                    return 1
                fi
                ;;
            *Static*)
                local ip mask gw dns iface
                ip=$(tui_input "Static IP" "IP address:" "192.168.1.100")
                mask=$(tui_input "Static IP" "Netmask (CIDR):" "24")
                gw=$(tui_input "Static IP" "Gateway:" "192.168.1.1")
                dns=$(tui_input "Static IP" "DNS server:" "1.1.1.1")
                iface=$(ip route | grep default | grep -oP 'dev \K\S+' | head -n1)
                [[ -n "${iface}" ]] || iface=$(tui_input "Static IP" "Interface:" "eth0")
                ip addr add "${ip}/${mask}" dev "${iface}" 2>/dev/null || true
                ip route add default via "${gw}" 2>/dev/null || true
                echo "nameserver ${dns}" > /etc/resolv.conf
                ;;
            *)
                return 1
                ;;
        esac

        if _probe_internet; then
            log_info "Network configured successfully."
            return 0
        fi

        if ! recoverable_error 'network configuration failed. No internet connection'; then
            return 1
        fi
    done
}

get_partition_name() {
    local disk="${1}"
    local partition="${2}"
    if [[ "${disk}" =~ ^/dev/(nvme|mmcblk|loop) ]]; then
        printf '%sp%s\n' "${disk}" "${partition}"
    else
        printf '%s%s\n' "${disk}" "${partition}"
    fi
}

command_exists() {
    command -v "${1}" &>/dev/null
}

ensure_dirs() {
    mkdir -p /tmp/artix-installer/{stages,logs}
}

validate_display_stack() {
    local x_stack
    x_stack="$(state_get X_STACK xorg | tr -d '[:space:]')"

    if [[ "${x_stack}" != "xorg" ]]; then
        return 0
    fi

    if artix-chroot /mnt pacman -Qq xlibre-xserver &>/dev/null; then
        log_error "xlibre-xserver is installed but Xorg was selected."
        log_error "Remove xlibre-xserver manually or perform a clean installation."
        return 1
    fi
    return 0
}

check_disk_space() {
    local required_gb="${1:-5}" target="${2:-/mnt}"
    local avail_gb
    avail_gb=$(df -BG --output=avail "${target}" 2>/dev/null | tail -1 | tr -d ' G')
    if [[ -n "${avail_gb}" && "${avail_gb}" -lt "${required_gb}" ]]; then
        log_error "Low disk space on ${target}: ${avail_gb}GB available, ${required_gb}GB needed"
        if ! tui_yesno "Low Disk Space" "Only ${avail_gb}GB free on ${target}. Continue anyway?"; then
            recoverable_error "Not enough disk space"
        fi
    fi
}

xtrace_safe() {
    (
        set +x
        unset BASH_XTRACEFD
        exec 19>&- 2>/dev/null || true
        "$@"
    )
}

retry_command() {
    local desc="${1}"; shift
    local retries=3 delay=5
    local log_dir="/tmp/artix-installer/logs"
    mkdir -p "${log_dir}"

    local i output rc
    for ((i=1; i<=retries; i++)); do
        set +e
        output=$("$@" 2>&1)
        rc=$?
        set -e

        if [[ ${rc} -eq 0 ]]; then
            return 0
        fi

        printf '\n=== %s (attempt %d/%d, rc=%d) ===\n%s\n' \
            "${desc}" "${i}" "${retries}" "${rc}" "${output}" \
            >> "${log_dir}/retry.log"

        if echo "${output}" | grep -qiE 'target not found|unresolvable package conflicts|failed to prepare transaction|could not find database'; then
            log_error "${desc} failed with a deterministic error — not retrying"
            log_error "See ${log_dir}/retry.log for details"
            return 1
        fi

        if echo "${output}" | grep -qiE 'signature.*(invalid|corrupted)|PGP.*invalid|unknown trust'; then
            log_error "${desc} failed with signature errors — keyring may be corrupted"
            recoverable_error "${desc} failed — signature verification error. Keyring may need repair." && continue
            return 1
        fi

        if echo "${output}" | grep -qiE 'corrupted.*package|invalid or corrupted'; then
            log_error "${desc} failed with corrupted package — clearing cache and refreshing mirrors"
            rm -f /var/cache/pacman/pkg/*.part /var/cache/pacman/pkg/*.tar.zst 2>/dev/null || true
            pacman -Syy --noconfirm 2>/dev/null || true
            recoverable_error "${desc} failed — package may be corrupted. Mirrors refreshed." && continue
            return 1
        fi

        if echo "${output}" | grep -qiE 'could not resolve|no address|connection refused|could not connect|failed retrieving|operation too slow|timed out'; then
            log_warn "${desc} failed with network errors (attempt ${i}/${retries})"
        else
            log_warn "${desc} failed (attempt ${i}/${retries})"
        fi

        if [[ ${i} -lt ${retries} ]]; then
            sleep "${delay}"
            delay=$((delay * 2))
        fi
    done

    log_error "${desc} failed after ${retries} attempts — see ${log_dir}/retry.log"
    return 1
}

clean_pacman_lock() {
    local lockfile="${1:-/mnt/var/lib/pacman/db.lck}"
    if [[ -f "${lockfile}" ]]; then
        log_warn "Stale pacman lock found: ${lockfile}"
        if tui_yesno "Pacman Lock" "A previous pacman transaction appears interrupted. Remove the lock and continue?"; then
            rm -f "${lockfile}"
            log_info "Pacman lock removed"
        fi
    fi
}

curl_resume() {
    local url="${1}" out="${2}"
    if [[ -f "${out}" ]]; then
        local remote_size local_size
        remote_size=$(curl -sI "${url}" | grep -i content-length | awk '{print $2}' | tr -d '\r')
        local_size=$(stat -c%s "${out}" 2>/dev/null || echo 0)
        if [[ -n "${remote_size}" && "${local_size}" -lt "${remote_size}" ]]; then
            log_info "Resuming download: ${out} (${local_size}/${remote_size} bytes)"
            curl -C - -L -o "${out}" "${url}" || { log_error "Resume failed: ${url}"; return 1; }
            return 0
        fi
    fi
    curl -L -o "${out}" "${url}" || { log_error "Download failed: ${url}"; return 1; }
    return 0
}

parse_size_to_mb() {
    local size="$1"
    size="${size// /}"
    case "${size}" in
        *[Tt]) printf '%s' $(( ${size%[Tt]} * 1024 * 1024 )) ;;
        *[Gg]) printf '%s' $(( ${size%[Gg]} * 1024 )) ;;
        *[Mm]) printf '%s' "${size%[Mm]}" ;;
        *[Kk]) printf '%s' $(( ${size%[Kk]} / 1024 )) ;;
        *[0-9]) printf '%s' "${size}" ;;
        *)      printf '' ;;
    esac
}

generate_password_hash() {
    local password="${1}"
    local hash

    if hash=$(printf '%s' "${password}" | mkpasswd -m yescrypt -s 2>/dev/null) \
        && [[ "${hash}" == '$y$'* ]]; then
        printf '%s' "${hash}"
        return 0
    fi

    log_warn "yescrypt unavailable, falling back to SHA-512 crypt"
    openssl passwd -6 -- "${password}"
}