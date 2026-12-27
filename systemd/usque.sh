#!/bin/bash

# 遇到错误立即退出、未定义变量报错、管道错误传递
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、防并发锁与自动清理
# ==========================================
REPO="Diniboy1123/usque"
INSTALL_DIR="/usr/local/bin"
CONF_DIR="/usr/local/etc/usque"
BIN_NAME="usque"
SERVICE_FILE="/etc/systemd/system/usque.service"
ROUTER_SVC_FILE="/etc/systemd/system/usque-router.service"
ROUTER_BIN="/usr/local/bin/usque-router.sh"
LOCK_FILE="/run/usque-manager.lock"

# 可选环境变量（用于反代加速、API 兜底或锁定版本）：
#   GH_PROXY      例如 https://gh-proxy.com/
#   GITHUB_TOKEN  仅在 302 解析全部失败回落 API 时使用
#   USQUE_VERSION 手动指定版本（如 v4.2.0），直接跳过版本探测
GH_PROXY="${GH_PROXY:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
USQUE_VERSION="${USQUE_VERSION:-}"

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
# 1. 权限、防重入锁与按需依赖检查
# ==========================================
if [ "$EUID" -ne 0 ]; then
    echo "❌ 错误: 此脚本需要管理员权限。"
    echo "💡 请使用: sudo -E $0"
    exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
    echo "❌ 错误: 未检测到 systemd，此脚本仅适用于 systemd 系统。"
    exit 1
fi

if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "⚠️ 另一个 usque 安装或更新任务正在运行，本次跳过。"
        exit 0
    fi
fi

# 仅在缺失必要命令时尝试自动安装，避免 crontab 每天触发包管理器更新
ensure_deps() {
    local missing=()
    for cmd in curl unzip sha256sum ip ss; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [ "${#missing[@]}" -eq 0 ]; then
        return 0
    fi

    echo "📦 检测到缺少依赖命令 (${missing[*]})，尝试自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl unzip iproute2 coreutils >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q curl unzip iproute coreutils >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q curl unzip iproute coreutils >/dev/null
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed curl unzip iproute2 coreutils >/dev/null
    else
        echo "❌ 错误: 请手动安装缺少的命令: ${missing[*]}"
        exit 1
    fi
}
ensure_deps

