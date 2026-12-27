#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 1. 检查 root 权限
if [[ "$EUID" -ne 0 ]]; then
    echo -e "\033[31m错误：权限不足！请使用 root 用户或 sudo 执行此脚本。\033[0m" >&2
    exit 1
fi

# 本脚本管理的全部文件路径（便于部署与一键清理保持严格一致）
APT_CONF_FOLD="/etc/apt/apt.conf.d/99force-confold"
APT_CONF_AUTO="/etc/apt/apt.conf.d/20auto-upgrades"
APT_CONF_CUSTOM="/etc/apt/apt.conf.d/99unattended-upgrades-custom.conf"
NEEDRESTART_CONF="/etc/needrestart/conf.d/99-auto-restart.conf"
TIMER_DAILY_DIR="/etc/systemd/system/apt-daily.timer.d"
TIMER_UPGRADE_DIR="/etc/systemd/system/apt-daily-upgrade.timer.d"
MOTD_SCRIPT="/etc/update-motd.d/99-reboot-status"

# =========================================================
# 选项 1：部署 Debian/Ubuntu 自动升级
# =========================================================
deploy_auto_upgrades() {
    if [[ ! -r /etc/os-release ]]; then
        echo -e "\033[31m错误：无法读取 /etc/os-release，无法识别当前系统。\033[0m" >&2
        exit 1
    fi

    # shellcheck source=/dev/null
    source /etc/os-release

    local origins_pattern=""
    case "${ID:-}" in
        debian)
            origins_pattern=$(cat << 'EOF'
    "origin=Debian,codename=${distro_codename},label=Debian";
    "origin=Debian,codename=${distro_codename}-updates";
    "origin=Debian,codename=${distro_codename},label=Debian-Security";
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
EOF
)
            ;;
        ubuntu)
            origins_pattern=$(cat << 'EOF'
    "origin=Ubuntu,codename=${distro_codename},label=Ubuntu";
    "origin=Ubuntu,codename=${distro_codename}-security,label=Ubuntu";
    "origin=Ubuntu,codename=${distro_codename}-updates,label=Ubuntu";
EOF
)
            ;;
        *)
            echo -e "\033[31m错误：自动升级部署仅支持 Debian / Ubuntu（当前检测到 ID=${ID:-unknown}）。\033[0m" >&2
            exit 1
            ;;
    esac

    if ! command -v apt-get >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
        echo -e "\033[31m错误：缺少 apt-get 或 systemctl，无法继续配置。\033[0m" >&2
        exit 1
    fi

    echo -e "\033[32m[1/5] 环境检查通过 (${PRETTY_NAME:-$ID})，配置 DPKG 非交互默认策略...\033[0m"
    mkdir -p /etc/apt/apt.conf.d
    cat << 'EOF' > "$APT_CONF_FOLD"
Dpkg::Options {
    "--force-confdef";
    "--force-confold";
};
EOF

    echo -e "\033[32m[2/5] 更新软件源并安装 unattended-upgrades 与 needrestart...\033[0m"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y unattended-upgrades needrestart

    echo -e "\033[32m[3/5] 写入周期任务、needrestart 与无人值守更新策略...\033[0m"
    cat << 'EOF' > "$APT_CONF_AUTO"
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

    mkdir -p /etc/needrestart/conf.d
    cat << 'EOF' > "$NEEDRESTART_CONF"
$nrconf{restart} = 'a';
$nrconf{kernelhints} = 0;
EOF

    cat << EOF > "$APT_CONF_CUSTOM"
// 自定义无人值守更新策略
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
${origins_pattern}
};

// 自动清理与定时重启配置
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF

    echo -e "\033[32m[4/5] 校验 APT 配置语法并配置 systemd 定时器...\033[0m"
    apt-config dump >/dev/null

    mkdir -p "$TIMER_DAILY_DIR" "$TIMER_UPGRADE_DIR"
    cat << 'EOF' > "${TIMER_DAILY_DIR}/override.conf"
[Timer]
OnCalendar=
OnCalendar=*-*-* 03:00:00
RandomizedDelaySec=5m
EOF

    cat << 'EOF' > "${TIMER_UPGRADE_DIR}/override.conf"
