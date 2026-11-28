#!/bin/bash

set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、防并发锁与自动清理
# ==========================================
REPO="XTLS/Xray-core"
BIN_PATH="/usr/local/bin/xray"
CONF_DIR="/usr/local/etc/xray"
ASSET_DIR="/usr/local/share/xray"
LOG_DIR="/var/log/xray"
SERVICE_FILE="/etc/systemd/system/xray.service"
LOCK_FILE="/run/xray-core-manager.lock"

# 可选环境变量：
#   GH_PROXY      - GitHub 反代前缀，例如 https://gh-proxy.com/
#   GITHUB_TOKEN  - 兜底调用 API 时使用
#   XRAY_VERSION  - 手动锁定版本（如 v26.11.9），跳过版本探测
GH_PROXY="${GH_PROXY:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
XRAY_VERSION="${XRAY_VERSION:-}"
MANUAL_RESTART=0

for arg in "$@"; do
    case "$arg" in
        --manually-restart-later|--no-restart)
            MANUAL_RESTART=1
            ;;
        *)
            echo "❌ 未知参数: $arg（仅支持 --manually-restart-later）"
            exit 1
            ;;
    esac
done

if [ -n "$GH_PROXY" ] && [[ "$GH_PROXY" != */ ]]; then
    GH_PROXY="${GH_PROXY}/"
fi

TMP_DIR=""
cleanup() {
    cd / 2>/dev/null || true
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT INT TERM HUP

# ==========================================
# 1. 权限、防重入与基础依赖检查
# ==========================================
if [ "$EUID" -ne 0 ]; then
    echo "❌ 错误: 此脚本需要 root 权限，请使用 sudo -E $0"
    exit 1
fi

for cmd in curl unzip sha256sum systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ 错误: 缺少必要命令 '$cmd'，请先安装。"
        exit 1
    fi
done

if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "⚠️ 另一个 Xray 核心更新任务正在运行，本次跳过。"
        exit 0
    fi
fi

# ==========================================
# 2. 无 API 限流获取最新版本号
# ==========================================
get_latest_tag() {
    if [ -n "$XRAY_VERSION" ]; then
        echo "$XRAY_VERSION"
        return 0
    fi

    local location tag=""

    # 首选：HEAD 302 重定向提取 tag，不消耗 GitHub API 配额
    location=$(curl -fsSI --retry 3 --retry-delay 2 --connect-timeout 10 \
        -A "xray-core-manager/1.0" \
        "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null \
        | awk 'tolower($1) == "location:" {loc=$2} END {print loc}' | tr -d '\r\n' || true)

    if [[ "$location" == *"/tag/"* ]]; then
        tag="${location##*/tag/}"
        tag="${tag%%\?*}"
    fi

    # 兜底 1：跟随重定向读取最终 URL
    if [ -z "$tag" ]; then
        local effective_url
        effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            --retry 2 --retry-delay 2 --connect-timeout 10 \
            -A "xray-core-manager/1.0" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    # 兜底 2：调用 GitHub API（支持 GITHUB_TOKEN）
    if [ -z "$tag" ]; then
        local api_headers=(-A "xray-core-manager/1.0")
        if [ -n "$GITHUB_TOKEN" ]; then
            api_headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
        fi
        tag=$(curl -fsSL --retry 2 --connect-timeout 10 \
            "${api_headers[@]}" \
            "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
            | awk 'NR==1 {print}' || true)
    fi

    echo "$tag"
}

echo "[$(date '+%F %T')] ☁️ 正在检查 Xray-core 最新版本..."
LATEST_TAG=$(get_latest_tag)

if [ -z "$LATEST_TAG" ] || [ "$LATEST_TAG" = "null" ]; then
    echo "❌ 错误: 无法获取 Xray 最新版本号，请检查网络或设置 GH_PROXY / XRAY_VERSION。"
    exit 1
fi

IS_NEW_INSTALL=0
if [ ! -x "$BIN_PATH" ]; then
    echo "🔍 未检测到 Xray，准备全新安装 ($LATEST_TAG)..."
    IS_NEW_INSTALL=1
else
    LOCAL_VERSION=$("$BIN_PATH" version 2>/dev/null | awk 'NR==1 {print $2}' || true)
    if [ -n "$LOCAL_VERSION" ] && [ "${LOCAL_VERSION#v}" = "${LATEST_TAG#v}" ]; then
        echo "✅ Xray 已是最新版本 ($LOCAL_VERSION)，无需更新。"
        exit 0
    fi
    echo "🔄 检测到版本升级: ${LOCAL_VERSION:-未知} -> $LATEST_TAG"
fi

# ==========================================
# 3. 匹配架构、下载压缩包与 SHA2-256 校验
# ==========================================
ARCH=$(uname -m)
case "$ARCH" in
    x86_64|amd64)   XRAY_ARCH="64" ;;
    i386|i686)      XRAY_ARCH="32" ;;
    aarch64|arm64)  XRAY_ARCH="arm64-v8a" ;;
    armv7*|armv8l)  XRAY_ARCH="arm32-v7a" ;;
    riscv64)        XRAY_ARCH="riscv64" ;;
    *)
        echo "❌ 错误: 不支持的系统架构 ($ARCH)。"
        exit 1
        ;;
esac

