#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive

# 检查是否以 root 权限运行
if [[ "$EUID" -ne 0 ]]; then
    echo "❌ 错误: 请使用 root 权限或 sudo 运行此脚本。" >&2
    exit 1
fi

APT_DPKG_OPTS=(
    -o Dpkg::Options::="--force-confdef"
    -o Dpkg::Options::="--force-confold"
)

echo "🔄 开始更新软件包列表并升级系统..."
apt-get update
apt-get upgrade -y "${APT_DPKG_OPTS[@]}"

echo ""
echo "=================================================="
echo "🧹 清理系统组件"
echo "=================================================="

# 检测并自动删除 rsyslog（若残留已卸载但未 purge 的配置也会一并清掉）
if dpkg -s rsyslog >/dev/null 2>&1; then
    echo "🗑️ 检测到系统已安装 rsyslog，正在自动卸载..."
    apt-get purge -y rsyslog
    apt-get autoremove -y
    echo "✅ rsyslog 已成功卸载。"
else
    echo "⏭️ 系统未安装 rsyslog，无需清理。"
fi

# 默认必装的核心包列表（排除了 ufw, fail2ban 和 nftables）
CORE_PACKAGES=(
    nano
    curl
    iperf3
    dos2unix
    zstd
    cron
    sudo
    logrotate
    wget
    iputils-ping
    unzip
    unattended-upgrades
    htop
    needrestart
)

echo ""
echo "=================================================="
echo "📦 开始安装软件包"
echo "=================================================="
echo "即将安装核心组件:"
echo "${CORE_PACKAGES[*]}"
echo "--------------------------------------------------"

apt-get install -y "${APT_DPKG_OPTS[@]}" "${CORE_PACKAGES[@]}"

# 可选美化组件，在 Debian 12 等无源环境下优雅跳过
if apt-cache show fastfetch >/dev/null 2>&1; then
    apt-get install -y "${APT_DPKG_OPTS[@]}" fastfetch || echo "⚠️ fastfetch 安装失败，已跳过。"
else
    echo "⏭️ 当前软件源未收录 fastfetch，已跳过。"
fi

echo ""
echo "🎉 所有清理与安装任务已完成！"