# ==========================================
# 2. 无 API 限流版本获取与状态判定
# ==========================================
get_latest_tag() {
    # 方式 1：手动指定版本
    if [ -n "$USQUE_VERSION" ]; then
        echo "$USQUE_VERSION"
        return 0
    fi

    local location tag=""

    # 方式 2（首选）：HEAD 请求读取 302 Location，不消耗 GitHub API 配额
    location=$(curl -fsSI --retry 3 --retry-delay 2 --connect-timeout 10 \
        -A "usque-installer/2.0" \
        "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null \
        | awk 'tolower($1) == "location:" {loc=$2} END {print loc}' | tr -d '\r\n' || true)

    if [[ "$location" == *"/tag/"* ]]; then
        tag="${location##*/tag/}"
        tag="${tag%%\?*}"
    fi

    # 方式 3（兜底）：反代不返 302 时跟随重定向取最终 URL
    if [ -z "$tag" ]; then
        local effective_url
        effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            --retry 2 --retry-delay 2 --connect-timeout 10 \
            -A "usque-installer/2.0" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    # 方式 4（最后兜底）：调用 API，支持 GITHUB_TOKEN
    if [ -z "$tag" ]; then
        local api_headers=(-A "usque-installer/2.0")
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

echo "[$(date '+%F %T')] ☁️ 正在获取 usque 云端最新版本信息..."
LATEST_TAG=$(get_latest_tag)

if [ -z "$LATEST_TAG" ] || [ "$LATEST_TAG" = "null" ]; then
    echo "❌ 错误: 无法获取云端版本号，请检查网络或配置 GH_PROXY / USQUE_VERSION。"
    exit 1
fi

IS_NEW_INSTALL=0
IS_UPGRADE=0

if [ ! -x "$INSTALL_DIR/$BIN_NAME" ]; then
    echo "🔍 未检测到现有安装，准备全新部署 ($LATEST_TAG)..."
    IS_NEW_INSTALL=1
else
    LOCAL_VERSION=$("$INSTALL_DIR/$BIN_NAME" version 2>&1 | awk '/usque version:/ {print $3; exit}' || true)
    if [ -n "$LOCAL_VERSION" ] && [ "${LOCAL_VERSION#v}" = "${LATEST_TAG#v}" ]; then
        echo "✅ 当前已安装最新版本 ($LOCAL_VERSION)，无需更新。"
        exit 0
    else
        echo "🔄 检测到版本升级: ${LOCAL_VERSION:-未知} -> $LATEST_TAG（自动静默更新）"
        IS_UPGRADE=1
    fi
fi

# ==========================================
# 3. 交互配置 (仅全新安装时触发)
# ==========================================
INSTALL_MODE=""
SVC_ARGS=""
ROUTE_MODE="none"

if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    if [ ! -t 0 ]; then
        echo "❌ 错误: 初次安装需要在交互式终端中运行，无法直接由 crontab 执行。"
        exit 1
    fi

    echo "=================================================="
    echo "请选择需要部署的运行模式："
    echo "  1) SOCKS 代理模式 (适用于 LXC 容器，或仅需本地代理服务的环境)"
    echo "  2) TUN 模式       (适用于 KVM / 物理机，原生全局/策略路由性能更好)"
    echo "=================================================="
    while true; do
        printf "👉 请输入对应数字 (1/2): "
        read -r MODE_CHOICE
        case "$MODE_CHOICE" in
            1) INSTALL_MODE="socks"; break ;;
            2) INSTALL_MODE="tun"; break ;;
            *) echo "❌ 无效输入，请输入 1 或 2。" ;;
        esac
    done

    if [ "$INSTALL_MODE" = "socks" ]; then
        echo "📦 已选择【SOCKS 代理模式】。"
        while true; do
            printf "👉 请输入 usque SOCKS 代理绑定的端口号 (1-65535): "
            read -r INPUT_PORT
            INPUT_PORT=$(echo "$INPUT_PORT" | tr -d '[:space:]')

            if [ -z "$INPUT_PORT" ]; then echo "❌ 不能为空！"; continue; fi
            if ! [[ "$INPUT_PORT" =~ ^[0-9]+$ ]]; then echo "❌ 必须是纯数字！"; continue; fi
            if [ "$INPUT_PORT" -lt 1 ] || [ "$INPUT_PORT" -gt 65535 ]; then echo "❌ 超出范围！"; continue; fi
            if ss -tuln | awk '{print $5}' | grep -qE ":${INPUT_PORT}$"; then echo "❌ 端口已被占用！"; continue; fi

            echo "✅ 端口 $INPUT_PORT 校验通过！"
            SVC_ARGS="-c $CONF_DIR/config.json socks -b 127.0.0.1 -p $INPUT_PORT --always-reconnect"
            break
        done
    else
        echo "🖥️ 已选择【TUN 模式】。"
        echo "=================================================="
        echo "请选择当前机器的网络环境："
        echo "  1) IPv4 + IPv6 (双栈)   - 保持正常路由"
        echo "  2) IPv6 Only (纯IPv6)   - 将缺失的 IPv4 默认路由强制指给 tun0"
        echo "  3) IPv4 Only (纯IPv4)   - 将缺失的 IPv6 默认路由强制指给 tun0"
        echo "=================================================="
        while true; do
            printf "👉 请输入对应数字 (1/2/3): "
            read -r NET_CHOICE
            case "$NET_CHOICE" in
                1) SVC_ARGS="-c $CONF_DIR/config.json nativetun"; ROUTE_MODE="none"; break ;;
                2) SVC_ARGS="-c $CONF_DIR/config.json nativetun -6"; ROUTE_MODE="v6only"; break ;;
                3) SVC_ARGS="-c $CONF_DIR/config.json nativetun"; ROUTE_MODE="v4only"; break ;;
                *) echo "❌ 无效输入，请输入 1、2 或 3。" ;;
            esac
        done
        echo "✅ 网络环境配置已记录。"
    fi
fi

