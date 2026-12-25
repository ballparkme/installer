#!/bin/sh
# ==============================================================================
# setup-swap-zram.sh - Interactive & Automated Swap + ZRAM Setup Tool
#
# Supported Distros : Alpine Linux (OpenRC), Debian / Ubuntu (systemd),
#                     RHEL / CentOS / Rocky / AlmaLinux / Fedora (systemd)
# Supported FS      : ext4, ext3, ext2, xfs, btrfs (subvol + NoCOW), f2fs, etc.
# Shell             : POSIX sh (ash / dash / bash compatible)
# Languages         : English (default) / 中文 (--lang en|zh)
#
# Quick GitHub Usage:
#   curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh
#   curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh -s -- --auto
# ==============================================================================

set -eu

SCRIPT_VERSION="1.2.0"

# Managed paths & markers
ZRAM_CTL="/usr/local/sbin/zram-swap-ctl"
ZRAM_CONF="/etc/zram-swap.conf"
SYSTEMD_ZRAM_UNIT="/etc/systemd/system/zram-swap.service"
OPENRC_ZRAM_INIT="/etc/init.d/zram-swap"
SYSCTL_CONF="/etc/sysctl.d/99-swap-zram.conf"
FSTAB_MARKER="# managed-by-setup-swap-zram"
STATE_FILE="/etc/setup-swap-zram.state"

# Language: default English ("en" | "zh")
LANG_CODE="en"
CLI_LANG=""

# Runtime globals
OS_FAMILY="unknown"       # alpine | debian | rhel | other
OS_NAME="Unknown Linux"
INIT_SYS="unknown"        # systemd | openrc | other
VIRT_TYPE="none"
KERNEL_VER=""
KERNEL_MAJOR=0
KERNEL_MINOR=0

RAM_TOTAL_MB=0
REC_ZRAM_MB=0
REC_SWAP_MB=0
REC_SWAP_NOTE=""

SWAP_PATH=""
TARGET_FS="unknown"
DISK_TOTAL_MB=0
DISK_AVAIL_MB=0
SAFE_SWAP_MAX_MB=0

ZRAM_ALGO="zstd"
ZRAM_PRI=100
SWAP_PRI=10

# CLI option overrides
CLI_AUTO=0
CLI_MODE=""       # both | zram | swap | remove | status
CLI_ZRAM=""
CLI_SWAP=""
CLI_SWAP_PATH=""
CLI_ALGO=""
CLI_YES=0
CLI_SKIP_DEPS=0

# Color setup (disabled when NO_COLOR is set or stdout is not a tty)
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_BLUE='\033[0;34m'
    C_CYAN='\033[0;36m'
    C_GRAY='\033[0;90m'
else
    C_RESET='' C_BOLD='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_GRAY=''
fi

# ------------------------------------------------------------------------------
# i18n, Logging & Prompt Helpers
# ------------------------------------------------------------------------------
t() {
    if [ "$LANG_CODE" = "zh" ]; then
        printf "%s" "$2"
    else
        printf "%s" "$1"
    fi
}

info()  { printf "%b[INFO]%b  %s\n" "$C_CYAN"   "$C_RESET" "$1"; }
ok()    { printf "%b[OK]%b    %s\n" "$C_GREEN"  "$C_RESET" "$1"; }
warn()  { printf "%b[WARN]%b  %s\n" "$C_YELLOW" "$C_RESET" "$1"; }
err()   { printf "%b[ERROR]%b %s\n" "$C_RED"    "$C_RESET" "$1" >&2; }
die()   { err "$1"; exit 1; }

normalize_lang() {
    _raw=$(printf "%s" "$1" | tr '[:upper:]' '[:lower:]')
    case "$_raw" in
        en|en_*|english|1)
            printf "en"
            ;;
        zh|zh_*|cn|chinese|2)
            printf "zh"
            ;;
        *)
            return 1
            ;;
    esac
}

select_language() {
    if [ -n "$CLI_LANG" ]; then
        LANG_CODE=$(normalize_lang "$CLI_LANG") || die "Unsupported language: $CLI_LANG (use 'en' or 'zh')"
        return 0
    fi

    # Non-interactive / auto / -y defaults directly to English
    if [ "$CLI_AUTO" -eq 1 ] || [ "$CLI_YES" -eq 1 ] || [ ! -r /dev/tty ]; then
        LANG_CODE="en"
        return 0
    fi

    printf "\n%bSelect language / 选择语言:%b\n" "$C_BOLD" "$C_RESET" >/dev/tty
    printf "  1) English (default)\n" >/dev/tty
    printf "  2) 中文 (Chinese)\n" >/dev/tty
    printf "%bEnter choice / 请输入选项 [1]: %b" "$C_BOLD" "$C_RESET" >/dev/tty

    IFS= read -r _lang_ans </dev/tty || _lang_ans=""
    case "$_lang_ans" in
        ""|1|en|EN|english|English)
            LANG_CODE="en"
            ;;
        2|zh|ZH|cn|CN|chinese|Chinese)
            LANG_CODE="zh"
            ;;
        *)
            LANG_CODE="en"
            ;;
    esac
}

# Safe interactive input that works even when piped via `curl ... | sh`
prompt_read() {
    _prompt="$1"
    _default="$2"
    _var_name="$3"

    if [ "$CLI_YES" -eq 1 ]; then
        eval "$_var_name=\$_default"
        return 0
    fi

    if [ ! -r /dev/tty ]; then
        die "$(t \
            "Cannot read interactive input (/dev/tty unavailable). Use --auto or CLI flags in non-interactive mode." \
            "无法读取终端输入 (/dev/tty 不可用)。非交互环境请使用 --auto 或指定命令行参数。")"
    fi

    if [ -n "$_default" ]; then
        printf "%b%s%b [%s]: " "$C_BOLD" "$_prompt" "$C_RESET" "$_default" >/dev/tty
    else
        printf "%b%s%b: " "$C_BOLD" "$_prompt" "$C_RESET" >/dev/tty
    fi

    IFS= read -r _input </dev/tty || _input=""
    if [ -z "$_input" ]; then
        _input="$_default"
    fi
    eval "$_var_name=\$_input"
}

confirm() {
    _msg="$1"
    _def="${2:-y}"

    if [ "$CLI_YES" -eq 1 ]; then
        return 0
    fi

    if [ "$_def" = "y" ]; then
        _hint="Y/n"
    else
        _hint="y/N"
    fi

    prompt_read "$_msg ($_hint)" "$_def" _ans
    case "$_ans" in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

# Lossless formatter for Swap/ZRAM sizes (safe to feed directly back into parse_size_to_mb)
format_mb() {
    _mb="$1"
    if [ "$_mb" -le 0 ]; then
        printf "0M"
    elif [ "$_mb" -lt 1024 ]; then
        printf "%sM" "$_mb"
    elif [ $((_mb % 1024)) -eq 0 ]; then
        printf "%sG" "$((_mb / 1024))"
    elif [ $((_mb % 512)) -eq 0 ]; then
        awk -v m="$_mb" 'BEGIN { printf "%.1fG", m/1024 }'
    elif [ $((_mb % 256)) -eq 0 ]; then
        awk -v m="$_mb" 'BEGIN { printf "%.2fG", m/1024 }'
    else
        printf "%sM" "$_mb"
    fi
}

# Human-readable formatter for arbitrary RAM/Disk capacities
format_mb_human() {
    _mb="$1"
    if [ "$_mb" -le 0 ]; then
        printf "0M"
    elif [ "$_mb" -lt 1024 ]; then
        printf "%sM" "$_mb"
    elif [ "$_mb" -ge 1048576 ]; then
        awk -v m="$_mb" 'BEGIN { printf "%.2fT", m/1048576 }'
    elif [ $((_mb % 1024)) -eq 0 ]; then
        printf "%sG" "$((_mb / 1024))"
    else
        awk -v m="$_mb" 'BEGIN { printf "%.1fG", m/1024 }'
    fi
}

# Calculate percentage of RAM (e.g. "72.6%")
calc_ram_pct() {
    _val="$1"
    _ram="$2"
    awk -v v="$_val" -v r="$_ram" 'BEGIN {
        if (r <= 0 || v <= 0) { printf "0.0%%"; exit }
        printf "%.1f%%", (v * 100.0) / r
    }'
}

# Parse user size input like 512, 512M, 1.5G, 2.75g, 0 -> integer MB
parse_size_to_mb() {
    _raw=$(printf "%s" "$1" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
    case "$_raw" in
        0|0m|0mb|0g|0gb|none|off|disable)
            printf "0"
            return 0
            ;;
    esac

    _clean=$(printf "%s" "$_raw" | sed 's/b$//')

    case "$_clean" in
        *g)
            _num=$(printf "%s" "$_clean" | sed 's/g$//')
            awk -v n="$_num" 'BEGIN {
                if (n !~ /^[0-9]+(\.[0-9]+)?$/) exit 1;
                printf "%d", int(n * 1024 + 0.5);
            }' 2>/dev/null || return 1
            ;;
        *m)
            _num=$(printf "%s" "$_clean" | sed 's/m$//')
            awk -v n="$_num" 'BEGIN {
                if (n !~ /^[0-9]+(\.[0-9]+)?$/) exit 1;
                printf "%d", int(n + 0.5);
            }' 2>/dev/null || return 1
            ;;
        *)
            awk -v n="$_clean" 'BEGIN {
                if (n !~ /^[0-9]+$/) exit 1;
                printf "%d", int(n);
            }' 2>/dev/null || return 1
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Root, System & Environment Detection
# ------------------------------------------------------------------------------
check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "$(t \
            "Root privileges are required. Please run with sudo or as root (e.g. sudo sh $0 or curl ... | sudo sh)." \
            "需要 root 权限运行本脚本，请使用 sudo 或切换至 root (例如: sudo sh $0 或 curl ... | sudo sh)。")"
    fi
}

