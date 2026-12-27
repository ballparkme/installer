#!/bin/bash

# 遇到错误立即退出、未定义变量报错、管道错误传递
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、参数解析与自动清理
# ==========================================
REPO="Diniboy1123/usque"
INSTALL_DIR="/usr/local/bin"
CONF_DIR="/usr/local/etc/usque"
BIN_NAME="usque"
SVC_USER="usque"
SVC_GROUP="usque"
TUN_DEV="${TUN_DEV:-tun0}"
DEFAULT_SOCKS_PORT="${SOCKS_PORT:-44304}"

SERVICE_FILE="/etc/systemd/system/usque.service"
ROUTER_SVC_FILE="/etc/systemd/system/usque-router.service"
ROUTER_BIN="/usr/local/bin/usque-router.sh"
UDEV_TUN_RULE="/etc/udev/rules.d/99-usque-tun-dev.rules"
UDEV_IPV6_RULE="/etc/udev/rules.d/99-usque-tun-ipv6.rules"
LOCK_FILE="/run/usque-manager.lock"

# 可选环境变量：
#   GH_PROXY      例如 https://gh-proxy.com/
#   GITHUB_TOKEN  仅在 302 解析全部失败回落 API 时使用
#   USQUE_VERSION 手动指定版本（如 v4.2.0），直接跳过版本探测
#   SOCKS_PORT    SOCKS 默认监听端口（默认 44304）
#   TUN_DEV       默认 tun0
GH_PROXY="${GH_PROXY:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
USQUE_VERSION="${USQUE_VERSION:-}"

if [ -n "$GH_PROXY" ] && [[ "$GH_PROXY" != */ ]]; then
    GH_PROXY="${GH_PROXY}/"
fi

ACTION="auto"
PURGE_CONF=0

usage() {
    cat <<EOF
用法: sudo -E $0 [选项]

无参数:       未安装时进入交互部署；已安装时静默检查并自动升级（适合 crontab）
--reconfigure 重新选择运行模式与最小权限配置（保留现有账号配置）
--status      查看当前版本、服务状态及运行时权限摘要
--uninstall   卸载程序与 systemd 服务（默认保留 $CONF_DIR/config.json）
--purge       配合 --uninstall 使用，一并删除 $CONF_DIR 与系统用户 $SVC_USER
-h, --help    显示帮助信息
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --reconfigure) ACTION="reconfigure" ;;
        --status)      ACTION="status" ;;
        --uninstall)   ACTION="uninstall" ;;
        --purge)       PURGE_CONF=1 ;;
        -h|--help)     usage; exit 0 ;;
        *)             echo "❌ 未知参数: $1"; usage; exit 1 ;;
    esac
    shift
done

TMP_DIR=""
cleanup() {
    cd / 2>/dev/null || true
    rm -f "$INSTALL_DIR/.${BIN_NAME}.new" 2>/dev/null || true
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT INT TERM HUP

# ==========================================
# 1. 通用工具函数
# ==========================================
get_local_version() {
    if [ ! -x "$INSTALL_DIR/$BIN_NAME" ]; then
        return 0
    fi
    "$INSTALL_DIR/$BIN_NAME" version 2>&1 | awk '
        !found && match($0, /v?[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z]+)?/) {
            ver = substr($0, RSTART, RLENGTH)
            found = 1
        }
        END { print ver }
    ' || true
}

show_status() {
    local ver svc_user svc_caps
    ver=$(get_local_version)
    svc_user=$(systemctl show -p User --value usque.service 2>/dev/null || true)
    svc_caps=$(systemctl show -p AmbientCapabilities --value usque.service 2>/dev/null || true)

    echo "--------------------------------------------------"
    echo "usque 版本:   ${ver:-未安装}"
    echo "主服务状态:   $(systemctl is-active usque.service 2>/dev/null || echo 'not-found')"
    if [ -f "$SERVICE_FILE" ]; then
        echo "运行身份:     ${svc_user:-root} | AmbientCaps: ${svc_caps:-<none>}"
    fi
    if [ -f "$ROUTER_SVC_FILE" ]; then
        echo "路由守护状态: $(systemctl is-active usque-router.service 2>/dev/null || echo 'unknown')"
        echo "当前默认路由:"
        ip -4 route show default dev "$TUN_DEV" proto 42 2>/dev/null | sed 's/^/  [v4] /' || true
        ip -6 route show default dev "$TUN_DEV" proto 42 2>/dev/null | sed 's/^/  [v6] /' || true
    fi
    echo "--------------------------------------------------"
}