# ==========================================
# 4. 下载与校验（先完成下载校验再停旧服务，防纯 IPv6 断网）
# ==========================================
if [ "$IS_NEW_INSTALL" -eq 1 ] || [ "$IS_UPGRADE" -eq 1 ]; then
    TMP_DIR=$(mktemp -d)
    cd "$TMP_DIR"

    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64 | amd64)    SEARCH_KW="amd64" ;;
        aarch64 | arm64)   SEARCH_KW="arm64" ;;
        armv7* | armv8l)   SEARCH_KW="armv7" ;;
        *)                 SEARCH_KW="$ARCH" ;;
    esac

    BASE_DL_URL="${GH_PROXY}https://github.com/$REPO/releases/download/$LATEST_TAG"

    echo "📥 正在下载校验文件 checksums.txt ..."
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 \
        -o "checksums.txt" "$BASE_DL_URL/checksums.txt"

    MATCHED_FILE=$(awk -v kw="$SEARCH_KW" '$2 ~ ("linux.*" kw ".*\\.zip$") {print $2; exit}' checksums.txt)
    if [ -z "$MATCHED_FILE" ]; then
        echo "❌ 错误: 未在 checksums.txt 中找到匹配架构 ($SEARCH_KW) 的 Linux 压缩包。"
        exit 1
    fi

    echo "🚀 正在下载: $MATCHED_FILE ..."
    if [ -t 1 ]; then
        curl -fL# --retry 3 --retry-delay 2 --connect-timeout 10 \
            -o "$MATCHED_FILE" "$BASE_DL_URL/$MATCHED_FILE"
    else
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 \
            -o "$MATCHED_FILE" "$BASE_DL_URL/$MATCHED_FILE"
    fi

    awk -v f="$MATCHED_FILE" '$2 == f {print; found=1} END {exit !found}' checksums.txt > my_checksum.txt
    sha256sum -c my_checksum.txt --status || { echo "❌ SHA256 校验失败，已中止安装。"; exit 1; }

    unzip -q -j -o "$MATCHED_FILE" "$BIN_NAME"
    chmod 0755 "$BIN_NAME"

    echo "⚙️ 正在停止旧服务以替换程序..."
    systemctl stop usque-router.service 2>/dev/null || true
    systemctl stop usque.service 2>/dev/null || true

    install -m 0755 "$BIN_NAME" "$INSTALL_DIR/$BIN_NAME"

    # ==========================================
    # 5. 初次安装时的配置生成与 systemd 服务注册
    # ==========================================
    if [ "$IS_NEW_INSTALL" -eq 1 ]; then
        MODPROBE_BIN=$(command -v modprobe || true)
        IP_BIN=$(command -v ip)

        # 仅在 TUN 模式下持久化并加载 TUN 内核模块
        if [ "$INSTALL_MODE" = "tun" ]; then
            echo "⚙️ 正在持久化并激活 TUN 模块..."
            mkdir -p /etc/modules-load.d
            echo "tun" > /etc/modules-load.d/tun.conf
            if [ -n "$MODPROBE_BIN" ]; then
                "$MODPROBE_BIN" tun 2>/dev/null || true
            fi
        fi

        if [ ! -f "$CONF_DIR/config.json" ]; then
            echo "⚙️ 正在生成新账号配置..."
            ./"$BIN_NAME" register -a >/dev/null
            mkdir -p "$CONF_DIR"
            mv "config.json" "$CONF_DIR/config.json"
            chmod 600 "$CONF_DIR/config.json"
        fi

        echo "⚙️ 正在写入 systemd 主服务配置..."
        EXEC_PRE_LINE=""
        if [ "$INSTALL_MODE" = "tun" ] && [ -n "$MODPROBE_BIN" ]; then
            EXEC_PRE_LINE="ExecStartPre=-$MODPROBE_BIN tun"
        fi

        cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Usque Tunnel Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
${EXEC_PRE_LINE}
ExecStart=$INSTALL_DIR/$BIN_NAME $SVC_ARGS
Restart=on-failure
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF

        # ==========================================
        # 6. 事件驱动型路由守护进程 (systemd)
        # ==========================================
        if [ "$INSTALL_MODE" = "tun" ] && [ "$ROUTE_MODE" != "none" ]; then
            echo "🛡️ 正在生成事件驱动型路由守护进程..."
            if [ "$ROUTE_MODE" = "v6only" ]; then
                IP_ROUTE_CMD="$IP_BIN -4 route"
            else
                IP_ROUTE_CMD="$IP_BIN -6 route"
            fi

            cat <<EOF > "$ROUTER_BIN"
#!/bin/bash
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

setup_route() {
    if $IP_BIN link show dev tun0 >/dev/null 2>&1; then
        $IP_ROUTE_CMD replace default dev tun0 metric 50 proto 42 2>/dev/null || true
    fi
}

while true; do
    if $IP_BIN link show dev tun0 >/dev/null 2>&1; then
        setup_route
        $IP_BIN monitor link dev tun0 2>/dev/null | while read -r _; do
            setup_route
        done
    fi
    sleep 2
done
EOF
            chmod 0755 "$ROUTER_BIN"

            cat <<EOF > "$ROUTER_SVC_FILE"
[Unit]
Description=Maintain default route via tun0 (Event-Driven)
After=network-online.target usque.service
PartOf=usque.service

[Service]
Type=simple
ExecStart=$ROUTER_BIN
ExecStopPost=-$IP_BIN -4 route del default dev tun0 metric 50 proto 42
ExecStopPost=-$IP_BIN -6 route del default dev tun0 metric 50 proto 42
Restart=on-failure
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
EOF
        fi

        systemctl daemon-reload
        systemctl enable usque.service >/dev/null 2>&1
        if [ -f "$ROUTER_SVC_FILE" ]; then
            systemctl enable usque-router.service >/dev/null 2>&1
        fi
    else
        systemctl daemon-reload
    fi

    # ==========================================
    # 7. 启动服务并检查状态
    # ==========================================
    echo "⚙️ 正在启动服务..."
    if ! systemctl start usque.service; then
        echo "❌ 启动 usque 主服务失败，请执行 journalctl -u usque -n 30 查看日志。"
        exit 1
    fi

    if [ -f "$ROUTER_SVC_FILE" ] && systemctl is-enabled --quiet usque-router.service 2>/dev/null; then
        if ! systemctl start usque-router.service; then
            echo "⚠️ 路由守护进程启动失败，但主程序已运行。"
        fi
    fi
fi

# ==========================================
# 8. 状态输出
# ==========================================
echo "--------------------------------------------------"
echo "🎉 执行完毕！(版本: $LATEST_TAG)"
echo "usque 状态: $(systemctl is-active usque.service 2>/dev/null || echo 'unknown')"
if [ -f "$ROUTER_SVC_FILE" ]; then
    echo "路由守护状态: $(systemctl is-active usque-router.service 2>/dev/null || echo 'unknown')"
fi
echo "--------------------------------------------------"