detect_os() {
    if [ -r /etc/os-release ]; then
        _os_info=$(
            # shellcheck disable=SC1091
            . /etc/os-release
            printf "%s\n%s\n%s\n" "${PRETTY_NAME:-${NAME:-Linux}}" "${ID:-}" "${ID_LIKE:-}"
        )
        OS_NAME=$(printf "%s\n" "$_os_info" | sed -n '1p')
        _id=$(printf "%s\n" "$_os_info" | sed -n '2p' | tr '[:upper:]' '[:lower:]')
        _id_like=$(printf "%s\n" "$_os_info" | sed -n '3p' | tr '[:upper:]' '[:lower:]')

        case "$_id" in
            alpine)
                OS_FAMILY="alpine"
                ;;
            debian|ubuntu|linuxmint|pop|kali|raspbian|devuan|armbian)
                OS_FAMILY="debian"
                ;;
            rhel|centos|rocky|almalinux|fedora|ol|amzn|scientific|eurolinux|virtuozzo)
                OS_FAMILY="rhel"
                ;;
            *)
                case "$_id_like" in
                    *alpine*) OS_FAMILY="alpine" ;;
                    *debian*|*ubuntu*) OS_FAMILY="debian" ;;
                    *rhel*|*fedora*|*centos*) OS_FAMILY="rhel" ;;
                    *) OS_FAMILY="other" ;;
                esac
                ;;
        esac
    elif [ -f /etc/alpine-release ]; then
        OS_FAMILY="alpine"
        OS_NAME="Alpine Linux $(cat /etc/alpine-release)"
    elif [ -f /etc/debian_version ]; then
        OS_FAMILY="debian"
        OS_NAME="Debian $(cat /etc/debian_version)"
    elif [ -f /etc/redhat-release ]; then
        OS_FAMILY="rhel"
        OS_NAME="$(cat /etc/redhat-release)"
    fi

    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT_SYS="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        INIT_SYS="openrc"
    else
        INIT_SYS="other"
    fi

    KERNEL_VER=$(uname -r)
    KERNEL_MAJOR=$(printf "%s" "$KERNEL_VER" | awk -F. '{print $1+0}')
    KERNEL_MINOR=$(printf "%s" "$KERNEL_VER" | awk -F. '{print $2+0}')

    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT_TYPE=$(systemd-detect-virt 2>/dev/null || true)
        [ -n "$VIRT_TYPE" ] || VIRT_TYPE="none"
    elif [ -f /proc/user_beancounters ]; then
        VIRT_TYPE="openvz"
    elif [ -f /.dockerenv ]; then
        VIRT_TYPE="docker"
    elif grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then
        VIRT_TYPE="lxc"
    else
        VIRT_TYPE="none"
    fi
}

kernel_at_least() {
    _req_maj="$1"
    _req_min="$2"
    if [ "$KERNEL_MAJOR" -gt "$_req_maj" ]; then
        return 0
    elif [ "$KERNEL_MAJOR" -eq "$_req_maj" ] && [ "$KERNEL_MINOR" -ge "$_req_min" ]; then
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------------------
# Package / Dependency Detection & Auto-Installation
# ------------------------------------------------------------------------------
manual_install_hint() {
    _pkgs="$*"
    case "$OS_FAMILY" in
        alpine) printf "apk add --no-cache %s" "$_pkgs" ;;
        debian) printf "apt-get update && apt-get install -y %s" "$_pkgs" ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                printf "dnf install -y %s" "$_pkgs"
            else
                printf "yum install -y %s" "$_pkgs"
            fi
            ;;
        *) printf "<pkg-manager> install %s" "$_pkgs" ;;
    esac
}

pkg_install() {
    _pkgs="$*"
    [ -n "$_pkgs" ] || return 0

    info "$(t "Attempting to install required package(s): $_pkgs" "正在尝试自动安装依赖包: $_pkgs")"
    _rc=0
    case "$OS_FAMILY" in
        alpine)
            if command -v apk >/dev/null 2>&1; then
                apk add --no-cache $_pkgs || _rc=$?
            else
                _rc=127
            fi
            ;;
        debian)
            if command -v apt-get >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive apt-get update -qq || _rc=$?
                if [ "$_rc" -eq 0 ]; then
                    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $_pkgs || _rc=$?
                fi
            else
                _rc=127
            fi
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y -q $_pkgs || _rc=$?
            elif command -v yum >/dev/null 2>&1; then
                yum install -y -q $_pkgs || _rc=$?
            else
                _rc=127
            fi
            ;;
        *)
            _rc=127
            ;;
    esac

    if [ "$_rc" -ne 0 ]; then
        warn "$(t \
            "Failed to automatically install package(s): $_pkgs (exit code: $_rc)." \
            "自动安装依赖包失败: $_pkgs (退出码: $_rc)。")"
        warn "$(t \
            "Check network/repository settings or install manually: $(manual_install_hint $_pkgs)" \
            "请检查网络或软件源配置，或手动执行安装: $(manual_install_hint $_pkgs)")"
        return 1
    fi

    ok "$(t "Successfully installed package(s): $_pkgs" "依赖包安装成功: $_pkgs")"
    return 0
}

append_unique_pkg() {
    _list="$1"
    _pkg="$2"
    [ -n "$_pkg" ] || { printf "%s" "$_list"; return 0; }
    case " $_list " in
        *" $_pkg "*) printf "%s" "$_list" ;;
        *)
            if [ -z "$_list" ]; then
                printf "%s" "$_pkg"
            else
                printf "%s %s" "$_list" "$_pkg"
            fi
            ;;
    esac
}

pkg_for_cmd() {
    _cmd="$1"
    case "$_cmd" in
        mkswap|swapon|swapoff|findmnt|fallocate|zramctl)
            printf "util-linux"
            ;;
        modprobe)
            printf "kmod"
            ;;
        sysctl)
            case "$OS_FAMILY" in
                alpine|rhel) printf "procps-ng" ;;
                debian)      printf "procps" ;;
                *)           printf "procps" ;;
            esac
            ;;
        btrfs)
            printf "btrfs-progs"
            ;;
        chattr)
            printf "e2fsprogs"
            ;;
        awk)
            case "$OS_FAMILY" in
                debian) printf "mawk" ;;
                *)      printf "gawk" ;;
            esac
            ;;
        *)
            printf ""
            ;;
    esac
}

ensure_core_dependencies() {
    [ "$CLI_SKIP_DEPS" -eq 0 ] || return 0

    _missing_req=""
    _missing_opt=""
    _pkgs_to_install=""

    for _c in mkswap swapon swapoff modprobe awk; do
        if ! command -v "$_c" >/dev/null 2>&1; then
            _missing_req=$(append_unique_pkg "$_missing_req" "$_c")
            _p=$(pkg_for_cmd "$_c")
            _pkgs_to_install=$(append_unique_pkg "$_pkgs_to_install" "$_p")
        fi
    done

    for _c in sysctl findmnt zramctl fallocate; do
        if ! command -v "$_c" >/dev/null 2>&1; then
            _missing_opt=$(append_unique_pkg "$_missing_opt" "$_c")
            _p=$(pkg_for_cmd "$_c")
            _pkgs_to_install=$(append_unique_pkg "$_pkgs_to_install" "$_p")
        fi
    done

    if [ -z "$_pkgs_to_install" ]; then
        return 0
    fi

    if [ -n "$_missing_req" ]; then
        warn "$(t \
            "Missing required command(s): $_missing_req" \
            "检测到缺少必要命令: $_missing_req")"
    fi
    if [ -n "$_missing_opt" ]; then
        info "$(t \
            "Missing recommended utility command(s): $_missing_opt" \
            "检测到缺少推荐工具命令: $_missing_opt")"
    fi

    pkg_install $_pkgs_to_install || true

    _still_missing_req=""
    for _c in mkswap swapon swapoff awk; do
        if ! command -v "$_c" >/dev/null 2>&1; then
            _still_missing_req=$(append_unique_pkg "$_still_missing_req" "$_c")
        fi
    done

    if [ -n "$_still_missing_req" ]; then
        err "$(t \
            "Critical command(s) are still unavailable after installation attempt: $_still_missing_req" \
            "尝试安装后仍缺少核心命令: $_still_missing_req")"
        die "$(t \
            "Cannot continue without core swap utilities. Please install them manually and retry." \
            "缺少核心 Swap 工具无法继续执行，请手动安装后重试。")"
    fi

    _still_missing_opt=""
    for _c in modprobe sysctl findmnt zramctl fallocate; do
        if ! command -v "$_c" >/dev/null 2>&1; then
            _still_missing_opt=$(append_unique_pkg "$_still_missing_opt" "$_c")
        fi
    done
    if [ -n "$_still_missing_opt" ]; then
        warn "$(t \
            "Some optional command(s) remain unavailable ($_still_missing_opt). The script will continue using compatible fallbacks where possible." \
            "部分可选命令仍不可用 ($_still_missing_opt)，脚本将尽可能使用兼容回退方案继续执行。")"
    fi
}

ensure_btrfs_tools() {
    _btrfs_pkgs=""
    command -v btrfs >/dev/null 2>&1 || _btrfs_pkgs=$(append_unique_pkg "$_btrfs_pkgs" "btrfs-progs")
    command -v chattr >/dev/null 2>&1 || _btrfs_pkgs=$(append_unique_pkg "$_btrfs_pkgs" "e2fsprogs")

    if [ -n "$_btrfs_pkgs" ]; then
        warn "$(t \
            "Btrfs swapfile requires additional tool(s) ($_btrfs_pkgs). Attempting auto-install..." \
            "Btrfs Swapfile 需要额外工具 ($_btrfs_pkgs)，正在尝试自动安装...")"
        if ! pkg_install $_btrfs_pkgs; then
            warn "$(t \
                "Could not auto-install Btrfs tools ($_btrfs_pkgs). Will check if existing tools suffice." \
                "无法自动安装 Btrfs 工具 ($_btrfs_pkgs)，将检查现有工具是否足以继续。")"
        fi
    fi
}