[Timer]
OnCalendar=
OnCalendar=*-*-* 03:30:00
RandomizedDelaySec=5m
EOF

    echo -e "\033[32m[5/5] 重载并启用服务与定时器...\033[0m"
    systemctl daemon-reload
    systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
    systemctl restart unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer

    local current_tz
    current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || date +%Z)"

    echo ""
    echo -e "\033[32m自动升级部署完成！当前生效的更新源策略：\033[0m"
    apt-config dump Unattended-Upgrade::Origins-Pattern
    echo "--------------------------------------------------"
    echo "当前系统时区: ${current_tz}（更新与 04:00 自动重启均按此时区执行）"
    echo "演练测试命令: unattended-upgrade --dry-run --debug"
    echo "--------------------------------------------------"
    systemctl list-timers --all 'apt*'
}

# =========================================================
# 选项 2：设置 MOTD 重启状态提示
# =========================================================
setup_motd() {
    echo -e "\033[32m正在配置动态 MOTD 重启状态提示 (${MOTD_SCRIPT})...\033[0m"

    mkdir -p /etc/update-motd.d

    # 使用 POSIX sh 保证 SSH 登录时毫秒级执行；文件名不含后缀以确保 run-parts 正常调用
    cat << 'EOF' > "$MOTD_SCRIPT"
#!/bin/sh

RUNNING_KERNEL=$(uname -r)
REBOOT_FLAG=""
REBOOT_PKGS=""

if [ -f /run/reboot-required ]; then
    REBOOT_FLAG="/run/reboot-required"
    [ -s /run/reboot-required.pkgs ] && REBOOT_PKGS="/run/reboot-required.pkgs"
elif [ -f /var/run/reboot-required ]; then
    REBOOT_FLAG="/var/run/reboot-required"
    [ -s /var/run/reboot-required.pkgs ] && REBOOT_PKGS="/var/run/reboot-required.pkgs"
fi

# 兜底检测：检查 /boot/vmlinuz 软链接指向的内核版本是否与当前运行内核不一致
LATEST_KERNEL=""
if [ -L /boot/vmlinuz ]; then
    TARGET_KERNEL=$(readlink -f /boot/vmlinuz 2>/dev/null || true)
    if [ -n "$TARGET_KERNEL" ]; then
        LATEST_KERNEL=$(basename "$TARGET_KERNEL" | sed 's/^vmlinuz-//')
    fi
fi

printf '\n'
if [ -n "$REBOOT_FLAG" ]; then
    printf '\033[1;31m[!] 系统状态: 需要重启以应用最新更新 (当前内核: %s)\033[0m\n' "$RUNNING_KERNEL"
    if [ -n "$REBOOT_PKGS" ]; then
        PKGS=$(sort -u "$REBOOT_PKGS" | tr '\n' ' ' | sed 's/[[:space:]]*$//')
        [ -n "$PKGS" ] && printf '\033[33m    触发软件包: %s\033[0m\n' "$PKGS"
    fi
elif [ -n "$LATEST_KERNEL" ] && [ "$LATEST_KERNEL" != "$RUNNING_KERNEL" ]; then
    printf '\033[1;33m[!] 系统状态: 检测到已安装新内核 (%s)，当前运行 (%s)，建议重启生效\033[0m\n' "$LATEST_KERNEL" "$RUNNING_KERNEL"
else
    printf '\033[32m[OK] 系统状态: 当前无需重启 (运行内核: %s)\033[0m\n' "$RUNNING_KERNEL"
fi
printf '\n'
EOF

    chmod 0755 "$MOTD_SCRIPT"

    # 检查 PAM 是否启用了动态 MOTD
    if [[ -f /etc/pam.d/sshd ]] && ! grep -Eq '^[[:space:]]*session[[:space:]]+.*pam_motd\.so.*motd=/run/motd\.dynamic' /etc/pam.d/sshd; then
        echo -e "\033[33m提示：未在 /etc/pam.d/sshd 中检测到 pam_motd.so (motd=/run/motd.dynamic)，若登录后未显示，请检查 PAM 或 sshd 的 UsePAM 配置。\033[0m"
    fi

    # 尝试立即刷新动态 MOTD 缓存（如存在 run-parts）
    if command -v run-parts >/dev/null 2>&1 && [[ -d /etc/update-motd.d ]]; then
        run-parts --lsbsysinit /etc/update-motd.d > /run/motd.dynamic 2>/dev/null || true
    fi

    echo -e "\033[32mMOTD 配置完成！当前实时预览效果如下：\033[0m"
    echo "--------------------------------------------------"
    "$MOTD_SCRIPT"
    echo "--------------------------------------------------"
}

