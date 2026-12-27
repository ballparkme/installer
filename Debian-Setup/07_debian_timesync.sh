#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive

if [[ "$EUID" -ne 0 ]]; then
    echo "错误: 请使用 root 权限运行此脚本 (例如: sudo bash $0)" >&2
    exit 1
fi

echo "====================================="
echo "  正在配置系统时间同步与时区 (Asia/Shanghai)"
echo "====================================="

echo "[1/5] 正在安装 systemd-timesyncd..."
apt-get update -qq
apt-get install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    systemd-timesyncd

echo "[2/5] 启动时间同步服务并配置开机自启..."
systemctl enable --now systemd-timesyncd

echo "[3/5] 开启网络时间协议 (NTP) 同步..."
timedatectl set-ntp true

echo "[4/5] 设置系统时区为 Asia/Shanghai (东八区)..."
timedatectl set-timezone Asia/Shanghai

echo "[5/5] 配置完成！当前的系统时间状态如下："
echo "-------------------------------------"
timedatectl status
echo "-------------------------------------"