check_zram_kernel_support() {
    if [ -e /sys/block/zram0 ] || [ -e /sys/class/zram-control ]; then
        return 0
    fi
    if command -v modprobe >/dev/null 2>&1 && modprobe zram num_devices=1 2>/dev/null; then
        return 0
    fi

    err "$(t \
        "Kernel ($KERNEL_VER) failed to load the zram module!" \
        "当前内核 ($KERNEL_VER) 无法加载 zram 模块！")"

    case "$VIRT_TYPE" in
        openvz|lxc|docker|podman|container*)
            warn "$(t \
                "Container virtualization detected ($VIRT_TYPE). Host kernels typically restrict loading zram inside containers." \
                "检测到容器虚拟化环境 ($VIRT_TYPE)，宿主机内核通常不允许容器内加载 zram 模块。")"
            ;;
        *)
            case "$OS_FAMILY" in
                debian)
                    _extra_pkg="linux-modules-extra-$KERNEL_VER"
                    warn "$(t \
                        "Debian/Ubuntu cloud kernels often require package: $_extra_pkg" \
                        "Debian/Ubuntu 云镜像通常需要安装扩展模块包: $_extra_pkg")"
                    if confirm "$(t "Try installing $_extra_pkg automatically?" "是否尝试自动安装 $_extra_pkg ?")" "y"; then
                        if pkg_install "$_extra_pkg"; then
                            modprobe zram num_devices=1 2>/dev/null && return 0
                        fi
                        warn "$(t \
                            "Still unable to load zram after installing $_extra_pkg. A reboot or standard kernel may be needed." \
                            "安装 $_extra_pkg 后仍无法加载 zram，可能需要重启或更换支持 zram 的内核。")"
                    fi
                    ;;
                rhel)
                    warn "$(t \
                        "RHEL/Rocky/AlmaLinux often require package: kernel-modules-extra" \
                        "RHEL/Rocky/AlmaLinux 通常需要安装扩展模块包: kernel-modules-extra")"
                    if confirm "$(t "Try installing kernel-modules-extra automatically?" "是否尝试自动安装 kernel-modules-extra ?")" "y"; then
                        if pkg_install kernel-modules-extra; then
                            modprobe zram num_devices=1 2>/dev/null && return 0
                        fi
                        warn "$(t \
                            "Still unable to load zram after installing kernel-modules-extra. Check kernel version match or reboot." \
                            "安装 kernel-modules-extra 后仍无法加载 zram，请确认与当前运行内核版本匹配或重启。")"
                    fi
                    ;;
                alpine)
                    warn "$(t \
                        "On Alpine, ensure you are running linux-lts or linux-edge with zram module support." \
                        "Alpine 请确认当前使用的是包含 zram 模块的 linux-lts / linux-edge 内核。")"
                    ;;
            esac
            ;;
    esac
    return 1
}

# ------------------------------------------------------------------------------
# Dynamic RAM -> ZRAM & Swap Ratio Calculation (Continuous, Non-Hardcoded)
# ------------------------------------------------------------------------------
# Given exact RAM in MiB ($1), outputs "<zram_mb> <swap_mb>" using continuous,
# monotonic square-root scaling curves with clean binary-friendly alignment:
#
#   ZRAM:
#     - RAM <= 2 GiB : 100% of RAM (RAM * 1.0)
#     - RAM >  2 GiB : sqrt(2 * RAM_GiB) GiB  [continuous at 2 GiB, smoothly tapers ratio]
#     - Upper cap    : 32 GiB (32768 MiB)
#
#   Disk Swap:
#     - RAM <= 1 GiB : max(256 MiB, 200% of RAM)
#     - RAM >  1 GiB : 2 * sqrt(RAM_GiB) GiB  [continuous at 1 GiB, smoothly tapers ratio]
#     - Upper cap    : 32 GiB (32768 MiB)
#
#   Alignment granularity:
#     < 512M -> 16M | 512M..2G -> 64M | 2G..16G -> 256M | >= 16G -> 512M
# ------------------------------------------------------------------------------
calculate_sizes_for_ram() {
    awk -v ram="$1" '
        function align_mb(v,    step, res) {
            if (v < 512)        step = 16;
            else if (v < 2048)  step = 64;
            else if (v < 16384) step = 256;
            else                step = 512;
            res = int(v / step + 0.5) * step;
            if (res < step) res = step;
            return res;
        }
        BEGIN {
            if (ram < 1) ram = 1;
            ram_gb = ram / 1024.0;

            # ZRAM formula (continuous at 2048 MiB)
            if (ram <= 2048) {
                z_raw = ram * 1.0;
            } else {
                z_raw = sqrt(2.0 * ram_gb) * 1024.0;
            }
            if (z_raw > 32768.0) z_raw = 32768.0;

            # Disk Swap formula (continuous at 1024 MiB)
            if (ram <= 1024) {
                s_raw = ram * 2.0;
                if (s_raw < 256.0) s_raw = 256.0;
            } else {
                s_raw = 2.0 * sqrt(ram_gb) * 1024.0;
            }
            if (s_raw > 32768.0) s_raw = 32768.0;

            printf "%d %d\n", align_mb(z_raw), align_mb(s_raw);
        }
    '
}

detect_ram_and_calculate() {
    _mem_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
    RAM_TOTAL_MB=$(( (_mem_kb + 512) / 1024 ))
    if [ "$RAM_TOTAL_MB" -lt 1 ]; then
        RAM_TOTAL_MB=1
    fi

    _pair=$(calculate_sizes_for_ram "$RAM_TOTAL_MB")
    REC_ZRAM_MB=$(printf "%s" "$_pair" | awk '{print $1}')
    REC_SWAP_MB=$(printf "%s" "$_pair" | awk '{print $2}')
}

existing_parent_dir() {
    _p="$1"
    while [ ! -d "$_p" ]; do
        _next=$(dirname "$_p")
        if [ "$_next" = "$_p" ]; then
            break
        fi
        _p="$_next"
    done
    printf "%s" "$_p"
}

detect_fs_type() {
    _dir=$(existing_parent_dir "$1")
    _fs=""

    if command -v findmnt >/dev/null 2>&1; then
        _fs=$(findmnt -n -o FSTYPE --target "$_dir" 2>/dev/null | head -n 1 || true)
    fi

    if [ -z "$_fs" ] && command -v stat >/dev/null 2>&1; then
        _st=$(stat -f -c %T "$_dir" 2>/dev/null || true)
        case "$_st" in
            ext2/ext3|""|"UNKNOWN"*)
                _fs=""
                ;;
            *)
                _fs="$_st"
                ;;
        esac
    fi

    if [ -z "$_fs" ] && command -v df >/dev/null 2>&1; then
        _fs=$(df -PT "$_dir" 2>/dev/null | awk 'NR==2 {print $2}' || true)
    fi

    if [ -z "$_fs" ] && [ -r /proc/mounts ]; then
        _fs=$(awk -v target="$_dir" '
            {
                mp=$2; fs=$3;
                if (target == mp || (mp == "/") || index(target, mp "/") == 1) {
                    if (length(mp) > best_len) {
                        best_len = length(mp);
                        best_fs = fs;
                    }
                }
            }
            END { print best_fs }
        ' /proc/mounts)
    fi

    if [ -z "$_fs" ]; then
        _fs="unknown"
    fi
    printf "%s" "$_fs" | tr '[:upper:]' '[:lower:]'
}

analyze_storage_for_path() {
    _path="$1"
    _dir=$(existing_parent_dir "$_path")

    TARGET_FS=$(detect_fs_type "$_dir")

    # POSIX df -Pk is universally supported on Alpine BusyBox, Debian, and RHEL
    _df_line=$(df -Pk "$_dir" | awk 'NR==2 {print $2, $4}')
    _tot_kb=$(printf "%s" "$_df_line" | awk '{print $1}')
    _avail_kb=$(printf "%s" "$_df_line" | awk '{print $2}')

    DISK_TOTAL_MB=$(( _tot_kb / 1024 ))
    DISK_AVAIL_MB=$(( _avail_kb / 1024 ))

    # If a swapfile already exists at this path, add its size back to available space
    if [ -f "$_path" ]; then
        _cur_kb=$(du -k "$_path" 2>/dev/null | awk '{print $1}' || printf "0")
        DISK_AVAIL_MB=$(( DISK_AVAIL_MB + (_cur_kb / 1024) ))
    fi

    # Safety reserve:
    # - Small disks (< 10GB): reserve at least 1024MB or 20% of free space
    # - Larger disks (>= 10GB): reserve at least 2048MB or 15% of free space
    if [ "$DISK_TOTAL_MB" -lt 10240 ]; then
        _pct_res=$(( DISK_AVAIL_MB * 20 / 100 ))
        _min_res=1024
    else
        _pct_res=$(( DISK_AVAIL_MB * 15 / 100 ))
        _min_res=2048
    fi

    if [ "$_pct_res" -gt "$_min_res" ]; then
        _reserve="$_pct_res"
    else
        _reserve="$_min_res"
    fi

    SAFE_SWAP_MAX_MB=$(( DISK_AVAIL_MB - _reserve ))
    if [ "$SAFE_SWAP_MAX_MB" -lt 0 ]; then
        SAFE_SWAP_MAX_MB=0
    fi
}

adjust_swap_recommendation() {
    REC_SWAP_NOTE=""

    case "$TARGET_FS" in
        zfs)
            REC_SWAP_MB=0
            REC_SWAP_NOTE="$(t \
                "ZFS detected: regular swapfiles risk kernel deadlocks. Defaulting to ZRAM only (or create a ZFS ZVOL manually)." \
                "检测到 ZFS 文件系统：不建议创建普通 swapfile (易引发死锁)，默认仅推荐 ZRAM，或手动创建 ZFS ZVOL。")"
            return 0
            ;;
        tmpfs|ramfs|overlay|overlayfs|squashfs|nfs|nfs4|cifs|smb3|vfat|fat|msdos|ntfs|fuse*)
            REC_SWAP_MB=0
            REC_SWAP_NOTE="$(t \
                "Filesystem '$TARGET_FS' does not support swapfiles. Recommended disk swap set to 0 (ZRAM only)." \
                "检测到 $TARGET_FS 文件系统不支持 Swapfile，已自动将推荐磁盘 Swap 调整为 0 (仅建议 ZRAM)。")"
            return 0
            ;;
        btrfs)
            if ! kernel_at_least 5 0; then
                REC_SWAP_MB=0
                REC_SWAP_NOTE="$(t \
                    "Btrfs swapfiles require Linux kernel >= 5.0 (current: $KERNEL_VER). Recommended disk swap set to 0." \
                    "Btrfs Swapfile 需要内核 >= 5.0 (当前 $KERNEL_VER)，已自动将推荐 Swap 调整为 0。")"
                return 0
            fi
            REC_SWAP_NOTE="$(t \
                "Btrfs mode: will create a dedicated subvolume with NoCOW (+C) and compression disabled." \
                "Btrfs 模式：将自动创建独立子卷并设置 NoCOW (+C) 与无压缩属性。")"
            ;;
    esac

    # Disk space cap: never exceed SAFE_SWAP_MAX_MB, and default recommendation <= 35% of available disk
    _disk_cap=$(( DISK_AVAIL_MB * 35 / 100 ))
    _limit="$SAFE_SWAP_MAX_MB"
    if [ "$_disk_cap" -lt "$_limit" ]; then
        _limit="$_disk_cap"
    fi

    # Align cap down cleanly (64M below 2G, 256M at/above 2G)
    if [ "$_limit" -ge 2048 ]; then
        _limit=$(( (_limit / 256) * 256 ))
    else
        _limit=$(( (_limit / 64) * 64 ))
    fi

    if [ "$SAFE_SWAP_MAX_MB" -lt 256 ]; then
        REC_SWAP_MB=0
        REC_SWAP_NOTE="$(t \
            "Low free disk space (${DISK_AVAIL_MB}MB). Disk swap recommendation set to 0 for safety (ZRAM recommended)." \
            "磁盘可用空间不足 (${DISK_AVAIL_MB}MB)，为保证系统安全，已将推荐磁盘 Swap 调整为 0 (建议仅用 ZRAM)。")"
    elif [ "$REC_SWAP_MB" -gt "$_limit" ] && [ "$_limit" -ge 256 ]; then
        _orig="$REC_SWAP_MB"
        REC_SWAP_MB="$_limit"
        REC_SWAP_NOTE="$(t \
            "Scaled down recommended swap from $(format_mb "$_orig") to $(format_mb "$REC_SWAP_MB") due to available disk space (${DISK_AVAIL_MB}MB)." \
            "受限于磁盘剩余空间 (${DISK_AVAIL_MB}MB)，推荐 Swap 已从 $(format_mb "$_orig") 自动下调至 $(format_mb "$REC_SWAP_MB")。")"
    elif [ "$REC_SWAP_MB" -gt "$SAFE_SWAP_MAX_MB" ]; then
        _orig="$REC_SWAP_MB"
        REC_SWAP_MB=$(( (SAFE_SWAP_MAX_MB / 64) * 64 ))
        REC_SWAP_NOTE="$(t \
            "Scaled down recommended swap from $(format_mb "$_orig") to $(format_mb "$REC_SWAP_MB") to keep safe disk headroom." \
            "受限于磁盘安全余量，推荐 Swap 已从 $(format_mb "$_orig") 自动下调至 $(format_mb "$REC_SWAP_MB")。")"
    fi
}

