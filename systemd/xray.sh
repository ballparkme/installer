#!/bin/bash

set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、参数解析与自动清理
# ==========================================
REPO="XTLS/Xray-core"
BIN_PATH="/usr/local/bin/xray"
CONF_DIR="/usr/local/etc/xray"
ASSET_DIR="/usr/local/share/xray"
LOG_DIR="/var/log/xray"
SERVICE_FILE="/etc/systemd/system/xray.service"
LOCK_FILE="/run/xray-core-manager.lock"

# 可选环境变量：
#   GH_PROXY              - 仅允许 https:// 开头的 GitHub 反代前缀
#   GITHUB_TOKEN          - 兜底调用 API 时使用
#   XRAY_VERSION          - 手动锁定/回滚版本（如 v26.11.9），跳过版本探测与防降级
#   XRAY_ENABLE_NET_ADMIN - 设为 1 时额外授予 CAP_NET_ADMIN 与 /dev/net/tun（仅 TPROXY/TUN 需要）
GH_PROXY="${GH_PROXY:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
XRAY_VERSION="${XRAY_VERSION:-}"
XRAY_ENABLE_NET_ADMIN="${XRAY_ENABLE_NET_ADMIN:-0}"

MANUAL_RESTART=0
HARDEN_ONLY=0

for arg in "$@"; do
    case "$arg" in
        --manually-restart-later|--no-restart)
            MANUAL_RESTART=1
            ;;
        --harden)
            HARDEN_ONLY=1
            ;;
        *)
            echo "❌ 未知参数: $arg（支持: --manually-restart-later, --no-restart, --harden）"
            exit 1
            ;;
    esac
done