reload_udev() {
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
    fi
}

remove_router_service() {
    if [ -f "$ROUTER_SVC_FILE" ]; then
        systemctl stop usque-router.service 2>/dev/null || true
        systemctl disable usque-router.service 2>/dev/null || true
        rm -f "$ROUTER_SVC_FILE"
    fi
    rm -f "$ROUTER_BIN" "$UDEV_IPV6_RULE"
    reload_udev
}

ensure_service_user() {
    local nologin_shell="/usr/sbin/nologin"
    if [ ! -x "$nologin_shell" ]; then
        if [ -x /sbin/nologin ]; then
            nologin_shell="/sbin/nologin"
        else
            nologin_shell="/bin/false"
        fi
    fi

    if ! getent group "$SVC_GROUP" >/dev/null 2>&1; then
        groupadd --system "$SVC_GROUP"
    fi
    if ! id -u "$SVC_USER" >/dev/null 2>&1; then
        useradd --system \
            --gid "$SVC_GROUP" \
            --no-create-home \
            --home-dir /nonexistent \
            --shell "$nologin_shell" \
            --comment "Usque Tunnel Service" \
            "$SVC_USER"
    fi
}

can_svc_user_access_tun() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$SVC_USER" -- test -r /dev/net/tun -a -w /dev/net/tun 2>/dev/null
    else
        su -s /bin/sh "$SVC_USER" -c 'test -r /dev/net/tun && test -w /dev/net/tun' 2>/dev/null
    fi
}

ensure_tun_device_access() {
    if can_svc_user_access_tun; then
        return 0
    fi

    echo "⚙️ 检测到 /dev/net/tun 对用户 $SVC_USER 不可读写，正在配置最小范围设备授权..."
    chgrp "$SVC_GROUP" /dev/net/tun
    chmod 0660 /dev/net/tun
    if [ -d /etc/udev/rules.d ]; then
        cat <<EOF > "$UDEV_TUN_RULE"
KERNEL=="tun", GROUP="$SVC_GROUP", MODE="0660"
EOF
        reload_udev
    fi
}

do_uninstall() {
    echo "🗑️ 正在卸载 usque 及相关服务..."
    remove_router_service
    if [ -f "$SERVICE_FILE" ]; then
        systemctl stop usque.service 2>/dev/null || true
        systemctl disable usque.service 2>/dev/null || true
        rm -f "$SERVICE_FILE"
    fi
    rm -f "$INSTALL_DIR/$BIN_NAME" "$INSTALL_DIR/.${BIN_NAME}.bak" \
          "/etc/modules-load.d/tun.conf" "$UDEV_TUN_RULE"
    reload_udev
    systemctl daemon-reload 2>/dev/null || true

    if [ "$PURGE_CONF" -eq 1 ]; then
        rm -rf "$CONF_DIR"
        if id -u "$SVC_USER" >/dev/null 2>&1; then
            userdel "$SVC_USER" 2>/dev/null || true
        fi
        if getent group "$SVC_GROUP" >/dev/null 2>&1; then
            groupdel "$SVC_GROUP" 2>/dev/null || true
        fi
        echo "✅ 已彻底卸载程序、配置目录 $CONF_DIR 及系统用户 $SVC_USER。"
    else
        echo "✅ 已卸载程序与服务（保留账号配置: $CONF_DIR 与用户 $SVC_USER）。如需彻底删除请追加 --purge。"
    fi
}

# --status 允许普通用户直接查看
if [ "$ACTION" = "status" ]; then
    show_status
    exit 0
fi

# ==========================================
# 2. 权限、防重入锁与按需依赖检查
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
        echo "⚠️ 另一个 usque 管理任务正在运行，本次跳过。"
        exit 0
    fi
fi

if [ "$ACTION" = "uninstall" ]; then
    do_uninstall
    exit 0
fi

ensure_deps() {
    local missing=()
    for cmd in curl unzip sha256sum ip ss awk; do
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
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl unzip iproute2 coreutils gawk >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q curl unzip iproute coreutils gawk >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q curl unzip iproute coreutils gawk >/dev/null
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed curl unzip iproute2 coreutils gawk >/dev/null
    else
        echo "❌ 错误: 请手动安装缺少的命令: ${missing[*]}"
        exit 1
    fi
}
ensure_deps