choose_default_swap_path() {
    if [ -n "$CLI_SWAP_PATH" ]; then
        SWAP_PATH="$CLI_SWAP_PATH"
        return 0
    fi
    _root_fs=$(detect_fs_type "/")
    if [ "$_root_fs" = "btrfs" ]; then
        SWAP_PATH="/swap/swapfile"
    else
        SWAP_PATH="/swapfile"
    fi
}

detect_best_zram_algo() {
    if [ -n "$CLI_ALGO" ]; then
        ZRAM_ALGO="$CLI_ALGO"
        return 0
    fi

    if [ ! -e /sys/block/zram0/comp_algorithm ]; then
        modprobe zram num_devices=1 2>/dev/null || true
    fi

    if [ -r /sys/block/zram0/comp_algorithm ]; then
        _algos=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null || true)
        for _cand in zstd lz4 lzo-rle lzo; do
            case " $_algos " in
                *" $_cand "*|*" [$_cand] "*)
                    ZRAM_ALGO="$_cand"
                    return 0
                    ;;
            esac
        done
    fi

    if kernel_at_least 5 1; then
        ZRAM_ALGO="zstd"
    else
        ZRAM_ALGO="lz4"
    fi
}

dd_zero_file() {
    _out="$1"
    _mb="$2"
    if dd --version 2>/dev/null | grep -qi 'GNU coreutils'; then
        dd if=/dev/zero of="$_out" bs=1M count="$_mb" status=progress
    else
        dd if=/dev/zero of="$_out" bs=1M count="$_mb"
    fi
}

# ------------------------------------------------------------------------------
# ZRAM Setup & Removal
# ------------------------------------------------------------------------------
stop_conflicting_zram_services() {
    if [ "$INIT_SYS" = "systemd" ]; then
        for _svc in zramswap.service zram-config.service zram.service; do
            if systemctl is-active --quiet "$_svc" 2>/dev/null || systemctl is-enabled --quiet "$_svc" 2>/dev/null; then
                warn "$(t \
                    "Conflicting ZRAM service detected ($_svc); stopping and disabling..." \
                    "检测到冲突的 ZRAM 服务 ($_svc)，正在停止并禁用...")"
                systemctl disable --now "$_svc" 2>/dev/null || true
            fi
        done
        if systemctl is-active --quiet "systemd-zram-setup@zram0.service" 2>/dev/null; then
            warn "$(t \
                "Detected systemd-zram-generator managing zram0; stopping..." \
                "检测到 systemd-zram-generator 管理的 zram0，正在停止...")"
            systemctl stop "systemd-zram-setup@zram0.service" 2>/dev/null || true
            if [ -f /etc/systemd/zram-generator.conf ]; then
                warn "$(t \
                    "Note: To avoid reboot conflicts, inspect or clear /etc/systemd/zram-generator.conf" \
                    "提示: 如需避免重启后冲突，请检查或清空 /etc/systemd/zram-generator.conf")"
            fi
        fi
    elif [ "$INIT_SYS" = "openrc" ]; then
        if [ -x /etc/init.d/zram-init ]; then
            warn "$(t \
                "Conflicting OpenRC zram-init service detected; stopping and disabling..." \
                "检测到冲突的 OpenRC zram-init 服务，正在停止并禁用...")"
            rc-service zram-init stop 2>/dev/null || true
            rc-update del zram-init boot 2>/dev/null || true
            rc-update del zram-init default 2>/dev/null || true
        fi
    fi
}

write_zram_ctl_script() {
    mkdir -p /usr/local/sbin
    cat <<'EOF' > "$ZRAM_CTL"
#!/bin/sh
# Managed by setup-swap-zram.sh
set -eu

CONF="/etc/zram-swap.conf"
[ -r "$CONF" ] && . "$CONF"

ZRAM_SIZE_MB="${ZRAM_SIZE_MB:-512}"
ZRAM_ALGO="${ZRAM_ALGO:-zstd}"
ZRAM_PRI="${ZRAM_PRI:-100}"
ZRAM_DEV="/dev/zram0"
ZRAM_SYS="/sys/block/zram0"

start_zram() {
    if [ "$ZRAM_SIZE_MB" -le 0 ]; then
        exit 0
    fi

    if [ ! -e "$ZRAM_DEV" ]; then
        modprobe zram num_devices=1 2>/dev/null || true
    fi

    if [ ! -e "$ZRAM_DEV" ] && [ -w /sys/class/zram-control/hot_add ]; then
        cat /sys/class/zram-control/hot_add >/dev/null 2>&1 || true
    fi

    if [ ! -e "$ZRAM_DEV" ]; then
        echo "Error: $ZRAM_DEV not found" >&2
        exit 1
    fi

    if [ -r /proc/swaps ] && grep -q "^${ZRAM_DEV}[[:space:]]" /proc/swaps 2>/dev/null; then
        swapoff "$ZRAM_DEV" 2>/dev/null || true
    fi

    if [ -w "${ZRAM_SYS}/reset" ]; then
        echo 1 > "${ZRAM_SYS}/reset" 2>/dev/null || true
    fi

    if [ -w "${ZRAM_SYS}/comp_algorithm" ]; then
        for _a in "$ZRAM_ALGO" zstd lz4 lzo-rle lzo; do
            if echo "$_a" > "${ZRAM_SYS}/comp_algorithm" 2>/dev/null; then
                break
            fi
        done
    fi

    _bytes=$((ZRAM_SIZE_MB * 1024 * 1024))
    echo "$_bytes" > "${ZRAM_SYS}/disksize"

    mkswap -L zram-swap "$ZRAM_DEV" >/dev/null 2>&1 || mkswap "$ZRAM_DEV" >/dev/null
    swapon -p "$ZRAM_PRI" "$ZRAM_DEV" 2>/dev/null || swapon "$ZRAM_DEV"
}

stop_zram() {
    if [ -r /proc/swaps ] && grep -q "^${ZRAM_DEV}[[:space:]]" /proc/swaps 2>/dev/null; then
        swapoff "$ZRAM_DEV" 2>/dev/null || true
    fi
    if [ -w "${ZRAM_SYS}/reset" ]; then
        echo 1 > "${ZRAM_SYS}/reset" 2>/dev/null || true
    fi
}

case "${1:-}" in
    start)   start_zram ;;
    stop)    stop_zram ;;
    restart) stop_zram; start_zram ;;
    *)
        echo "Usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac
EOF
    chmod 755 "$ZRAM_CTL"
}

install_zram_service() {
    _size_mb="$1"
    _algo="$2"
    _pri="$3"

    check_zram_kernel_support || return 1
    stop_conflicting_zram_services

    cat <<EOF > "$ZRAM_CONF"
# Managed by setup-swap-zram.sh
ZRAM_SIZE_MB=${_size_mb}
ZRAM_ALGO=${_algo}
ZRAM_PRI=${_pri}
EOF
    chmod 644 "$ZRAM_CONF"

    write_zram_ctl_script

    if [ "$INIT_SYS" = "systemd" ]; then
        cat <<EOF > "$SYSTEMD_ZRAM_UNIT"
[Unit]
Description=ZRAM Compressed Swap Setup (setup-swap-zram)
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${ZRAM_CTL} start
ExecStop=${ZRAM_CTL} stop

[Install]
WantedBy=swap.target multi-user.target
EOF
        chmod 644 "$SYSTEMD_ZRAM_UNIT"
        systemctl daemon-reload
        systemctl enable zram-swap.service >/dev/null 2>&1
        systemctl restart zram-swap.service
        ok "$(t \
            "ZRAM enabled with systemd persistence ($(format_mb "$_size_mb"), algo: $_algo, pri: $_pri)." \
            "ZRAM 已启用并配置 systemd 开机自启 ($(format_mb "$_size_mb"), 算法: $_algo, 优先级: $_pri)。")"

    elif [ "$INIT_SYS" = "openrc" ]; then
        cat <<EOF > "$OPENRC_ZRAM_INIT"
#!/sbin/openrc-run
# Managed by setup-swap-zram.sh

name="zram-swap"
description="ZRAM Compressed Swap Setup"

depend() {
    need localmount
    before swap
}

start() {
    ebegin "Starting ZRAM swap"
    ${ZRAM_CTL} start
    eend \$?
}

stop() {
    ebegin "Stopping ZRAM swap"
    ${ZRAM_CTL} stop
    eend \$?
}
EOF
        chmod 755 "$OPENRC_ZRAM_INIT"
        rc-update add zram-swap boot >/dev/null 2>&1 || rc-update add zram-swap default >/dev/null 2>&1
        rc-service zram-swap restart >/dev/null 2>&1 || rc-service zram-swap start
        ok "$(t \
            "ZRAM enabled with OpenRC persistence ($(format_mb "$_size_mb"), algo: $_algo, pri: $_pri)." \
            "ZRAM 已启用并配置 OpenRC 开机自启 ($(format_mb "$_size_mb"), 算法: $_algo, 优先级: $_pri)。")"

    else
        warn "$(t \
            "Neither systemd nor OpenRC detected. Starting ZRAM directly (add '${ZRAM_CTL} start' to rc.local for boot persistence)." \
            "未检测到 systemd 或 OpenRC，正在直接启动 ZRAM (如需开机自启请手动将 '${ZRAM_CTL} start' 加入 rc.local)。")"
        "$ZRAM_CTL" restart
        ok "$(t \
            "ZRAM started ($(format_mb "$_size_mb"), algo: $_algo, pri: $_pri)." \
            "ZRAM 已启动 ($(format_mb "$_size_mb"), 算法: $_algo, 优先级: $_pri)。")"
    fi
}

