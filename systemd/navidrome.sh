#!/bin/bash
set -euo pipefail
umask 022

NAVI_BIN="/usr/local/bin/navidrome"
NAVI_DATA_DIR="/var/lib/navidrome"
NAVI_CONF_DIR="/etc/navidrome"
NAVI_CONF_FILE="${NAVI_CONF_DIR}/navidrome.toml"
NAVI_UNIT_FILE="/etc/systemd/system/navidrome.service"

# 0. 检查是否以 root 权限运行
if [ "$EUID" -ne 0 ]; then
    echo "请使用 root 权限 (sudo) 运行此脚本。"
    exit 1
fi

# 检查必要依赖
for cmd in curl tar install systemctl groupadd useradd sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要命令 $cmd，请先安装后再运行。"
        exit 1
    fi
done

# 1. 检测系统架构
OS_ARCH=$(uname -m)
case "$OS_ARCH" in
    x86_64) NAVI_ARCH="amd64" ;;
    aarch64) NAVI_ARCH="arm64" ;;
    armv7l) NAVI_ARCH="armv7" ;;
    riscv64) NAVI_ARCH="riscv64" ;;
    i386|i686) NAVI_ARCH="386" ;;
    *) echo "错误: 暂不支持的架构 $OS_ARCH"; exit 1 ;;
esac

# 2. 通过网页 302 重定向获取 Navidrome 最新版本（不走 api.github.com，不受 API 限流影响）
echo "正在获取 Navidrome 最新版本信息..."
if ! HEADERS=$(curl -fsSI --connect-timeout 15 --retry 3 "https://github.com/navidrome/navidrome/releases/latest"); then
    echo "错误: 无法连接到 GitHub，请检查网络。"
    exit 1
fi

LATEST_VERSION=$(printf '%s\n' "$HEADERS" \
    | awk 'tolower($1)=="location:" {sub(/\r$/, "", $2); print $2}' \
    | tail -n 1 \
    | sed -nE 's#.*/releases/tag/v?([^/]+)$#\1#p')

if [ -z "$LATEST_VERSION" ]; then
    echo "错误: 无法解析最新版本号，请检查网络或仓库发布页状态。"
    exit 1
fi

# 3. 锁定绝对路径并降权检查本地版本
IS_UPDATE=0
if [ -x "$NAVI_BIN" ]; then
    CHECK_USER=""
    if id -u navidrome >/dev/null 2>&1; then
        CHECK_USER="navidrome"
    elif id -u nobody >/dev/null 2>&1; then
        CHECK_USER="nobody"
    else
        echo "错误: 未找到可用的非特权用户（navidrome 或 nobody）用于安全检查本地版本。"
        exit 1
    fi

    if command -v runuser >/dev/null 2>&1; then
        RAW_VERSION=$(runuser -u "$CHECK_USER" -- "$NAVI_BIN" -v 2>/dev/null || true)
    else
        RAW_VERSION=$(su -s /bin/sh "$CHECK_USER" -c '/usr/local/bin/navidrome -v' 2>/dev/null || true)
    fi

    CURRENT_VERSION=$(printf '%s\n' "$RAW_VERSION" | awk '{print $1}' | sed 's/^v//' || true)
    if [ "$CURRENT_VERSION" = "$LATEST_VERSION" ]; then
        echo "当前已是最新版本 v${CURRENT_VERSION}，无需安装或更新，脚本退出。"
        exit 0
    else
        echo "发现新版本: v${CURRENT_VERSION:-unknown} -> v${LATEST_VERSION}，准备更新..."
        IS_UPDATE=1
    fi
else
    echo "未检测到 Navidrome，准备全新安装 v${LATEST_VERSION}..."
fi

# 4. 在临时目录中下载、校验 SHA256 并解压二进制文件
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

BASE_URL="https://github.com/navidrome/navidrome/releases/download/v${LATEST_VERSION}"
FILENAME="navidrome_${LATEST_VERSION}_linux_${NAVI_ARCH}.tar.gz"
DOWNLOAD_URL="${BASE_URL}/${FILENAME}"

echo "开始下载: $FILENAME"
if ! curl -fL --connect-timeout 15 --retry 3 -o "${TMP_DIR}/${FILENAME}" "$DOWNLOAD_URL"; then
    echo "错误: 下载失败，请检查网络或链接: $DOWNLOAD_URL"
    exit 1
fi

echo "正在下载 SHA256 校验文件..."
CHECKSUM_DOWNLOADED=0
for cs_name in "navidrome_checksums.txt" "checksums.txt" "navidrome_${LATEST_VERSION}_checksums.txt"; do
    if curl -fsSL --connect-timeout 15 --retry 2 -o "${TMP_DIR}/checksums.txt" "${BASE_URL}/${cs_name}"; then
        CHECKSUM_DOWNLOADED=1
        echo "已获取校验文件: ${cs_name}"
        break
    fi
done

if [ "$CHECKSUM_DOWNLOADED" -ne 1 ]; then
    echo "错误: 无法获取 Release 校验文件，为确保安全已中止安装。"
    exit 1
fi