# ==========================================
# 3. 交互配置、注册与最小权限 systemd 单元生成
# ==========================================
INSTALL_MODE=""
SVC_ARGS=""
ROUTE_MODE="none"
SOCKS_PORT_SELECTED=""

configure_mode() {
    if [ ! -t 0 ]; then
        echo "❌ 错误: 配置步骤需要在交互式终端中运行，无法直接由 crontab 执行。"
        exit 1
    fi

    echo "=================================================="
    echo "请选择需要部署的运行模式："
    echo "  1) SOCKS 代理模式 (默认端口 $DEFAULT_SOCKS_PORT，零特权普通用户运行，适合 LXC)"
    echo "  2) TUN 模式       (普通用户 + 仅 CAP_NET_ADMIN 与 /dev/net/tun，适合 KVM/物理机)"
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
            printf "👉 请输入 usque SOCKS 代理绑定的端口号 [默认: %s]: " "$DEFAULT_SOCKS_PORT"
            read -r INPUT_PORT
            INPUT_PORT=$(echo "$INPUT_PORT" | tr -d '[:space:]')
            if [ -z "$INPUT_PORT" ]; then
                INPUT_PORT="$DEFAULT_SOCKS_PORT"
            fi

            if ! [[ "$INPUT_PORT" =~ ^[0-9]+$ ]]; then echo "❌ 必须是纯数字！"; continue; fi
            if [ "$INPUT_PORT" -lt 1 ] || [ "$INPUT_PORT" -gt 65535 ]; then echo "❌ 超出范围 (1-65535)！"; continue; fi
            # 排除当前 usque 进程自身占用，方便 --reconfigure 复用原端口
            if ss -H -tulnp | awk -v p=":${INPUT_PORT}" '$5 ~ p"$" && $0 !~ /"usque"/ {found=1} END {exit !found}'; then
                echo "❌ 端口 $INPUT_PORT 已被其他进程占用！"
                continue
            fi

            SOCKS_PORT_SELECTED="$INPUT_PORT"
            SVC_ARGS="-c $CONF_DIR/config.json socks -b 127.0.0.1 -p $SOCKS_PORT_SELECTED --always-reconnect"
            ROUTE_MODE="none"
            if [ "$SOCKS_PORT_SELECTED" -lt 1024 ]; then
                echo "✅ 端口 $SOCKS_PORT_SELECTED 校验通过（特权端口，将仅授予 CAP_NET_BIND_SERVICE）。"
            else
                echo "✅ 端口 $SOCKS_PORT_SELECTED 校验通过（非特权端口，零 Capability 沙箱运行）。"
            fi
            break
        done
    else
        echo "🖥️ 已选择【TUN 模式】。"
        local modprobe_bin
        modprobe_bin=$(command -v modprobe || true)
        if [ ! -c /dev/net/tun ] && [ -n "$modprobe_bin" ]; then
            "$modprobe_bin" tun 2>/dev/null || true
        fi
        if [ ! -c /dev/net/tun ]; then
            echo "❌ 错误: 未检测到 /dev/net/tun 设备，当前环境可能不支持 TUN（如未透传 TUN 的 LXC）。"
            echo "💡 请在宿主机开启 TUN 支持，或重新运行并选择 SOCKS 模式。"
            exit 1
        fi

        echo "=================================================="
        echo "请选择当前机器的网络环境："
        echo "  1) IPv4 + IPv6 (双栈)   - 保持正常路由"
        echo "  2) IPv6 Only (纯IPv6)   - 将缺失的 IPv4 默认路由指给 $TUN_DEV"
        echo "  3) IPv4 Only (纯IPv4)   - 将缺失的 IPv6 默认路由指给 $TUN_DEV"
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
}