# =========================================================
# 选项 3：一键移除本脚本的所有修改
# =========================================================
remove_all_changes() {
    local interactive_mode="${1:-true}"
    echo -e "\033[33m正在移除本脚本写入的所有配置与修改...\033[0m"

    local files=(
        "$APT_CONF_FOLD"
        "$APT_CONF_AUTO"
        "$APT_CONF_CUSTOM"
        "$NEEDRESTART_CONF"
        "${TIMER_DAILY_DIR}/override.conf"
        "${TIMER_UPGRADE_DIR}/override.conf"
        "$MOTD_SCRIPT"
    )

    local f
    for f in "${files[@]}"; do
        if [[ -e "$f" ]]; then
            rm -f "$f"
            echo "  已删除: $f"
        fi
    done

    # 若 drop-in 目录已空则顺手清理
    rmdir "$TIMER_DAILY_DIR" 2>/dev/null || true
    rmdir "$TIMER_UPGRADE_DIR" 2>/dev/null || true

    # 重载 systemd 并恢复默认定时器
    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload
        systemctl disable --now unattended-upgrades.service 2>/dev/null || true
        if systemctl is-active --quiet apt-daily.timer 2>/dev/null; then
            systemctl restart apt-daily.timer 2>/dev/null || true
        fi
        if systemctl is-active --quiet apt-daily-upgrade.timer 2>/dev/null; then
            systemctl restart apt-daily-upgrade.timer 2>/dev/null || true
        fi
    fi

    # 刷新动态 MOTD 缓存，清除残留的重启状态输出
    if command -v run-parts >/dev/null 2>&1 && [[ -d /etc/update-motd.d && -f /run/motd.dynamic ]]; then
        run-parts --lsbsysinit /etc/update-motd.d > /run/motd.dynamic 2>/dev/null || true
    fi

    # 校验移除后的 APT 配置仍健康
    if command -v apt-config >/dev/null 2>&1; then
        apt-config dump >/dev/null
    fi

    # 交互模式下可选卸载安装的软件包（默认不卸载，避免影响系统已有依赖）
    if [[ "$interactive_mode" == "true" && -t 0 ]] && command -v apt-get >/dev/null 2>&1; then
        read -r -p "是否同时卸载 unattended-upgrades 和 needrestart 软件包？[y/N]: " purge_pkgs
        if [[ "${purge_pkgs:-N}" =~ ^[Yy]$ ]]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get remove -y unattended-upgrades needrestart || true
            apt-get autoremove -y || true
        fi
    fi

    echo -e "\033[32m所有由本脚本引入的配置修改已清理完成。\033[0m"
}

# =========================================================
# 菜单与入口路由
# =========================================================
show_menu() {
    echo "=================================================="
    echo "        系统自动升级与重启状态 MOTD 管理工具        "
    echo "=================================================="
    echo "  1. 部署系统自动升级 (unattended-upgrades + 定时器)"
    echo "  2. 设置登录 MOTD 重启状态提示"
    echo "  3. 一键移除所有修改"
    echo "  0. 退出"
    echo "=================================================="
}

main() {
    local action="${1:-}"

    # 支持命令行直接传参非交互运行: bash script.sh 1 | 2 | 3
    if [[ -n "$action" ]]; then
        case "$action" in
            1) deploy_auto_upgrades ;;
            2) setup_motd ;;
            3) remove_all_changes "false" ;;
            -h|--help)
                echo "用法: $0 [1|2|3]"
                echo "  1  部署系统自动升级"
                echo "  2  设置登录 MOTD 重启状态提示"
                echo "  3  一键移除所有修改"
                ;;
            *)
                echo "错误: 无效选项 '$action'，仅支持 1 / 2 / 3。" >&2
                exit 1
                ;;
        esac
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo "错误: 非交互模式下请直接传入选项参数，例如: bash $0 1" >&2
        exit 1
    fi

    while true; do
        show_menu
        read -r -p "请选择操作 [0-3]: " choice
        case "$choice" in
            1) deploy_auto_upgrades; break ;;
            2) setup_motd; break ;;
            3) remove_all_changes "true"; break ;;
            0) echo "已退出。"; exit 0 ;;
            *) echo -e "\033[31m无效输入，请输入 0 到 3 之间的数字。\033[0m\n" ;;
        esac
    done
}

main "$@"