remove_zram_service() {
    info "$(t "Removing ZRAM configuration..." "正在清理 ZRAM 配置...")"
    if [ "$INIT_SYS" = "systemd" ] && [ -f "$SYSTEMD_ZRAM_UNIT" ]; then
        systemctl disable --now zram-swap.service 2>/dev/null || true
        rm -f "$SYSTEMD_ZRAM_UNIT"
        systemctl daemon-reload 2>/dev/null || true
    elif [ "$INIT_SYS" = "openrc" ] && [ -f "$OPENRC_ZRAM_INIT" ]; then
        rc-service zram-swap stop 2>/dev/null || true
        rc-update del zram-swap boot 2>/dev/null || true
        rc-update del zram-swap default 2>/dev/null || true
        rm -f "$OPENRC_ZRAM_INIT"
    fi

    if [ -x "$ZRAM_CTL" ]; then
        "$ZRAM_CTL" stop 2>/dev/null || true
        rm -f "$ZRAM_CTL"
    elif [ -r /proc/swaps ] && grep -q "^/dev/zram0[[:space:]]" /proc/swaps 2>/dev/null; then
        swapoff /dev/zram0 2>/dev/null || true
        [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    fi

    rm -f "$ZRAM_CONF"
    ok "$(t "ZRAM removed." "ZRAM 已清理完成。")"
}

# ------------------------------------------------------------------------------
# Disk Swapfile Setup & Removal (with Btrfs / XFS / SELinux support)
# ------------------------------------------------------------------------------
remove_fstab_entry() {
    _path="$1"
    [ -f /etc/fstab ] || return 0

    _tmp=$(mktemp)
    awk -v p="$_path" -v m="$FSTAB_MARKER" '
        $1 == p { next }
        index($0, m) > 0 && index($0, p) > 0 { next }
        { print }
    ' /etc/fstab > "$_tmp"
    cat "$_tmp" > /etc/fstab
    rm -f "$_tmp"
}

add_fstab_entry() {
    _path="$1"
    _pri="$2"
    remove_fstab_entry "$_path"

    if [ -n "$_pri" ] && [ "$_pri" -gt 0 ]; then
        _opts="defaults,pri=${_pri}"
    else
        _opts="defaults"
    fi

    if [ -s /etc/fstab ] && [ -n "$(tail -c 1 /etc/fstab 2>/dev/null || true)" ]; then
        printf "\n" >> /etc/fstab
    fi
    printf "%s\tnone\tswap\t%s\t0\t0\t%s\n" "$_path" "$_opts" "$FSTAB_MARKER" >> /etc/fstab

    if [ "$OS_FAMILY" = "alpine" ] && [ "$INIT_SYS" = "openrc" ] && [ -x /etc/init.d/swap ]; then
        rc-update add swap boot >/dev/null 2>&1 || true
    fi
}

apply_selinux_swap_context() {
    _path="$1"
    if command -v getenforce >/dev/null 2>&1; then
        _se=$(getenforce 2>/dev/null || printf "Disabled")
        if [ "$_se" = "Enforcing" ] || [ "$_se" = "Permissive" ]; then
            info "$(t \
                "SELinux ($_se) detected; applying swapfile_t context to $_path..." \
                "检测到 SELinux ($_se)，正在为 $_path 配置 swapfile_t 安全上下文...")"
            if command -v semanage >/dev/null 2>&1; then
                semanage fcontext -a -t swapfile_t "$_path" 2>/dev/null || \
                semanage fcontext -m -t swapfile_t "$_path" 2>/dev/null || true
            fi
            if command -v restorecon >/dev/null 2>&1; then
                restorecon -v "$_path" >/dev/null 2>&1 || chcon -t swapfile_t "$_path" 2>/dev/null || true
            elif command -v chcon >/dev/null 2>&1; then
                chcon -t swapfile_t "$_path" 2>/dev/null || true
            fi
        fi
    fi
}

create_btrfs_swapfile() {
    _path="$1"
    _size_mb="$2"
    _dir=$(dirname "$_path")

    if ! kernel_at_least 5 0; then
        die "$(t \
            "Current kernel ($KERNEL_VER) is older than 5.0 and does not support Btrfs swapfiles." \
            "当前内核 ($KERNEL_VER) 低于 5.0，不支持在 Btrfs 上创建 Swapfile。")"
    fi

    ensure_btrfs_tools

    if command -v btrfs >/dev/null 2>&1; then
        _parent=$(existing_parent_dir "$_dir")
        _dev_cnt=$(btrfs filesystem show "$_parent" 2>/dev/null | grep -c 'devid' || printf "1")
        if [ "$_dev_cnt" -gt 1 ]; then
            warn "$(t \
                "Multi-device Btrfs detected (devid count: $_dev_cnt). Note: Btrfs swapfiles only support 'single' profile!" \
                "检测到多设备 Btrfs (devid 数量: $_dev_cnt)。注意: Btrfs Swapfile 仅支持 single profile！")"
        fi
    fi

    if [ "$_dir" != "/" ] && [ ! -d "$_dir" ]; then
        if command -v btrfs >/dev/null 2>&1; then
            info "$(t \
                "Creating dedicated Btrfs subvolume $_dir (keeps root snapshots working)..." \
                "正在创建专用 Btrfs 子卷 $_dir (避免影响根分区快照)...")"
            mkdir -p "$(dirname "$_dir")"
            btrfs subvolume create "$_dir" >/dev/null
        else
            mkdir -p "$_dir"
        fi
    elif [ "$_dir" != "/" ] && [ -d "$_dir" ] && command -v btrfs >/dev/null 2>&1; then
        if ! btrfs subvolume show "$_dir" >/dev/null 2>&1; then
            warn "$(t \
                "Directory $_dir is not a standalone Btrfs subvolume; snapshotting its parent subvolume may fail while swap is active." \
                "目录 $_dir 不是独立的 Btrfs 子卷，未来对父子卷创建快照时可能会被 Swapfile 阻止。")"
        fi
    fi

    if command -v btrfs >/dev/null 2>&1 && btrfs filesystem mkswapfile --help >/dev/null 2>&1; then
        info "$(t \
            "Creating ${_size_mb}M swapfile via 'btrfs filesystem mkswapfile'..." \
            "使用 btrfs filesystem mkswapfile 创建 ${_size_mb}M Swapfile...")"
        btrfs filesystem mkswapfile --size "${_size_mb}m" --uuid clear "$_path" >/dev/null
    else
        info "$(t \
            "Creating ${_size_mb}M Btrfs swapfile using NoCOW (+C) + dd..." \
            "使用 NoCOW (+C) + dd 模式在 Btrfs 上创建 ${_size_mb}M Swapfile...")"
        truncate -s 0 "$_path"
        if command -v chattr >/dev/null 2>&1; then
            chattr +C "$_path" || die "$(t \
                "Failed to set NoCOW (+C) attribute on $_path. Aborting Btrfs swapfile creation." \
                "无法对 $_path 设置 NoCOW (+C) 属性，Btrfs Swapfile 创建中止。")"
        else
            die "$(t \
                "Missing 'chattr' (e2fsprogs) and 'btrfs filesystem mkswapfile'. Cannot safely create Btrfs swapfile. Install: $(manual_install_hint btrfs-progs e2fsprogs)" \
                "缺少 chattr (e2fsprogs) 且无 btrfs filesystem mkswapfile，无法安全创建 Btrfs Swapfile。请手动安装: $(manual_install_hint btrfs-progs e2fsprogs)")"
        fi
        if command -v btrfs >/dev/null 2>&1; then
            btrfs property set "$_path" compression none 2>/dev/null || true
        fi
        chmod 600 "$_path"
        dd_zero_file "$_path" "$_size_mb"
        mkswap "$_path" >/dev/null
    fi

    chmod 600 "$_path"
}

create_standard_swapfile() {
    _path="$1"
    _size_mb="$2"
    _fs="$3"
    _dir=$(dirname "$_path")

    mkdir -p "$_dir"
    info "$(t \
        "Creating $(format_mb "$_size_mb") swapfile at $_path (filesystem: $_fs)..." \
        "正在创建 $(format_mb "$_size_mb") Swapfile ($_path, 文件系统: $_fs)...")"

    _allocated=0
    case "$_fs" in
        ext4|ext3|ext2)
            if command -v fallocate >/dev/null 2>&1; then
                if fallocate -l "${_size_mb}M" "$_path" 2>/dev/null; then
                    _allocated=1
                fi
            fi
            ;;
    esac

    if [ "$_allocated" -eq 0 ]; then
        info "$(t \
            "Allocating contiguous blocks with dd (please wait)..." \
            "正在分配连续磁盘块 (dd 写入中，请稍候)...")"
        dd_zero_file "$_path" "$_size_mb"
    fi

    chmod 600 "$_path"
    mkswap "$_path" >/dev/null
}