ZIP_FILE="Xray-linux-${XRAY_ARCH}.zip"
DGST_FILE="${ZIP_FILE}.dgst"
BASE_URL="${GH_PROXY}https://github.com/$REPO/releases/download/$LATEST_TAG"

TMP_DIR=$(mktemp -d)
cd "$TMP_DIR"

echo "📥 正在下载校验文件: $DGST_FILE ..."
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$DGST_FILE" "$BASE_URL/$DGST_FILE"

echo "🚀 正在下载安装包: $ZIP_FILE ..."
if [ -t 1 ]; then
    curl -fL# --retry 3 --retry-delay 2 --connect-timeout 15 -o "$ZIP_FILE" "$BASE_URL/$ZIP_FILE"
else
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$ZIP_FILE" "$BASE_URL/$ZIP_FILE"
fi

EXPECTED_SHA=$(awk -F'=' '
    /^[[:space:]]*SHA2-256[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print tolower($2); exit}
    /^[[:space:]]*SHA256[[:space:]]*=/   {gsub(/[[:space:]]/, "", $2); print tolower($2); exit}
' "$DGST_FILE")

if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ 错误: 无法从 $DGST_FILE 解析有效的 SHA2-256 校验值。"
    exit 1
fi

ACTUAL_SHA=$(sha256sum "$ZIP_FILE" | awk '{print tolower($1)}')
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    echo "❌ 错误: SHA2-256 校验不匹配！"
    echo "   期望: $EXPECTED_SHA"
    echo "   实际: $ACTUAL_SHA"
    exit 1
fi
echo "✅ SHA2-256 校验通过。"

unzip -q -o "$ZIP_FILE"
chmod 0755 "$TMP_DIR/xray"

# ==========================================
# 4. 升级前使用新内核预检现有配置（防不兼容断网）
# ==========================================
if [ "$IS_NEW_INSTALL" -eq 0 ] && [ -f "$CONF_DIR/config.json" ]; then
    echo "🧪 正在使用新版本 Xray 预检现有配置文件..."
    if ! XRAY_LOCATION_ASSET="$ASSET_DIR" "$TMP_DIR/xray" run -test -config "$CONF_DIR/config.json" >/dev/null 2>&1; then
        echo "❌ 错误: 现有 $CONF_DIR/config.json 无法通过新版本 ($LATEST_TAG) 校验，已中止升级以防断网！"
        XRAY_LOCATION_ASSET="$ASSET_DIR" "$TMP_DIR/xray" run -test -config "$CONF_DIR/config.json" || true
        exit 1
    fi
    echo "✅ 配置文件兼容性校验通过。"
fi

# ==========================================
# 5. 安装二进制与初始化运行环境
# ==========================================
if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    echo "⚙️ 正在初始化 xray 系统用户、目录权限与 systemd 服务..."
    NOLOGIN_BIN=$(command -v nologin || echo "/usr/sbin/nologin")
    if ! getent passwd xray >/dev/null 2>&1; then
        useradd --system --user-group --no-create-home --shell "$NOLOGIN_BIN" xray
    fi

    mkdir -p "$CONF_DIR" "$ASSET_DIR" "$LOG_DIR"
    chown root:xray "$CONF_DIR"
    chmod 0750 "$CONF_DIR"
    chown xray:xray "$ASSET_DIR" "$LOG_DIR"
    chmod 0755 "$ASSET_DIR"
    chmod 0700 "$LOG_DIR"

    if [ ! -f "$CONF_DIR/config.json" ]; then
        echo '{}' > "$CONF_DIR/config.json"
        chown root:xray "$CONF_DIR/config.json"
        chmod 0640 "$CONF_DIR/config.json"
    fi

    # 仅当目标 geodata 不存在时才释放内置版本
    for dat in geoip.dat geosite.dat; do
        if [ -f "$TMP_DIR/$dat" ] && [ ! -f "$ASSET_DIR/$dat" ]; then
            install -m 0644 -o xray -g xray "$TMP_DIR/$dat" "$ASSET_DIR/$dat"
        fi
    done

    if [ ! -f "$SERVICE_FILE" ]; then
        cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target

[Service]
User=xray
Group=xray
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=$BIN_PATH run -config $CONF_DIR/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "$SERVICE_FILE"
    fi

    install -m 0755 -o root -g root "$TMP_DIR/xray" "$BIN_PATH"
    systemctl daemon-reload
    systemctl enable xray.service >/dev/null 2>&1
    echo "🎉 Xray ($LATEST_TAG) 全新安装完成！请编辑 $CONF_DIR/config.json 后执行 systemctl start xray。"
else
    # 原子替换二进制文件（不破坏已有的 systemd 配置与 drop-in）
    install -m 0755 -o root -g root "$TMP_DIR/xray" "$BIN_PATH"
    echo "✅ 二进制已更新至 $LATEST_TAG。"

    if [ "$MANUAL_RESTART" -eq 1 ]; then
        echo "⏭️ 已启用 --manually-restart-later，跳过重启，请稍后手动执行 systemctl restart xray。"
    elif systemctl is-active --quiet xray.service; then
        echo "🔄 正在重启 xray.service..."
        systemctl restart xray.service
        echo "🎉 Xray 已平滑更新并重启完成，当前状态: $(systemctl is-active xray.service)"
    else
        echo "ℹ️ xray.service 当前未运行，已仅完成二进制更新。"
    fi
fi
