#!/bin/bash
set -euo pipefail

# 确保脚本以 root 权限运行
if [ "$EUID" -ne 0 ]; then
    echo "请使用 root 权限运行此脚本 (例如: sudo bash install_gonic.sh)"
    exit 1
fi

# 检查必要依赖
for cmd in curl install systemctl groupadd useradd awk sed; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要命令 $cmd，请先安装后再运行。"
        exit 1
    fi
done

echo "======================================"
echo "    Gonic 安装与自动更新脚本             "
echo "======================================"

# 1. 通过网页 302 重定向获取最新 Release Tag（不走 api.github.com，不受 API 限流影响）
echo ">> 正在获取 Gonic 最新版本号..."
if ! HEADERS=$(curl -fsSI --connect-timeout 15 --retry 3 "https://github.com/sentriz/gonic/releases/latest"); then
    echo "错误: 无法连接到 GitHub，请检查网络连接。"
    exit 1
fi

LATEST_TAG=$(printf '%s\n' "$HEADERS" \
    | awk 'tolower($1)=="location:" {sub(/\r$/, "", $2); print $2}' \
    | tail -n 1 \
    | sed -nE 's#.*/releases/tag/([^/]+)$#\1#p')

if [ -z "$LATEST_TAG" ]; then
    echo "错误: 无法解析最新版本号，请检查网络或仓库发布页状态。"
    exit 1
fi
echo "线上最新版本为: $LATEST_TAG"

# 2. 检测本地状态并判定是安装还是升级
IS_UPDATE=0
if [ -f "/etc/gonic/config" ] && [ -x "/usr/local/bin/gonic" ]; then
    LOCAL_VERSION=$(/usr/local/bin/gonic -version 2>/dev/null | awk '{print $1}' || true)

    if [ "$LOCAL_VERSION" = "$LATEST_TAG" ]; then
        echo ">> 检查完毕: 本地已是最新版本 ($LOCAL_VERSION)，无需更新。退出脚本。"
        exit 0
    else
        echo ">> 发现新版本: ${LOCAL_VERSION:-unknown} -> 将升级至 $LATEST_TAG"
        IS_UPDATE=1
    fi
else
    echo ">> 未检测到完整安装环境，准备执行全新安装..."
fi

# 3. 判断系统架构
echo ">> 正在检测系统架构..."
OS_ARCH=$(uname -m)
case "$OS_ARCH" in
    x86_64)
        GONIC_ARCH="amd64"
        ;;
    aarch64)
        GONIC_ARCH="arm64"
        ;;
    i386|i686)
        GONIC_ARCH="386"
        ;;
    *)
        echo "错误: 不支持的架构 $OS_ARCH"
        exit 1
        ;;
esac
echo "检测到架构: $GONIC_ARCH"

# 4. 先下载到临时目录，确保下载完整后再停止旧服务并替换
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

DOWNLOAD_URL="https://github.com/sentriz/gonic/releases/download/${LATEST_TAG}/gonic-linux-${GONIC_ARCH}-${LATEST_TAG}"
echo ">> 正在下载二进制文件: $DOWNLOAD_URL"

if ! curl -fL --progress-bar --connect-timeout 15 --retry 3 -o "${TMP_DIR}/gonic" "$DOWNLOAD_URL"; then
    echo "错误: 下载失败，旧版服务未受影响。请检查网络或链接: $DOWNLOAD_URL"
    exit 1
fi

# 5. 停止正在运行的服务（仅在升级且新文件已就绪时）并安装二进制
if [ "$IS_UPDATE" -eq 1 ]; then
    echo ">> [升级] 正在停止 gonic 服务以替换二进制文件..."
    systemctl stop gonic 2>/dev/null || true
fi

install -m 755 "${TMP_DIR}/gonic" /usr/local/bin/gonic
echo ">> 二进制文件已就绪: /usr/local/bin/gonic"

# 6. 环境配置分流逻辑
if [ "$IS_UPDATE" -eq 0 ]; then
    # 【全新安装分支】
    echo ">> [全新安装] 正在检查并创建专用 gonic 用户与系统目录..."
    if ! getent group gonic >/dev/null 2>&1; then
        groupadd -r gonic
    fi
    if ! id -u gonic >/dev/null 2>&1; then
        useradd -r -g gonic -M -s /bin/false gonic
    fi

    mkdir -p /var/lib/gonic/podcasts /var/lib/gonic/playlists /etc/gonic
    chown -R gonic:gonic /var/lib/gonic

    if [ ! -f /etc/gonic/config ]; then
        echo ">> [全新安装] 正在拉取官方配置文件..."
        curl -fsSL --connect-timeout 15 --retry 3 \
            -o "${TMP_DIR}/config" \
            "https://raw.githubusercontent.com/sentriz/gonic/master/contrib/config"
        install -m 644 "${TMP_DIR}/config" /etc/gonic/config
    else
        echo ">> 配置文件 /etc/gonic/config 已存在，跳过覆盖以保留自定义配置。"
    fi

    if [ ! -f /etc/systemd/system/gonic.service ]; then
        echo ">> [全新安装] 正在拉取官方 systemd 服务文件..."
        curl -fsSL --connect-timeout 15 --retry 3 \
            -o "${TMP_DIR}/gonic.service" \
            "https://raw.githubusercontent.com/sentriz/gonic/master/contrib/gonic.service"
        install -m 644 "${TMP_DIR}/gonic.service" /etc/systemd/system/gonic.service
    else
        echo ">> 服务文件 /etc/systemd/system/gonic.service 已存在，跳过覆盖以保留自定义配置。"
    fi

    echo ">> 正在重载 systemd 守护进程..."
    systemctl daemon-reload
    systemctl enable gonic

    echo "======================================"
    echo "全新安装完成！"
    echo ""
    echo "重要提示: 服务已设置为开机自启，但目前尚未启动。"
    echo "你必须先编辑配置文件，指定你的音乐目录："
    echo "   sudo nano /etc/gonic/config"
    echo "将其中的 music-path 修改为你的实际路径"
    echo "修改完成后，使用以下命令启动服务："
    echo "   sudo systemctl start gonic"
    echo "======================================"
else
    # 【更新升级分支】
    echo ">> [升级完毕] 正在重新启动 gonic 服务..."
    systemctl daemon-reload
    systemctl restart gonic

    echo "======================================"
    echo "服务升级完成！当前运行版本: $LATEST_TAG"
    echo "======================================"
fi