setup_disk_swap() {
    _path="$1"
    _size_mb="$2"
    _pri="$3"

    if [ "$_size_mb" -le 0 ]; then
        info "$(t "Disk swap size is 0; skipping." "磁盘 Swap 大小为 0，跳过创建。")"
        return 0
    fi

    analyze_storage_for_path "$_path"

    case "$TARGET_FS" in
        zfs)
            warn "$(t \
                "Target path is on ZFS! Regular swapfiles on ZFS can cause kernel deadlocks." \
                "目标路径位于 ZFS 文件系统！在 ZFS 上使用普通 swapfile 极易导致内核死锁。")"
            if ! confirm "$(t "Strongly recommended to abort. Force continue anyway?" "强烈建议取消，是否仍要强制继续?")" "n"; then
                return 1
            fi
            ;;
        tmpfs|ramfs|overlay|overlayfs|squashfs|nfs|nfs4|cifs|smb3|vfat|fat|msdos|ntfs|fuse*)
            die "$(t \
                "Filesystem '$TARGET_FS' does not support swapfiles. Choose another path or use ZRAM only." \
                "文件系统 $TARGET_FS 不支持创建 Swapfile，请更换路径或仅使用 ZRAM。")"
            ;;
    esac

    if [ "$_size_mb" -gt "$DISK_AVAIL_MB" ]; then
        die "$(t \
            "Insufficient disk space! Requested ${_size_mb}MB, available ${DISK_AVAIL_MB}MB." \
            "目标空间不足！需要 ${_size_mb}MB，可用仅 ${DISK_AVAIL_MB}MB。")"
    fi

    if [ "$_size_mb" -gt "$SAFE_SWAP_MAX_MB" ]; then
        warn "$(t \
            "Requested swap (${_size_mb}MB) exceeds recommended safe ceiling (${SAFE_SWAP_MAX_MB}MB), leaving low free disk space." \
            "所选 Swap (${_size_mb}MB) 超过了建议安全上限 (${SAFE_SWAP_MAX_MB}MB)，将导致磁盘剩余空间偏低。")"
        if ! confirm "$(t "Continue anyway?" "确认继续创建?")" "n"; then
            return 1
        fi
    fi

    if [ -r /proc/swaps ] && grep -q "^${_path}[[:space:]]" /proc/swaps 2>/dev/null; then
        info "$(t "Deactivating existing swapfile: $_path ..." "正在停用旧的 Swapfile: $_path ...")"
        swapoff "$_path"
    fi
    if [ -f "$_path" ]; then
        rm -f "$_path"
    fi

    if [ "$TARGET_FS" = "btrfs" ]; then
        create_btrfs_swapfile "$_path" "$_size_mb"
    else
        create_standard_swapfile "$_path" "$_size_mb" "$TARGET_FS"
    fi

    apply_selinux_swap_context "$_path"

    if [ -n "$_pri" ] && [ "$_pri" -gt 0 ]; then
        swapon -p "$_pri" "$_path" 2>/dev/null || swapon "$_path"
    else
        swapon "$_path"
    fi

    add_fstab_entry "$_path" "$_pri"

    printf "MANAGED_SWAP_PATH=%s\n" "$_path" > "$STATE_FILE"

    ok "$(t \
        "Disk swapfile enabled and persisted to /etc/fstab ($_path, $(format_mb "$_size_mb"), pri: $_pri)." \
        "磁盘 Swapfile 已启用并写入 /etc/fstab ($_path, $(format_mb "$_size_mb"), 优先级: $_pri)。")"
}

remove_disk_swap() {
    _path="${1:-}"
    if [ -z "$_path" ] && [ -r "$STATE_FILE" ]; then
        # shellcheck disable=SC1090
        . "$STATE_FILE"
        _path="${MANAGED_SWAP_PATH:-}"
    fi

    if [ -z "$_path" ] && [ -f /etc/fstab ]; then
        _path=$(awk -v m="$FSTAB_MARKER" 'index($0, m) > 0 {print $1; exit}' /etc/fstab || true)
    fi

    if [ -z "$_path" ]; then
        warn "$(t "No managed disk swapfile record found." "未找到本脚本管理的磁盘 Swapfile 记录。")"
        return 0
    fi

    info "$(t "Removing disk swapfile: $_path ..." "正在清理磁盘 Swapfile: $_path ...")"
    if [ -r /proc/swaps ] && grep -q "^${_path}[[:space:]]" /proc/swaps 2>/dev/null; then
        swapoff "$_path" || warn "$(t \
            "swapoff $_path failed (possibly insufficient free RAM to page data back in)." \
            "swapoff $_path 失败，可能当前内存不足以回迁数据。")"
    fi

    remove_fstab_entry "$_path"

    if [ -f "$_path" ]; then
        rm -f "$_path"
    fi

    _dir=$(dirname "$_path")
    if [ "$_dir" = "/swap" ] && [ -d "$_dir" ]; then
        if [ -z "$(ls -A "$_dir" 2>/dev/null)" ]; then
            if command -v btrfs >/dev/null 2>&1 && btrfs subvolume show "$_dir" >/dev/null 2>&1; then
                btrfs subvolume delete "$_dir" >/dev/null 2>&1 || rmdir "$_dir" 2>/dev/null || true
            else
                rmdir "$_dir" 2>/dev/null || true
            fi
        fi
    fi

    rm -f "$STATE_FILE"
    ok "$(t "Disk swapfile ($_path) removed." "磁盘 Swapfile ($_path) 已清理完成。")"
}

# ------------------------------------------------------------------------------
# Sysctl Memory Tuning
# ------------------------------------------------------------------------------
apply_sysctl_tuning() {
    _has_zram="$1"
    _has_swap="$2"

    mkdir -p /etc/sysctl.d

    if [ "$_has_zram" -eq 1 ] && [ "$_has_swap" -eq 0 ]; then
        if kernel_at_least 5 8; then
            _swappiness=180
        else
            _swappiness=100
        fi
        cat <<EOF > "$SYSCTL_CONF"
# Managed by setup-swap-zram.sh (Profile: ZRAM-only)
vm.swappiness = ${_swappiness}
vm.vfs_cache_pressure = 50
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
EOF
    elif [ "$_has_zram" -eq 1 ] && [ "$_has_swap" -eq 1 ]; then
        cat <<EOF > "$SYSCTL_CONF"
# Managed by setup-swap-zram.sh (Profile: Hybrid ZRAM + Disk Swap)
vm.swappiness = 60
vm.vfs_cache_pressure = 50
vm.page-cluster = 0
EOF
    elif [ "$_has_zram" -eq 0 ] && [ "$_has_swap" -eq 1 ]; then
        if [ "$RAM_TOTAL_MB" -le 1024 ]; then
            _swappiness=20
        else
            _swappiness=10
        fi
        cat <<EOF > "$SYSCTL_CONF"
# Managed by setup-swap-zram.sh (Profile: Disk Swap only)
vm.swappiness = ${_swappiness}
vm.vfs_cache_pressure = 50
EOF
    else
        return 0
    fi

    chmod 644 "$SYSCTL_CONF"
    if command -v sysctl >/dev/null 2>&1; then
        sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1 || true
    fi
    ok "$(t \
        "Kernel VM parameters tuned and saved to $SYSCTL_CONF." \
        "内核内存参数已优化并写入 $SYSCTL_CONF。")"
}

remove_sysctl_tuning() {
    if [ -f "$SYSCTL_CONF" ]; then
        rm -f "$SYSCTL_CONF"
        if command -v sysctl >/dev/null 2>&1; then
            sysctl --system >/dev/null 2>&1 || true
        fi
        ok "$(t "Removed $SYSCTL_CONF." "已移除 $SYSCTL_CONF。")"
    fi
}

# ------------------------------------------------------------------------------
# Dashboard, Formula Reference & Status Views
# ------------------------------------------------------------------------------
show_formula_reference() {
    printf "\n%b%s%b\n" "$C_BOLD" \
        "$(t "Dynamic Ratio Formulas (computed directly from actual RAM, then capped by disk & FS):" \
             "动态比例计算公式 (基于机器实际内存实时计算，再结合磁盘与文件系统上限微调):")" "$C_RESET"
    printf "  • ZRAM      : %s\n" \
        "$(t "RAM <= 2G -> 100% RAM | RAM > 2G -> sqrt(2 * RAM_GiB) GiB (cap: 32G)" \
             "内存 <= 2G -> 100% 内存 | 内存 > 2G -> sqrt(2 * RAM_GiB) GiB (上限 32G)")"
    printf "  • %-9s : %s\n\n" \
        "$(t "Disk Swap" "磁盘 Swap")" \
        "$(t "RAM <= 1G -> max(256M, 200% RAM) | RAM > 1G -> 2 * sqrt(RAM_GiB) GiB (cap: 32G)" \
             "内存 <= 1G -> max(256M, 200% 内存) | 内存 > 1G -> 2 * sqrt(RAM_GiB) GiB (上限 32G)")"

    printf "  %-10s | %-18s | %-18s\n" \
        "$(t "RAM" "物理内存")" "$(t "ZRAM (Ratio)" "ZRAM (占比)")" "$(t "Disk Swap (Ratio)" "磁盘 Swap (占比)")"
    printf "  -----------+--------------------+-------------------\n"

    for _sample_mb in 128 256 512 768 1024 2048 4096 8192 16384 32768 65536 131072 262144; do
        _sp=$(calculate_sizes_for_ram "$_sample_mb")
        _sz=$(printf "%s" "$_sp" | awk '{print $1}')
        _ss=$(printf "%s" "$_sp" | awk '{print $2}')
        printf "  %-10s | %-8s (%6s) | %-8s (%6s)\n" \
            "$(format_mb_human "$_sample_mb")" \
            "$(format_mb "$_sz")" "$(calc_ram_pct "$_sz" "$_sample_mb")" \
            "$(format_mb "$_ss")" "$(calc_ram_pct "$_ss" "$_sample_mb")"
    done

    printf "  -----------+--------------------+-------------------\n"
    _cur_pair=$(calculate_sizes_for_ram "$RAM_TOTAL_MB")
    _cur_z=$(printf "%s" "$_cur_pair" | awk '{print $1}')
    _cur_s=$(printf "%s" "$_cur_pair" | awk '{print $2}')
    printf "  %b%-10s | %-8s (%6s) | %-8s (%6s)%b  <- %s\n" \
        "$C_GREEN" "${RAM_TOTAL_MB}M" \
        "$(format_mb "$_cur_z")" "$(calc_ram_pct "$_cur_z" "$RAM_TOTAL_MB")" \
        "$(format_mb "$_cur_s")" "$(calc_ram_pct "$_cur_s" "$RAM_TOTAL_MB")" \
        "$C_RESET" "$(t "This host (before disk/FS cap)" "本机实际内存计算值 (磁盘/FS 限幅前)")"
}