EXPECTED_SHA256=$(awk -v f="$FILENAME" '$2 == f || $2 == ("*" f) || $2 == ("./" f) {print $1; exit}' "${TMP_DIR}/checksums.txt")
if [[ ! "$EXPECTED_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "错误: 校验文件中未找到合法的 $FILENAME SHA256 记录，已中止安装。"
    exit 1
fi

echo "正在校验文件完整性 (SHA256)..."
if ! printf '%s  %s\n' "$EXPECTED_SHA256" "${TMP_DIR}/${FILENAME}" | sha256sum -c -; then
    echo "错误: SHA256 校验失败，文件可能已损坏或被篡改，已中止安装。"
    exit 1
fi

echo "正在解压二进制文件..."
tar --no-same-owner --no-same-permissions -xzf "${TMP_DIR}/${FILENAME}" -C "$TMP_DIR" navidrome

# 5. 进入安装/配置模式

# 5.1 创建系统组和系统用户 (如果不存在)
if ! getent group navidrome >/dev/null 2>&1; then
    echo "正在创建系统组 navidrome..."
    groupadd -r navidrome
fi

if ! id -u navidrome >/dev/null 2>&1; then
    echo "正在创建系统用户 navidrome..."
    NOLOGIN_SHELL=$(command -v nologin || echo "/bin/false")
    useradd -r -g navidrome -d "$NAVI_DATA_DIR" -M -s "$NOLOGIN_SHELL" navidrome
else
    echo "系统用户 navidrome 已存在，跳过创建。"
fi

# 5.2 如为更新，先停止旧服务再替换二进制文件
if [ "$IS_UPDATE" -eq 1 ]; then
    echo "正在停止旧版 Navidrome 服务..."
    systemctl stop navidrome 2>/dev/null || true
fi

echo "正在安装二进制文件到 ${NAVI_BIN}..."
install -m 755 -o root -g root "${TMP_DIR}/navidrome" "$NAVI_BIN"

# 5.3 创建数据目录并收紧权限 (仅 navidrome 自身可访问)
echo "正在检查数据目录 ${NAVI_DATA_DIR}..."
install -d -m 700 -o navidrome -g navidrome "$NAVI_DATA_DIR"

# 5.4 创建/加固配置目录及配置文件 (root 可写，navidrome 只读，保留已有内容)
echo "正在检查配置文件..."
install -d -m 750 -o root -g navidrome "$NAVI_CONF_DIR"
if [ ! -f "$NAVI_CONF_FILE" ]; then
    echo "正在创建基础配置文件..."
    install -m 640 -o root -g navidrome /dev/null "$NAVI_CONF_FILE"
else
    echo "配置文件 ${NAVI_CONF_FILE} 已存在，保留内容并收紧属主与权限 (640 root:navidrome)..."
    chown root:navidrome "$NAVI_CONF_FILE"
    chmod 640 "$NAVI_CONF_FILE"
fi

# 5.5 写入加固版 systemd 服务文件 (防覆盖机制)
echo "正在检查 systemd 服务文件..."
if [ ! -f "$NAVI_UNIT_FILE" ]; then
    echo "正在创建 systemd 服务文件..."
    cat << 'EOF' > "$NAVI_UNIT_FILE"
[Unit]
Description=Navidrome Music Server and Streamer compatible with Subsonic/Airsonic
After=remote-fs.target network.target
AssertPathExists=/var/lib/navidrome

[Install]
WantedBy=multi-user.target

[Service]
User=navidrome
Group=navidrome
Type=simple
ExecStart=/usr/local/bin/navidrome --configfile "/etc/navidrome/navidrome.toml"
WorkingDirectory=/var/lib/navidrome
TimeoutStopSec=20
KillMode=process
Restart=on-failure
UMask=0077

# 文件系统隔离
# 若在 navidrome.toml 中指定了外部 CacheFolder 或 Backup.Path，需一并加入 ReadWritePaths
ProtectSystem=strict
ReadWritePaths=/var/lib/navidrome
# 若音乐库位于 /home 下，请将下行改为 ProtectHome=read-only
ProtectHome=yes
PrivateTmp=yes
# 若需使用本地声卡 Jukebox 功能，请注释下行
PrivateDevices=yes
DevicePolicy=closed

# 权限与内核隔离
NoNewPrivileges=yes
CapabilityBoundingSet=
RestrictSUIDSGID=yes
# 若通过附加组访问音乐目录或处于受限容器中，出现权限错误可改为 no
PrivateUsers=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectKernelLogs=yes
ProtectClock=yes
ProtectHostname=yes
# ProtectProc 与 ProcSubset 需要 systemd 247+
ProtectProc=invisible
ProcSubset=pid
LockPersonality=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @resources
# 若个别自编译 FFmpeg 转码异常，可注释下行排查
MemoryDenyWriteExecute=yes

# 如需通过环境变量覆盖配置，可取消注释以下示例：
#Environment=ND_BASEURL="/navidrome"
EOF
    chown root:root "$NAVI_UNIT_FILE"
    chmod 644 "$NAVI_UNIT_FILE"
else
    chmod 644 "$NAVI_UNIT_FILE"
    echo "服务文件 ${NAVI_UNIT_FILE} 已存在，跳过覆盖（如需启用新版沙箱规则，请手动更新或删除旧 unit 后重跑）。"
fi

# 6. 重载 systemd 并启动服务
echo "重载 systemd 守护进程..."
systemctl daemon-reload

if [ "$IS_UPDATE" -eq 1 ]; then
    echo "正在重启 Navidrome 服务以应用更新..."
    systemctl restart navidrome
else
    echo "正在设置 Navidrome 开机自启并立即启动服务..."
    systemctl enable --now navidrome
fi

echo "====================================================="
echo " Navidrome v${LATEST_VERSION} 安装/更新完毕！"
echo " 查看运行状态: systemctl status navidrome"
echo " 查看安全评分: systemd-analyze security navidrome.service"
echo "====================================================="
