#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# ==================================================
# 1. 权限与参数解析
# ==================================================
if [[ "$EUID" -ne 0 ]]; then
    echo -e "\033[0;31m错误：请使用 root 权限运行此脚本！\033[0m" >&2
    echo "示例: sudo bash $0 [-i 白名单IP/CIDR] [--clean-logs]" >&2
    exit 1
fi

EXTRA_IGNOREIPS=()
CLEAN_LOGS=false
ENABLE_NFT_SERVICE=false

usage() {
    cat << EOF
用法: $0 [选项]

选项:
  -i <IP/CIDR>     追加白名单 IP 或网段到 ignoreip (可多次指定，避免被 allports 误封)
  --clean-logs     可选：清理旧 fail2ban 数据库并清空系统日志 (默认不清空，保护排障日志)
  --enable-nft     可选：同时启用 nftables.service (若使用 UFW/Docker 请勿开启，以免 flush ruleset 冲掉规则)
  -h, --help       显示帮助信息

示例:
  sudo bash $0
  sudo bash $0 -i 10.0.0.0/24 -i 203.0.113.10
EOF
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i)
            [[ $# -ge 2 ]] || { echo "错误: -i 需要一个 IP 或 CIDR 参数。" >&2; exit 1; }
            EXTRA_IGNOREIPS+=("$2")
            shift 2
            ;;
        --clean-logs)
            CLEAN_LOGS=true
            shift
            ;;
        --enable-nft)
            ENABLE_NFT_SERVICE=true
            shift
            ;;
        -h|--help)
            usage 0
            ;;
        *)
            echo "错误: 未知参数 $1" >&2
            usage 1
            ;;
    esac
done

# ==================================================
# 2. 按需清理旧状态（默认保留系统日志，避免误清全机排障记录）
# ==================================================
if [[ "$CLEAN_LOGS" == "true" ]]; then
    echo "=================================================="
    echo "正在清理旧 fail2ban 数据库与历史日志 (--clean-logs)..."
    echo "=================================================="
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        systemctl stop fail2ban
    fi
    rm -f /var/lib/fail2ban/fail2ban.sqlite3*
    journalctl --flush 2>/dev/null || true
    journalctl --rotate 2>/dev/null || true
    journalctl --vacuum-size=1K 2>/dev/null || true
    [[ -f /var/log/auth.log ]] && : > /var/log/auth.log
fi

# ==================================================
# 3. 安装 fail2ban, nftables (CLI) 及 systemd 后端依赖
# ==================================================
echo "=================================================="
echo "更新软件源并安装 fail2ban, nftables, python3-systemd..."
echo "=================================================="
if ! command -v apt-get >/dev/null 2>&1; then
    echo "错误: 当前脚本仅适用于 Debian/Ubuntu (apt-get) 系统。" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y fail2ban nftables python3-systemd

# 核对 nftables-allports 动作文件是否存在
if [[ ! -f /etc/fail2ban/action.d/nftables-allports.conf ]]; then
    echo -e "\033[0;31m错误: 未找到 /etc/fail2ban/action.d/nftables-allports.conf，当前 fail2ban 版本可能缺少 nftables 动作支持。\033[0m" >&2
    exit 1
fi

# ==================================================
# 4. 备份现有配置（支持语法校验失败时自动回滚）
# ==================================================
echo -e "\n=================================================="
echo "备份现有配置文件..."
echo "=================================================="
TIMESTAMP="$(date +%F_%H-%M-%S)"
BACKUP_MAP=()

backup_file() {
    local target="$1"
    if [[ -f "$target" ]]; then
        local bak="${target}.bak.${TIMESTAMP}"
        cp -a "$target" "$bak"
        BACKUP_MAP+=("${target}|${bak}")
        echo "已备份: ${target} -> ${bak}"
    else
        BACKUP_MAP+=("${target}|__NEW__")
    fi
}