if [ -n "$GH_PROXY" ]; then
    if [[ ! "$GH_PROXY" =~ ^https://[^[:space:]]+$ ]]; then
        echo "❌ 错误: GH_PROXY 必须以 https:// 开头且不能包含空白字符。"
        exit 1
    fi
    if [[ "$GH_PROXY" != */ ]]; then
        GH_PROXY="${GH_PROXY}/"
    fi
    echo "⚠️ 提示: 已启用 GH_PROXY，压缩包与校验文件均经由该反代拉取，请确保其完全可信。"
fi

CURL_BASE=(--proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 10)

TMP_DIR=""
STAGING_BIN=""
cleanup() {
    cd / 2>/dev/null || true
    if [ -n "${STAGING_BIN:-}" ] && [ -e "$STAGING_BIN" ]; then
        rm -f "$STAGING_BIN"
    fi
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
# 2. 公共函数：用户权限、systemd 沙盒与降权预检
# ==========================================
setup_user_and_perms() {
    local nologin_bin
    nologin_bin=$(command -v nologin || echo "/usr/sbin/nologin")

    if ! getent group xray >/dev/null 2>&1; then
        groupadd --system xray
    fi
    if ! getent passwd xray >/dev/null 2>&1; then
        useradd --system --gid xray --no-create-home --shell "$nologin_bin" xray
    fi

    mkdir -p "$CONF_DIR" "$ASSET_DIR" "$LOG_DIR"

    # 配置与 geodata 目录均对 xray 只读，仅日志目录可写
    chown root:xray "$CONF_DIR" "$ASSET_DIR"
    chmod 0750 "$CONF_DIR" "$ASSET_DIR"

    chown -R xray:xray "$LOG_DIR"
    chmod 0700 "$LOG_DIR"

    if [ ! -f "$CONF_DIR/config.json" ]; then
        install -m 0640 -o root -g xray /dev/null "$CONF_DIR/config.json"
        echo '{}' > "$CONF_DIR/config.json"
    else
        chown root:xray "$CONF_DIR/config.json"
        chmod 0640 "$CONF_DIR/config.json"
    fi

    find "$ASSET_DIR" -maxdepth 1 -type f -name '*.dat' \
        -exec chown root:xray {} + \
        -exec chmod 0640 {} +
}

write_service_file() {
    local force_write="${1:-0}"

    if [ -f "$SERVICE_FILE" ] && [ "$force_write" -ne 1 ]; then
        return 0
    fi

    if [ -f "$SERVICE_FILE" ]; then
        local backup_file="${SERVICE_FILE}.bak.$(date '+%Y%m%d%H%M%S')"
        cp -a "$SERVICE_FILE" "$backup_file"
        echo "📦 已备份原有服务文件至: $backup_file"
    fi

    local cap_list device_rules
    if [ "$XRAY_ENABLE_NET_ADMIN" = "1" ]; then
        cap_list="CAP_NET_BIND_SERVICE CAP_NET_ADMIN"
        device_rules=$'PrivateDevices=false\nDevicePolicy=closed\nDeviceAllow=/dev/net/tun rw'
    else
        cap_list="CAP_NET_BIND_SERVICE"
        device_rules="PrivateDevices=true"
    fi

    cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
User=xray
Group=xray
UMask=0077
Environment=XRAY_LOCATION_ASSET=$ASSET_DIR

# 最小权限能力
CapabilityBoundingSet=$cap_list
AmbientCapabilities=$cap_list
NoNewPrivileges=true

# 文件系统与内核沙盒隔离
ProtectSystem=strict
ReadWritePaths=$LOG_DIR
ProtectHome=true
PrivateTmp=true
$device_rules
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
ProtectProc=invisible

# 系统调用与内存加固
RestrictNamespaces=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
MemoryDenyWriteExecute=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM

ExecStart=$BIN_PATH run -config $CONF_DIR/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$SERVICE_FILE"
}

run_config_test_unprivileged() {
    local xray_bin="$1"
    local test_user test_group primary_group

    test_user=$(systemctl show -p User --value xray.service 2>/dev/null || true)
    test_group=$(systemctl show -p Group --value xray.service 2>/dev/null || true)

    if [ -z "$test_user" ] || [ "$test_user" = "root" ]; then
        if getent passwd xray >/dev/null 2>&1; then
            test_user="xray"
            test_group="xray"
        else
            echo "⚠️ 警告: 未检测到非 root 运行用户，为防止以 root 执行未安装二进制，已跳过预检。建议先运行 --harden 迁移至 xray 用户。"
            return 0
        fi
    fi

    if ! getent passwd "$test_user" >/dev/null 2>&1; then
        echo "❌ 错误: 服务配置的用户 '$test_user' 不存在，无法执行降权预检。"
        return 1
    fi

    primary_group=$(id -gn "$test_user")
    if [ -z "$test_group" ]; then
        test_group="$primary_group"
    fi

    # 仅将临时目录与待测二进制授权给目标用户组只读/执行
    if [ -n "${TMP_DIR:-}" ] && [[ "$xray_bin" == "$TMP_DIR/"* ]]; then
        chown "root:${test_group}" "$TMP_DIR" "$xray_bin"
        chmod 0750 "$TMP_DIR" "$xray_bin"
    fi

    if command -v runuser >/dev/null 2>&1; then
        if [ "$test_group" != "$primary_group" ]; then
            runuser -u "$test_user" -g "$test_group" -- env XRAY_LOCATION_ASSET="$ASSET_DIR" "$xray_bin" run -test -config "$CONF_DIR/config.json"
        else
            # 不指定 -g 时保留用户的全部附加组（如 ssl-cert）
            runuser -u "$test_user" -- env XRAY_LOCATION_ASSET="$ASSET_DIR" "$xray_bin" run -test -config "$CONF_DIR/config.json"
        fi
    else
        local q_asset q_bin q_conf
        printf -v q_asset '%q' "$ASSET_DIR"
        printf -v q_bin '%q' "$xray_bin"
        printf -v q_conf '%q' "$CONF_DIR/config.json"
        su -s /bin/sh "$test_user" -c "XRAY_LOCATION_ASSET=$q_asset $q_bin run -test -config $q_conf"
    fi
}

# 已有安装直接执行 --harden 时：仅校准权限与重写沙盒服务文件
if [ "$HARDEN_ONLY" -eq 1 ] && [ -x "$BIN_PATH" ]; then
    echo "🔒 正在为现有 Xray 环境应用最小权限与 systemd 沙盒加固..."
    setup_user_and_perms
    chown root:root "$BIN_PATH"
    chmod 0755 "$BIN_PATH"
    write_service_file 1
    systemctl daemon-reload

    if [ -f "$CONF_DIR/config.json" ]; then
        echo "🧪 正在以 xray 用户身份验证配置与文件读取权限..."
        if ! test_output=$(run_config_test_unprivileged "$BIN_PATH" 2>&1); then
            echo "❌ 警告: 降权预检未通过（常见原因：TLS 私钥或外部路径对 xray 不可读），请检查后手动重启服务："
            echo "$test_output"
            exit 1
        fi
        echo "✅ 降权配置预检通过。"
    fi

    if [ "$MANUAL_RESTART" -eq 1 ]; then
        echo "⏭️ 已启用 --manually-restart-later，请稍后手动执行 systemctl restart xray。"
    elif systemctl is-active --quiet xray.service; then
        echo "🔄 正在重启 xray.service 使新沙盒配置生效..."
        systemctl restart xray.service
        echo "🎉 加固完成，当前状态: $(systemctl is-active xray.service)"
    else
        echo "🎉 加固完成（xray.service 当前未运行）。"
    fi
    exit 0
fi

# ==========================================
# 3. 无 API 限流获取并校验最新版本号
# ==========================================
get_latest_tag() {
    if [ -n "$XRAY_VERSION" ]; then
        echo "$XRAY_VERSION"
        return 0
    fi

    local location tag=""

    # 首选：HEAD 302 重定向提取 tag
    location=$(curl -fsSI "${CURL_BASE[@]}" --max-time 30 \
        -A "xray-core-manager/1.1" \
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
            "${CURL_BASE[@]}" --max-time 30 \
            -A "xray-core-manager/1.1" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    # 兜底 2：调用 GitHub API（支持 GITHUB_TOKEN）
    if [ -z "$tag" ]; then
        local api_headers=(-A "xray-core-manager/1.1")
        if [ -n "$GITHUB_TOKEN" ]; then
            api_headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
        fi
        tag=$(curl -fsSL "${CURL_BASE[@]}" --max-time 30 \
            "${api_headers[@]}" \
            "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
            | awk 'NR==1 {print}' || true)
    fi

    echo "$tag"
}

echo "[$(date '+%F %T')] ☁️ 正在检查 Xray-core 最新版本..."
LATEST_TAG=$(get_latest_tag)

if [[ ! "$LATEST_TAG" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]]; then
    echo "❌ 错误: 获取到无效的版本号 '${LATEST_TAG:-空}'，请检查网络或设置 GH_PROXY / XRAY_VERSION。"
    exit 1
fi

IS_NEW_INSTALL=0
if [ ! -x "$BIN_PATH" ]; then
    echo "🔍 未检测到 Xray，准备全新安装 ($LATEST_TAG)..."
    IS_NEW_INSTALL=1
else
    LOCAL_VERSION=$("$BIN_PATH" version 2>/dev/null | awk 'NR==1 {print $2}' || true)
    LOCAL_VER="${LOCAL_VERSION#v}"
    LATEST_VER="${LATEST_TAG#v}"

    if [ -n "$LOCAL_VER" ] && [ "$LOCAL_VER" = "$LATEST_VER" ]; then
        echo "✅ Xray 已是最新版本 ($LOCAL_VERSION)，无需更新。"
        exit 0
    fi

    # 自动更新模式下禁止静默降级
    if [ -z "$XRAY_VERSION" ] && [ -n "$LOCAL_VER" ]; then
        HIGHEST_VER=$(printf '%s\n%s\n' "$LOCAL_VER" "$LATEST_VER" | sort -V | tail -n1)
        if [ "$HIGHEST_VER" != "$LATEST_VER" ]; then
            echo "❌ 错误: 远端版本 ($LATEST_TAG) 低于本地版本 ($LOCAL_VERSION)，已中止以防降级。如需强制回滚，请设置 XRAY_VERSION=$LATEST_TAG。"
            exit 1
        fi
    fi

    echo "🔄 检测到版本升级: ${LOCAL_VERSION:-未知} -> $LATEST_TAG"
fi

# ==========================================
# 4. 匹配架构、下载压缩包与 SHA2-256 校验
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
curl -fsSL "${CURL_BASE[@]}" --max-time 30 -o "$DGST_FILE" "$BASE_URL/$DGST_FILE"

echo "🚀 正在下载安装包: $ZIP_FILE ..."
if [ -t 1 ]; then
    curl -fL# "${CURL_BASE[@]}" --max-time 300 -o "$ZIP_FILE" "$BASE_URL/$ZIP_FILE"
else
    curl -fsSL "${CURL_BASE[@]}" --max-time 300 -o "$ZIP_FILE" "$BASE_URL/$ZIP_FILE"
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

# 仅解压需要的文件
unzip -q -o "$ZIP_FILE" xray
if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    unzip -q -o "$ZIP_FILE" geoip.dat geosite.dat 2>/dev/null || true
fi
chmod 0755 "$TMP_DIR/xray"

# ==========================================
# 5. 升级前以非 root 身份预检现有配置
# ==========================================
if [ "$IS_NEW_INSTALL" -eq 0 ] && [ -f "$CONF_DIR/config.json" ]; then
    echo "🧪 正在以服务运行用户降权预检现有配置文件..."
    if ! test_output=$(run_config_test_unprivileged "$TMP_DIR/xray" 2>&1); then
        echo "❌ 错误: 现有 $CONF_DIR/config.json 无法通过新版本 ($LATEST_TAG) 降权校验，已中止升级以防断网！"
        echo "$test_output"
        exit 1
    fi
    echo "✅ 配置文件兼容性与权限校验通过。"
fi

# ==========================================
# 6. 安装/原子替换二进制与初始化沙盒环境
# ==========================================
install_binary_atomically() {
    STAGING_BIN="${BIN_PATH}.new.$$"
    install -m 0755 -o root -g root "$TMP_DIR/xray" "$STAGING_BIN"
    mv -f "$STAGING_BIN" "$BIN_PATH"
    STAGING_BIN=""
}

if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    echo "⚙️ 正在初始化 xray 系统用户、最小权限目录与加固版 systemd 服务..."
    setup_user_and_perms

    # 仅当目标 geodata 不存在时才释放内置版本（对 xray 只读）
    for dat in geoip.dat geosite.dat; do
        if [ -f "$TMP_DIR/$dat" ] && [ ! -f "$ASSET_DIR/$dat" ]; then
            install -m 0640 -o root -g xray "$TMP_DIR/$dat" "$ASSET_DIR/$dat"
        fi
    done

    write_service_file 0
    install_binary_atomically

    systemctl daemon-reload
    systemctl enable xray.service >/dev/null 2>&1
    echo "🎉 Xray ($LATEST_TAG) 全新安装完成！请编辑 $CONF_DIR/config.json 后执行 systemctl start xray。"
else
    install_binary_atomically
    echo "✅ 二进制已原子更新至 $LATEST_TAG。"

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