ensure_config() {
    ensure_service_user
    install -d -m 0750 -o root -g "$SVC_GROUP" "$CONF_DIR"

    if [ ! -f "$CONF_DIR/config.json" ]; then
        echo "⚙️ 正在生成新账号配置..."
        local reg_dir reg_out
        reg_dir=$(mktemp -d)
        if ! reg_out=$(cd "$reg_dir" && "$INSTALL_DIR/$BIN_NAME" register -a 2>&1); then
            rm -rf "$reg_dir"
            echo "❌ 账号注册失败，输出如下："
            echo "$reg_out"
            exit 1
        fi
        install -m 0640 -o root -g "$SVC_GROUP" "$reg_dir/config.json" "$CONF_DIR/config.json"
        rm -rf "$reg_dir"
    else
        # 迁移旧版 root:root 0600 权限，确保 usque 用户只读可访问
        chown root:"$SVC_GROUP" "$CONF_DIR" "$CONF_DIR/config.json"
        chmod 0750 "$CONF_DIR"
        chmod 0640 "$CONF_DIR/config.json"
    fi
}

write_services() {
    local modprobe_bin ip_bin
    modprobe_bin=$(command -v modprobe || true)
    ip_bin=$(command -v ip)

    ensure_service_user

    # 清理不再需要的旧路由服务或 TUN 规则
    if [ "$INSTALL_MODE" != "tun" ] || [ "$ROUTE_MODE" = "none" ]; then
        remove_router_service
    fi
    if [ "$INSTALL_MODE" != "tun" ]; then
        rm -f "$UDEV_TUN_RULE"
        reload_udev
    fi

    if [ "$INSTALL_MODE" = "tun" ]; then
        echo "⚙️ 正在持久化并激活 TUN 模块（仅安装期执行，运行时无需 CAP_SYS_MODULE）..."
        mkdir -p /etc/modules-load.d
        echo "tun" > /etc/modules-load.d/tun.conf
        if [ -n "$modprobe_bin" ]; then
            "$modprobe_bin" tun 2>/dev/null || true
        fi
        ensure_tun_device_access
    fi

    echo "⚙️ 正在写入最小权限 systemd 主服务配置..."
    cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Usque Tunnel Service
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_GROUP
ExecStart=$INSTALL_DIR/$BIN_NAME $SVC_ARGS
Restart=always
RestartSec=5
UMask=0077
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
EOF

    if [ "$INSTALL_MODE" = "socks" ]; then
        if [ "$SOCKS_PORT_SELECTED" -lt 1024 ]; then
            cat <<EOF >> "$SERVICE_FILE"
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
EOF
        else
            cat <<EOF >> "$SERVICE_FILE"
CapabilityBoundingSet=
AmbientCapabilities=
EOF
        fi
        cat <<EOF >> "$SERVICE_FILE"
PrivateDevices=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
EOF
    else
        cat <<EOF >> "$SERVICE_FILE"
CapabilityBoundingSet=CAP_NET_ADMIN
AmbientCapabilities=CAP_NET_ADMIN
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
EOF
    fi

    cat <<EOF >> "$SERVICE_FILE"

[Install]
WantedBy=multi-user.target
EOF

    if [ "$INSTALL_MODE" = "tun" ] && [ "$ROUTE_MODE" != "none" ]; then
        echo "🛡️ 正在生成最小权限事件驱动型路由守护进程..."
        local ip_route_cmd
        if [ "$ROUTE_MODE" = "v6only" ]; then
            ip_route_cmd="$ip_bin -4 route"
            rm -f "$UDEV_IPV6_RULE"
            reload_udev
        else
            ip_route_cmd="$ip_bin -6 route"
            # 若内核默认禁用新建接口 IPv6，通过 udev 在 tun0 创建时放行，避免给路由服务 root 权限
            if [ -r /proc/sys/net/ipv6/conf/default/disable_ipv6 ] && \
               [ "$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6)" = "1" ]; then
                if [ -d /etc/udev/rules.d ]; then
                    cat <<EOF > "$UDEV_IPV6_RULE"
ACTION=="add", SUBSYSTEM=="net", KERNEL=="$TUN_DEV", RUN+="/bin/sh -c 'echo 0 > /proc/sys/net/ipv6/conf/%k/disable_ipv6'"
EOF
                    reload_udev
                else
                    echo "⚠️ 检测到 net.ipv6.conf.default.disable_ipv6=1，请确保内核允许 $TUN_DEV 启用 IPv6。"
                fi
            fi
        fi

        cat <<EOF > "$ROUTER_BIN"
#!/bin/bash
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

TUN_DEV="$TUN_DEV"

setup_route() {
    local link_info
    link_info=\$($ip_bin -o link show dev "\$TUN_DEV" 2>/dev/null || true)
    # 仅在网卡存在且具备 UP 标志时写路由
    if ! [[ "\$link_info" =~ \<([^>]*,)?UP(,[^>]*)?\> ]]; then
        return 0
    fi

    # 幂等检查：目标路由已存在则直接返回，防止监听 route 触发死循环
    if $ip_route_cmd show default dev "\$TUN_DEV" proto 42 2>/dev/null | grep -q "metric 50"; then
        return 0
    fi

    $ip_route_cmd replace default dev "\$TUN_DEV" metric 50 proto 42 2>/dev/null || true
}

trap 'exit 0' INT TERM

while true; do
    setup_route
    $ip_bin monitor link route 2>/dev/null | while IFS= read -r _; do
        setup_route
    done
    sleep 2
done
EOF
        chmod 0755 "$ROUTER_BIN"

        cat <<EOF > "$ROUTER_SVC_FILE"
[Unit]
Description=Maintain default route via $TUN_DEV (Event-Driven)
After=network-online.target usque.service
PartOf=usque.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_GROUP
ExecStart=$ROUTER_BIN
ExecStopPost=-$ip_bin -4 route del default dev $TUN_DEV metric 50 proto 42
ExecStopPost=-$ip_bin -6 route del default dev $TUN_DEV metric 50 proto 42
Restart=always
RestartSec=3
KillMode=control-group
TimeoutStopSec=5
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_ADMIN
AmbientCapabilities=CAP_NET_ADMIN
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service

[Install]
WantedBy=multi-user.target usque.service
EOF
    fi

    systemctl daemon-reload
    systemctl enable usque.service >/dev/null 2>&1
    if [ -f "$ROUTER_SVC_FILE" ]; then
        systemctl enable usque-router.service >/dev/null 2>&1
    fi
}