rollback_configs() {
    echo -e "\033[0;33m正在回滚 fail2ban 配置文件...\033[0m" >&2
    local entry target bak
    for entry in "${BACKUP_MAP[@]}"; do
        target="${entry%%|*}"
        bak="${entry#*|}"
        if [[ "$bak" == "__NEW__" ]]; then
            rm -f "$target"
        elif [[ -f "$bak" ]]; then
            cp -a "$bak" "$target"
        fi
    done
    echo "已恢复原始配置。" >&2
}

mkdir -p /etc/fail2ban/fail2ban.d /etc/fail2ban/filter.d
backup_file "/etc/fail2ban/fail2ban.d/99-dbpurgeage.local"
backup_file "/etc/fail2ban/jail.local"
backup_file "/etc/fail2ban/filter.d/sshd-malicious.conf"

# 构造 ignoreip 列表
IGNOREIP_LIST="127.0.0.1/8 ::1"
if (( ${#EXTRA_IGNOREIPS[@]} > 0 )); then
    IGNOREIP_LIST="${IGNOREIP_LIST} ${EXTRA_IGNOREIPS[*]}"
fi

# 提醒当前登录来源 IP 是否在白名单中
if [[ -n "${SSH_CONNECTION:-}" ]]; then
    CURRENT_CLIENT_IP="$(awk '{print $1}' <<< "$SSH_CONNECTION" || true)"
    if [[ -n "$CURRENT_CLIENT_IP" ]] && ! grep -Eq "(^| )${CURRENT_CLIENT_IP}(/| |$)" <<< "$IGNOREIP_LIST"; then
        echo -e "\033[0;33m提示: 当前 SSH 客户端 IP (${CURRENT_CLIENT_IP}) 未加入 ignoreip，全端口封禁生效后请避免连续输错凭据。\033[0m"
    fi
fi

# ==================================================
# 5. 调整数据库保留周期，确保 64w 递增惩罚不会提前被清理
# ==================================================
echo -e "\n=================================================="
echo "写入数据库保留周期 (/etc/fail2ban/fail2ban.d/99-dbpurgeage.local)..."
echo "=================================================="
cat << 'EOF' > /etc/fail2ban/fail2ban.d/99-dbpurgeage.local
[DEFAULT]
# 需不小于 bantime.maxtime，避免历史封禁记录在解封 1 天后被默认 1d 策略清除
dbpurgeage = 64w
EOF

# ==================================================
# 6. 写入 jail 配置 (/etc/fail2ban/jail.local)
# ==================================================
echo -e "\n=================================================="
echo "写入 jail 配置文件 (/etc/fail2ban/jail.local)..."
echo "=================================================="
cat << EOF > /etc/fail2ban/jail.local
[DEFAULT]
backend   = systemd
ignoreip  = ${IGNOREIP_LIST}
chain     = input

# 使用 nftables-allports 对命中 IP 封禁全部 TCP/UDP 端口（在独立的 inet f2b-table 中生效）
banaction = nftables-allports
action    = %(banaction)s[name=%(__name__)s, protocol="tcp,udp", chain="%(chain)s"]

bantime.increment = true
bantime.factor    = 2
bantime.maxtime   = 64w

# 第一层：短周期高压防护（利用内置 aggressive 规则，1 小时内 3 次即封禁）
[sshd]
enabled      = true
filter       = sshd
mode         = aggressive
journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session + _COMM=sshd-auth
maxretry     = 3
findtime     = 1h
bantime      = 1w

# 第二层：长周期慢速扫描与异常协议探测防护（24 小时累计 5 次即封禁）
[sshd-malicious]
enabled      = true
filter       = sshd-malicious
journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session + _COMM=sshd-auth
maxretry     = 5
findtime     = 1d
bantime      = 1w
EOF

# ==================================================
# 7. 写入过滤器 (/etc/fail2ban/filter.d/sshd-malicious.conf)
# ==================================================
echo -e "\n=================================================="
echo "写入过滤器配置文件 (/etc/fail2ban/filter.d/sshd-malicious.conf)..."
echo "=================================================="
# 说明：
# - _daemon 同时匹配 sshd / sshd-session (OpenSSH 9.8+) / sshd-auth (OpenSSH 10.0+)
# - 去掉多行 failregex 内部注释以提高解析兼容性
# - 对 invalid user 仅保留 "Invalid user" 主日志，避免单次连接同时命中两三条正则造成重复计数
cat << 'EOF' > /etc/fail2ban/filter.d/sshd-malicious.conf
[INCLUDES]
before = common.conf

[Definition]
_daemon = (?:sshd|sshd-session|sshd-auth)

failregex = ^%(__prefix_line)sReceived disconnect from <HOST> port \d+:11: Bye Bye \[preauth\]\s*$
            ^%(__prefix_line)sDisconnected from authenticating user \S+ <HOST> port \d+ \[preauth\]\s*$
            ^%(__prefix_line)sConnection closed by authenticating user \S+ <HOST> port \d+ \[preauth\]\s*$
            ^%(__prefix_line)sInvalid user .*? from <HOST> port \d+\s*$
            ^%(__prefix_line)sTimeout before authentication for (?:connection from )?<HOST>(?: to \S+, pid = \d+| port \d+)\s*$
            ^%(__prefix_line)sUnable to negotiate with <HOST> port \d+: no matching \S+ found\. Their offer: .*\s*$
            ^%(__prefix_line)sbanner exchange: Connection from <HOST> port \d+: invalid format\s*$
            ^%(__prefix_line)sbanner exchange: Connection from <HOST> port \d+: could not read protocol version\s*$
EOF

# ==================================================
# 8. 配置语法校验与安全启动
# ==================================================
echo -e "\n=================================================="
echo "校验 Fail2ban 配置语法..."
echo "=================================================="
if ! fail2ban-client -t; then
    echo -e "\033[0;31m错误: fail2ban-client -t 语法校验未通过！\033[0m" >&2
    rollback_configs
    exit 1
fi
echo "配置语法校验通过。"

# 仅在显式要求且无 UFW 冲突风险时启用 nftables.service
if [[ "$ENABLE_NFT_SERVICE" == "true" ]]; then
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        echo -e "\033[0;33m警告: 检测到 UFW 处于启用状态，已跳过启用 nftables.service 以防 flush ruleset 清空 UFW 规则。\033[0m"
    else
        echo "正在启用并启动 nftables.service..."
        systemctl enable --now nftables
    fi
else
    echo "提示: Fail2ban 会自行管理 inet f2b-table，未额外启用 nftables.service（避免与 UFW/Docker 冲突）。"
fi

echo "正在启用并重启 fail2ban 服务..."
systemctl enable fail2ban >/dev/null 2>&1
if ! systemctl restart fail2ban; then
    echo -e "\033[0;31m错误: fail2ban 启动失败，正在回滚配置...\033[0m" >&2
    rollback_configs
    systemctl restart fail2ban 2>/dev/null || true
    journalctl -u fail2ban -n 30 --no-pager >&2 || true
    exit 1
fi

# ==================================================
# 9. 运行状态与 nftables 规则验证
# ==================================================
echo -e "\n=================================================="
echo "运行状态检查"
echo "=================================================="
if systemctl is-active --quiet fail2ban; then
    echo -e "\033[0;32mFail2ban 运行正常\033[0m"
    fail2ban-client status sshd || true
    echo "--------------------------------------------------"
    fail2ban-client status sshd-malicious || true
    echo "--------------------------------------------------"
    if nft list table inet f2b-table >/dev/null 2>&1; then
        echo -e "\033[0;32mnftables 表 inet f2b-table 已成功创建。\033[0m"
    else
        echo -e "\033[0;33m提示: 尚未检测到 inet f2b-table（部分 Fail2ban 版本在首次触发封禁时才惰性创建表，属正常现象）。\033[0m"
    fi
else
    echo -e "\033[0;31mFail2ban 未正常运行，请查看日志: sudo journalctl -u fail2ban -e --no-pager\033[0m" >&2
    exit 1
fi
echo "=================================================="