show_status() {
    printf "\n%b================ %s ================%b\n" "$C_CYAN" \
        "$(t "Current Swap / ZRAM Status" "当前 Swap / ZRAM 运行状态")" "$C_RESET"
    if command -v free >/dev/null 2>&1; then
        free -h 2>/dev/null || free -m
    fi

    printf "\n%b[%s]%b\n" "$C_BOLD" "$(t "Active Swap Devices" "活动 Swap 设备")" "$C_RESET"
    if command -v swapon >/dev/null 2>&1 && swapon --show 2>/dev/null | grep -q .; then
        swapon --show
    elif [ -r /proc/swaps ]; then
        cat /proc/swaps
    else
        printf "  %s\n" "$(t "(No active swap devices or /proc/swaps unreadable)" "(无活动的 Swap 设备或 /proc/swaps 不可读)")"
    fi

    if [ -r /sys/block/zram0/mm_stat ] || [ -r /sys/block/zram0/disksize ]; then
        printf "\n%b[%s]%b\n" "$C_BOLD" "$(t "ZRAM Details (/dev/zram0)" "ZRAM 详情 (/dev/zram0)")" "$C_RESET"
        if command -v zramctl >/dev/null 2>&1; then
            zramctl
        else
            _ds=$(cat /sys/block/zram0/disksize 2>/dev/null || printf "0")
            _ca=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null || printf "unknown")
            printf "  Disksize  : %s MB\n" "$(( _ds / 1024 / 1024 ))"
            printf "  Algorithm : %s\n" "$_ca"
            if [ -r /sys/block/zram0/mm_stat ]; then
                awk '{ printf "  Orig Data : %.1f MB | Compressed: %.1f MB | Mem Used: %.1f MB\n", $1/1048576, $2/1048576, $3/1048576 }' /sys/block/zram0/mm_stat
            fi
        fi
    fi

    printf "\n%b[%s]%b\n" "$C_BOLD" "$(t "Kernel VM Parameters" "内核参数")" "$C_RESET"
    printf "  vm.swappiness         = %s\n" "$(cat /proc/sys/vm/swappiness 2>/dev/null || printf 'N/A')"
    printf "  vm.vfs_cache_pressure = %s\n" "$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null || printf 'N/A')"
    printf "  vm.page-cluster       = %s\n" "$(cat /proc/sys/vm/page-cluster 2>/dev/null || printf 'N/A')"
    printf "%b==========================================================%b\n" "$C_CYAN" "$C_RESET"
}

show_banner() {
    _z_pct=$(calc_ram_pct "$REC_ZRAM_MB" "$RAM_TOTAL_MB")
    _s_pct=$(calc_ram_pct "$REC_SWAP_MB" "$RAM_TOTAL_MB")

    printf "\n%b============================================================%b\n" "$C_BLUE" "$C_RESET"
    printf "%b   %s v%s%b\n" "$C_BOLD" \
        "$(t "Linux Swap & ZRAM Smart Setup Tool" "Linux Swap & ZRAM 智能交互配置工具")" \
        "$SCRIPT_VERSION" "$C_RESET"
    printf "%b============================================================%b\n" "$C_BLUE" "$C_RESET"
    printf "  %-13s: %s (%s / %s)\n" "$(t "OS / Init" "操作系统")" "$OS_NAME" "$OS_FAMILY" "$INIT_SYS"
    printf "  %-13s: %s (%s: %s)\n" "$(t "Kernel" "内核版本")" "$KERNEL_VER" "$(t "Virt" "虚拟化")" "$VIRT_TYPE"
    printf "  %-13s: %b%s MB%b (%s)\n" "$(t "Actual RAM" "实际内存")" "$C_GREEN" "$RAM_TOTAL_MB" "$C_RESET" "$(format_mb_human "$RAM_TOTAL_MB")"
    printf "  %-13s: %s (%s: %b%s%b)\n" "$(t "Swap Path" "目标路径")" "$SWAP_PATH" "$(t "FS" "文件系统")" "$C_CYAN" "$TARGET_FS" "$C_RESET"
    printf "  %-13s: %s %s / %s %s (%s: %s)\n" \
        "$(t "Disk Space" "磁盘空间")" \
        "$(t "Total" "总计")" "$(format_mb_human "$DISK_TOTAL_MB")" \
        "$(t "Free" "可用")" "$(format_mb_human "$DISK_AVAIL_MB")" \
        "$(t "Safe Swap Max" "安全上限")" "$(format_mb_human "$SAFE_SWAP_MAX_MB")"
    printf "  ----------------------------------------------------------\n"
    printf "  %b%s:%b\n" "$C_BOLD" "$(t "Calculated Profile (Dynamic Ratio)" "动态比例推荐方案")" "$C_RESET"
    printf "    • ZRAM      : %b%s%b (%s %s, %s: %s, %s: %s)\n" \
        "$C_GREEN" "$(format_mb "$REC_ZRAM_MB")" "$C_RESET" \
        "$_z_pct" "$(t "of RAM" "内存")" \
        "$(t "algo" "算法")" "$ZRAM_ALGO" "$(t "pri" "优先级")" "$ZRAM_PRI"
    printf "    • %-9s : %b%s%b (%s %s, %s: %s, %s: %s)\n" \
        "$(t "Disk Swap" "磁盘 Swap")" "$C_GREEN" "$(format_mb "$REC_SWAP_MB")" "$C_RESET" \
        "$_s_pct" "$(t "of RAM" "内存")" \
        "$(t "path" "路径")" "$SWAP_PATH" "$(t "pri" "优先级")" "$SWAP_PRI"
    if [ -n "$REC_SWAP_NOTE" ]; then
        printf "    %b%s: %s%b\n" "$C_YELLOW" "$(t "Note" "提示")" "$REC_SWAP_NOTE" "$C_RESET"
    fi
    printf "%b============================================================%b\n" "$C_BLUE" "$C_RESET"
}

# ------------------------------------------------------------------------------
# Interactive & Automated Workflows
# ------------------------------------------------------------------------------
run_apply() {
    _zram_mb="$1"
    _swap_mb="$2"
    _swap_path="$3"
    _algo="$4"

    _did_zram=0
    _did_swap=0

    if [ "$_zram_mb" -gt 0 ]; then
        if install_zram_service "$_zram_mb" "$_algo" "$ZRAM_PRI"; then
            _did_zram=1
        else
            warn "$(t "ZRAM setup failed; continuing with remaining steps..." "ZRAM 配置失败，继续处理后续步骤...")"
        fi
    fi

    if [ "$_swap_mb" -gt 0 ]; then
        if setup_disk_swap "$_swap_path" "$_swap_mb" "$SWAP_PRI"; then
            _did_swap=1
        else
            warn "$(t "Disk swap setup did not complete." "磁盘 Swap 配置未完成。")"
        fi
    fi

    if [ "$_did_zram" -eq 1 ] || [ "$_did_swap" -eq 1 ]; then
        apply_sysctl_tuning "$_did_zram" "$_did_swap"
        show_status
    else
        warn "$(t "No Swap or ZRAM changes were applied." "未应用任何 Swap 或 ZRAM 更改。")"
    fi
}

interactive_custom_flow() {
    _mode="$1"  # both | zram | swap
    _zram_mb=0
    _swap_mb=0
    _path="$SWAP_PATH"
    _algo="$ZRAM_ALGO"

    if [ "$_mode" = "both" ] || [ "$_mode" = "zram" ]; then
        while true; do
            prompt_read "$(t "Enter ZRAM size (e.g. 512M, 2.75G, 0 to disable)" "请输入 ZRAM 大小 (如 512M, 2.75G, 0 表示禁用)")" \
                "$(format_mb "$REC_ZRAM_MB")" _in_zram
            if _parsed=$(parse_size_to_mb "$_in_zram"); then
                _zram_mb="$_parsed"
                break
            fi
            warn "$(t "Invalid size format: $_in_zram. Use formats like 512M / 1.5G / 2G / 0." "无效的大小格式: $_in_zram，请输入如 512M / 1.5G / 2G / 0。")"
        done

        if [ "$_zram_mb" -gt 0 ]; then
            prompt_read "$(t "Enter ZRAM compression algorithm (zstd / lz4 / lzo-rle / lzo)" "请输入 ZRAM 压缩算法 (zstd / lz4 / lzo-rle / lzo)")" \
                "$ZRAM_ALGO" _algo
        fi
    fi

    if [ "$_mode" = "both" ] || [ "$_mode" = "swap" ]; then
        prompt_read "$(t "Enter swapfile path" "请输入 Swapfile 路径")" "$SWAP_PATH" _path
        analyze_storage_for_path "$_path"
        info "$(t \
            "Target $_path -> FS: $TARGET_FS | Free: $(format_mb_human "$DISK_AVAIL_MB") | Safe Max: $(format_mb_human "$SAFE_SWAP_MAX_MB")" \
            "路径 $_path 所在文件系统: $TARGET_FS | 可用空间: $(format_mb_human "$DISK_AVAIL_MB") | 建议上限: $(format_mb_human "$SAFE_SWAP_MAX_MB")")"

        _def_swap="$REC_SWAP_MB"
        if [ "$_def_swap" -gt "$SAFE_SWAP_MAX_MB" ]; then
            _def_swap=$(( (SAFE_SWAP_MAX_MB / 64) * 64 ))
        fi

        while true; do
            prompt_read "$(t "Enter disk swap size (e.g. 1G, 4G, 0 to disable)" "请输入磁盘 Swap 大小 (如 1G, 4G, 0 表示禁用)")" \
                "$(format_mb "$_def_swap")" _in_swap
            if _parsed=$(parse_size_to_mb "$_in_swap"); then
                _swap_mb="$_parsed"
                break
            fi
            warn "$(t "Invalid size format: $_in_swap. Use formats like 512M / 2G / 4G / 0." "无效的大小格式: $_in_swap，请输入如 512M / 2G / 4G / 0。")"
        done
    fi

    printf "\n%b%s:%b\n" "$C_BOLD" "$(t "Configuration summary" "即将应用以下配置")" "$C_RESET"
    printf "  • ZRAM      : %s (%s %s, %s: %s)\n" \
        "$(format_mb "$_zram_mb")" "$(calc_ram_pct "$_zram_mb" "$RAM_TOTAL_MB")" "$(t "of RAM" "内存")" \
        "$(t "algo" "算法")" "$_algo"
    printf "  • %-9s : %s (%s %s, %s: %s, FS: %s)\n" \
        "$(t "Disk Swap" "磁盘 Swap")" "$(format_mb "$_swap_mb")" "$(calc_ram_pct "$_swap_mb" "$RAM_TOTAL_MB")" "$(t "of RAM" "内存")" \
        "$(t "path" "路径")" "$_path" "$TARGET_FS"

    if confirm "$(t "Apply this configuration?" "确认执行?")" "y"; then
        run_apply "$_zram_mb" "$_swap_mb" "$_path" "$_algo"
    else
        info "$(t "Cancelled." "已取消操作。")"
    fi
}