start_and_verify() {
    systemctl restart usque.service || return 1
    sleep 2
    systemctl is-active --quiet usque.service
}

# ==========================================
# 4. 仅重配模式 (--reconfigure)
# ==========================================
if [ "$ACTION" = "reconfigure" ] && [ -x "$INSTALL_DIR/$BIN_NAME" ]; then
    echo "🔧 进入重新配置模式（现有版本: $(get_local_version)）..."
    configure_mode
    ensure_config
    write_services

    echo "⚙️ 正在重启服务并检查存活状态..."
    if ! start_and_verify; then
        echo "❌ usque 服务启动失败，请执行 journalctl -u usque -n 30 --no-pager 查看日志。"
        exit 1
    fi
    if [ -f "$ROUTER_SVC_FILE" ] && systemctl is-enabled --quiet usque-router.service 2>/dev/null; then
        systemctl restart usque-router.service || echo "⚠️ 路由守护进程启动失败，但主程序已运行。"
    fi
    echo "🎉 重新配置完成！"
    show_status
    exit 0
fi

# ==========================================
# 5. 无 API 限流版本获取与状态判定
# ==========================================
get_latest_tag() {
    if [ -n "$USQUE_VERSION" ]; then
        echo "$USQUE_VERSION"
        return 0
    fi

    local location tag=""

    location=$(curl -fsSI --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 20 \
        -A "usque-installer/3.1" \
        "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null \
        | awk 'tolower($1) == "location:" {loc=$2} END {print loc}' | tr -d '\r\n' || true)

    if [[ "$location" == *"/tag/"* ]]; then
        tag="${location##*/tag/}"
        tag="${tag%%\?*}"
    fi

    if [ -z "$tag" ]; then
        local effective_url
        effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 20 \
            -A "usque-installer/3.1" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    if [ -z "$tag" ]; then
        local api_headers=(-A "usque-installer/3.1")
        if [ -n "$GITHUB_TOKEN" ]; then
            api_headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
        fi
        tag=$(curl -fsSL --retry 2 --connect-timeout 10 --max-time 20 \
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
    LOCAL_VERSION=$(get_local_version)
    if [ -n "$LOCAL_VERSION" ] && [ "${LOCAL_VERSION#v}" = "${LATEST_TAG#v}" ]; then
        echo "✅ 当前已安装最新版本 ($LOCAL_VERSION)，无需更新。"
        exit 0
    else
        echo "🔄 检测到版本升级: ${LOCAL_VERSION:-未知} -> $LATEST_TAG（自动静默更新）"
        IS_UPGRADE=1
    fi
fi

if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    configure_mode
fi

# ==========================================
# 6. 下载、校验、自检与原子替换
# ==========================================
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
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 30 \
    -o "checksums.txt" "$BASE_DL_URL/checksums.txt"

tr -d '\r' < checksums.txt > checksums.clean
EXPECTED_SHA=""
MATCHED_FILE=""
read -r EXPECTED_SHA MATCHED_FILE < <(
    awk -v kw="$SEARCH_KW" '
        {
            f = $2
            sub(/^[*\.\/]+/, "", f)
            if (tolower(f) ~ ("linux.*" kw ".*\\.zip$")) {
                print tolower($1), f
                exit
            }
        }
    ' checksums.clean
) || true

if [ -z "$MATCHED_FILE" ] || [ -z "$EXPECTED_SHA" ]; then
    echo "❌ 错误: 未在 checksums.txt 中找到匹配架构 ($SEARCH_KW) 的 Linux 压缩包。"
    exit 1
fi

echo "🚀 正在下载: $MATCHED_FILE ..."
CURL_PROGRESS_ARGS=(-fsSL)
if [ -t 1 ]; then
    CURL_PROGRESS_ARGS=(-fL#)
fi
curl "${CURL_PROGRESS_ARGS[@]}" \
    --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
    -o "$MATCHED_FILE" "$BASE_DL_URL/$MATCHED_FILE"

ACTUAL_SHA=$(sha256sum "$MATCHED_FILE" | awk '{print tolower($1)}')
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    echo "❌ SHA256 校验失败，已中止安装。"
    echo "   期望: $EXPECTED_SHA"
    echo "   实际: $ACTUAL_SHA"
    exit 1
fi

mkdir -p "$TMP_DIR/extract"
unzip -q -o "$MATCHED_FILE" -d "$TMP_DIR/extract"
BIN_PATH=$(find "$TMP_DIR/extract" -type f -name "$BIN_NAME" -print -quit)
if [ -z "$BIN_PATH" ]; then
    echo "❌ 错误: 压缩包中未找到可执行文件 $BIN_NAME。"
    exit 1
fi
chmod 0755 "$BIN_PATH"

if ! "$BIN_PATH" version >/dev/null 2>&1; then
    echo "❌ 错误: 新二进制文件自检失败（可能架构不匹配或文件损坏）。"
    exit 1
fi

BACKUP_BIN=""
if [ "$IS_UPGRADE" -eq 1 ] && [ -f "$INSTALL_DIR/$BIN_NAME" ]; then
    BACKUP_BIN="$INSTALL_DIR/.${BIN_NAME}.bak"
    cp -a "$INSTALL_DIR/$BIN_NAME" "$BACKUP_BIN"
fi

echo "⚙️ 正在原子替换二进制文件..."
install -m 0755 "$BIN_PATH" "$INSTALL_DIR/.${BIN_NAME}.new"
mv -f "$INSTALL_DIR/.${BIN_NAME}.new" "$INSTALL_DIR/$BIN_NAME"

if [ "$IS_NEW_INSTALL" -eq 1 ]; then
    ensure_config
    write_services
else
    systemctl daemon-reload
fi

# ==========================================
# 7. 启动服务、存活验证与失败自动回滚
# ==========================================
echo "⚙️ 正在启动服务并验证存活状态..."
if ! start_and_verify; then
    echo "❌ 启动 usque 主服务失败！"
    if [ -n "$BACKUP_BIN" ] && [ -f "$BACKUP_BIN" ]; then
        echo "⏪ 正在自动回滚至旧版本..."
        mv -f "$BACKUP_BIN" "$INSTALL_DIR/$BIN_NAME"
        systemctl restart usque.service || true
        echo "⚠️ 已回滚旧版本，当前状态: $(systemctl is-active usque.service 2>/dev/null || echo 'unknown')"
    fi
    echo "💡 请执行 journalctl -u usque -n 30 --no-pager 查看详细日志。"
    exit 1
fi

[ -n "$BACKUP_BIN" ] && rm -f "$BACKUP_BIN"

if [ -f "$ROUTER_SVC_FILE" ] && systemctl is-enabled --quiet usque-router.service 2>/dev/null; then
    if ! systemctl restart usque-router.service; then
        echo "⚠️ 路由守护进程启动失败，但主程序已运行。"
    fi
fi

echo "🎉 执行完毕！(目标版本: $LATEST_TAG)"
show_status