interactive_menu() {
    while true; do
        show_banner
        printf "\n%s:\n" "$(t "Select an action" "请选择操作")"
        printf "  %b1)%b %s (ZRAM: %s + Swap: %s)\n" "$C_GREEN" "$C_RESET" \
            "$(t "Apply calculated profile" "一键应用动态计算推荐配置")" \
            "$(format_mb "$REC_ZRAM_MB")" "$(format_mb "$REC_SWAP_MB")"
        printf "  %b2)%b %s\n" "$C_CYAN" "$C_RESET" "$(t "Custom setup: ZRAM + Disk Swap" "自定义配置 ZRAM + 磁盘 Swap")"
        printf "  %b3)%b %s\n" "$C_CYAN" "$C_RESET" "$(t "Setup ZRAM only" "仅配置 ZRAM")"
        printf "  %b4)%b %s\n" "$C_CYAN" "$C_RESET" "$(t "Setup Disk Swap only" "仅配置磁盘 Swap")"
        printf "  %b5)%b %s\n" "$C_YELLOW" "$C_RESET" "$(t "Show current status & VM parameters" "查看当前状态与内核参数")"
        printf "  %b6)%b %s\n" "$C_YELLOW" "$C_RESET" "$(t "Show dynamic sizing formula & curve" "查看动态比例公式与参考曲线")"
        printf "  %b7)%b %s\n" "$C_RED" "$C_RESET" "$(t "Remove managed Swap & ZRAM" "卸载 / 清理本脚本创建的 Swap 与 ZRAM")"
        printf "  %b8)%b %s\n" "$C_GRAY" "$C_RESET" "$(t "Switch language (中文)" "切换语言 (English)")"
        printf "  %b0)%b %s\n\n" "$C_GRAY" "$C_RESET" "$(t "Exit" "退出")"

        prompt_read "$(t "Enter choice [0-8]" "请输入选项 [0-8]")" "1" _choice
        case "$_choice" in
            1)
                if confirm "$(t \
                    "Apply calculated profile (ZRAM $(format_mb "$REC_ZRAM_MB"), Swap $(format_mb "$REC_SWAP_MB") @ $SWAP_PATH)?" \
                    "确认应用推荐配置 (ZRAM $(format_mb "$REC_ZRAM_MB"), Swap $(format_mb "$REC_SWAP_MB") @ $SWAP_PATH)?")" "y"; then
                    run_apply "$REC_ZRAM_MB" "$REC_SWAP_MB" "$SWAP_PATH" "$ZRAM_ALGO"
                fi
                ;;
            2)
                interactive_custom_flow "both"
                ;;
            3)
                interactive_custom_flow "zram"
                ;;
            4)
                interactive_custom_flow "swap"
                ;;
            5)
                show_status
                ;;
            6)
                show_formula_reference
                ;;
            7)
                if confirm "$(t \
                    "Stop and remove managed ZRAM, disk swapfile, and sysctl tuning?" \
                    "确认停用并删除本脚本创建的 ZRAM、Swapfile 及 sysctl 调优配置?")" "n"; then
                    remove_zram_service
                    remove_disk_swap "$SWAP_PATH"
                    remove_sysctl_tuning
                    show_status
                fi
                ;;
            8)
                if [ "$LANG_CODE" = "en" ]; then
                    LANG_CODE="zh"
                else
                    LANG_CODE="en"
                fi
                detect_ram_and_calculate
                adjust_swap_recommendation
                continue
                ;;
            0|q|Q|exit)
                info "$(t "Bye!" "再见！")"
                exit 0
                ;;
            *)
                warn "$(t "Invalid choice: $_choice" "无效选项: $_choice")"
                ;;
        esac

        printf "\n"
        prompt_read "$(t "Press Enter to return to menu (or 'q' to quit)" "按回车返回主菜单 (输入 q 退出)")" "" _pause
        case "$_pause" in
            q|Q) exit 0 ;;
        esac
        analyze_storage_for_path "$SWAP_PATH"
        detect_ram_and_calculate
        adjust_swap_recommendation
    done
}

# ------------------------------------------------------------------------------
# CLI Argument Parsing
# ------------------------------------------------------------------------------
usage() {
    if [ "$LANG_CODE" = "zh" ]; then
        cat <<EOF
用法: $0 [选项]

交互式及自动化配置 Linux Swap 与 ZRAM (支持 Alpine / Debian / RHEL 及 Btrfs/XFS/ext4)。

选项:
  --lang <en|zh>       指定界面语言 (默认: en 英语)
  --auto               非交互模式，按实际内存/磁盘/文件系统动态计算并直接应用
  -y, --yes            自动确认所有提示
  --mode <模式>        指定模式: both | zram | swap | status | remove
  --zram <大小>        指定 ZRAM 大小 (例如: 512M, 2.75G, 0)
  --swap <大小>        指定磁盘 Swap 大小 (例如: 1G, 4G, 0)
  --swap-path <路径>   指定 Swapfile 路径 (默认 ext4/xfs 为 /swapfile，btrfs 为 /swap/swapfile)
  --algo <算法>        指定 ZRAM 压缩算法 (zstd | lz4 | lzo-rle | lzo)
  --skip-deps          跳过自动依赖包检测与安装
  -h, --help           显示此帮助信息
  -v, --version        显示版本号

GitHub 远程调用示例:
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh -s -- --auto
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh -s -- --lang zh --mode both --zram 2G --swap 4G -y
EOF
    else
        cat <<EOF
Usage: $0 [OPTIONS]

Interactive & automated Linux Swap and ZRAM setup tool (Alpine / Debian / RHEL, ext4 / XFS / Btrfs).

Options:
  --lang <en|zh>       UI language (default: en)
  --auto               Non-interactive mode; dynamically calculate from actual RAM/disk/FS and apply
  -y, --yes            Auto-confirm all prompts
  --mode <MODE>        Operation mode: both | zram | swap | status | remove
  --zram <SIZE>        ZRAM size (e.g. 512M, 2.75G, 0)
  --swap <SIZE>        Disk swap size (e.g. 1G, 4G, 0)
  --swap-path <PATH>   Swapfile path (default: /swapfile, or /swap/swapfile on Btrfs)
  --algo <ALGO>        ZRAM compression algorithm (zstd | lz4 | lzo-rle | lzo)
  --skip-deps          Skip automatic dependency check & package installation
  -h, --help           Show this help message
  -v, --version        Show script version

GitHub Direct Execution Examples:
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh -s -- --auto
  curl -sSL https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-swap-zram.sh | sudo sh -s -- --mode both --zram 2G --swap 4G -y
EOF
    fi
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --lang)
                [ $# -ge 2 ] || die "--lang requires an argument (en | zh)"
                CLI_LANG="$2"
                LANG_CODE=$(normalize_lang "$CLI_LANG") || die "Unsupported language: $CLI_LANG (use 'en' or 'zh')"
                shift
                ;;
            --auto)
                CLI_AUTO=1
                CLI_YES=1
                ;;
            -y|--yes)
                CLI_YES=1
                ;;
            --mode)
                [ $# -ge 2 ] || die "--mode requires an argument"
                CLI_MODE="$2"
                shift
                ;;
            --zram)
                [ $# -ge 2 ] || die "--zram requires an argument"
                CLI_ZRAM="$2"
                shift
                ;;
            --swap)
                [ $# -ge 2 ] || die "--swap requires an argument"
                CLI_SWAP="$2"
                shift
                ;;
            --swap-path)
                [ $# -ge 2 ] || die "--swap-path requires an argument"
                CLI_SWAP_PATH="$2"
                shift
                ;;
            --algo)
                [ $# -ge 2 ] || die "--algo requires an argument"
                CLI_ALGO="$2"
                shift
                ;;
            --skip-deps)
                CLI_SKIP_DEPS=1
                ;;
            -v|--version)
                printf "setup-swap-zram.sh v%s\n" "$SCRIPT_VERSION"
                exit 0
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown argument: $1 (use --help for usage)"
                ;;
        esac
        shift
    done
}

# ------------------------------------------------------------------------------
# Main Entrypoint
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"

    if [ "$CLI_MODE" = "status" ]; then
        detect_os
        detect_ram_and_calculate
        choose_default_swap_path
        analyze_storage_for_path "$SWAP_PATH"
        adjust_swap_recommendation
        detect_best_zram_algo
        show_banner
        show_status
        exit 0
    fi

    # Ask language first in interactive mode (Enter defaults to English)
    select_language

    check_root
    detect_os
    ensure_core_dependencies
    detect_ram_and_calculate
    choose_default_swap_path
    analyze_storage_for_path "$SWAP_PATH"
    adjust_swap_recommendation
    detect_best_zram_algo

    # Non-interactive / CLI execution path
    if [ "$CLI_AUTO" -eq 1 ] || [ -n "$CLI_MODE" ] || [ -n "$CLI_ZRAM" ] || [ -n "$CLI_SWAP" ]; then
        case "${CLI_MODE:-both}" in
            remove)
                remove_zram_service
                remove_disk_swap "$SWAP_PATH"
                remove_sysctl_tuning
                show_status
                exit 0
                ;;
            both)
                _z="$REC_ZRAM_MB"
                _s="$REC_SWAP_MB"
                ;;
            zram)
                _z="$REC_ZRAM_MB"
                _s=0
                ;;
            swap)
                _z=0
                _s="$REC_SWAP_MB"
                ;;
            *)
                die "$(t \
                    "Unsupported --mode value: $CLI_MODE (valid: both, zram, swap, status, remove)" \
                    "不支持的 --mode 值: $CLI_MODE (可选: both, zram, swap, status, remove)")"
                ;;
        esac

        if [ -n "$CLI_ZRAM" ]; then
            _z=$(parse_size_to_mb "$CLI_ZRAM") || die "$(t "Invalid --zram size: $CLI_ZRAM" "无效的 --zram 大小: $CLI_ZRAM")"
        fi
        if [ -n "$CLI_SWAP" ]; then
            _s=$(parse_size_to_mb "$CLI_SWAP") || die "$(t "Invalid --swap size: $CLI_SWAP" "无效的 --swap 大小: $CLI_SWAP")"
        fi

        show_banner
        run_apply "$_z" "$_s" "$SWAP_PATH" "$ZRAM_ALGO"
        exit 0
    fi

    interactive_menu
}

main "$@"
