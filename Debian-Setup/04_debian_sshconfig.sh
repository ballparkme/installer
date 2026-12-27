#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if [[ "$EUID" -ne 0 ]]; then
    echo "错误: 请使用 sudo 或 root 权限运行此脚本。" >&2
    exit 1
fi

PORT=""
ASSUME_YES=false
KEEP_ROOT_KEYS=false

usage() {
    local code="${1:-0}"
    cat << EOF
用法: $0 [选项] [端口]

选项:
  -p <端口>    手动指定 SSH 端口 (范围 1-65535；不指定则默认生成随机端口)
  -y           非交互模式，跳过回车确认 (未指定 -p 时自动使用随机端口)
  -k           保留 /root/.ssh/authorized_keys (默认在验证通过后清除)
  -h           显示此帮助信息

示例:
  sudo bash $0              # 交互模式：可手动输入端口，直接回车使用随机端口
  sudo bash $0 -p 22222     # 手动指定端口 22222
  sudo bash $0 -p 22222 -y  # 非交互模式指定端口 22222
EOF
    exit "$code"
}

while getopts ":p:ykh" opt; do
    case "$opt" in
        p) PORT="$OPTARG" ;;
        y) ASSUME_YES=true ;;
        k) KEEP_ROOT_KEYS=true ;;
        h) usage 0 ;;
        :) echo "错误: 选项 -$OPTARG 需要参数。" >&2; usage 1 ;;
        \?) echo "错误: 未知选项 -$OPTARG。" >&2; usage 1 ;;
    esac
done
shift $((OPTIND - 1))

# 兼容原脚本的位置参数传法: script.sh 22222
if [[ -z "$PORT" && -n "${1:-}" ]]; then
    PORT="$1"
fi

# 检查基础依赖
for cmd in sshd systemctl awk grep sed cp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要命令 $cmd，请确认已安装 OpenSSH 服务端。" >&2
        exit 1
    fi
done

# ========================================
# 端口校验与随机空闲端口生成
# ========================================
validate_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_port_in_use() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:)${p}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${p}$"
    else
        return 1
    fi
}

generate_random_port() {
    local candidate i
    for ((i = 0; i < 30; i++)); do
        if command -v shuf >/dev/null 2>&1; then
            candidate="$(shuf -i 50000-65500 -n 1)"
        else
            candidate="$(( RANDOM % 15501 + 50000 ))"
        fi
        if ! is_port_in_use "$candidate"; then
            echo "$candidate"
            return 0
        fi
    done
    echo "错误: 连续 30 次未能找到空闲的随机端口，请通过 -p 手动指定。" >&2
    exit 1
}

# 确定最终端口（支持命令行指定 / 交互式手动输入 / 默认随机端口）
if [[ -n "$PORT" ]]; then
    if ! validate_port "$PORT"; then
        echo "错误: 端口 '$PORT' 无效，必须是 1 到 65535 之间的整数。" >&2
        exit 1
    fi
else
    DEFAULT_RANDOM_PORT="$(generate_random_port)"
    if [[ "$ASSUME_YES" == "false" && -t 0 ]]; then
        while true; do
            read -r -p "请输入要设置的 SSH 端口 (1-65535) [直接回车使用随机端口: ${DEFAULT_RANDOM_PORT}]: " INPUT_PORT
            if [[ -z "$INPUT_PORT" ]]; then
                PORT="$DEFAULT_RANDOM_PORT"
                break
            elif validate_port "$INPUT_PORT"; then
                PORT="$INPUT_PORT"
                break
            else
                echo "端口格式无效，请输入 1 到 65535 之间的整数，或直接回车使用随机端口。"
            fi
        done
    else
        PORT="$DEFAULT_RANDOM_PORT"
    fi
fi

# 检查手动指定端口是否已被非 sshd 进程占用
if is_port_in_use "$PORT"; then
    if command -v ss >/dev/null 2>&1 && ss -H -tlnp 2>/dev/null | grep -E "(:)${PORT}[[:space:]]" | grep -q 'sshd'; then
        echo "提示: 端口 ${PORT} 当前已由 sshd 监听。"
    else
        echo "错误: 端口 ${PORT} 已被其他进程占用，请更换端口后重试。" >&2
        exit 1
    fi
fi

# ========================================
# 防失联前置检查：必须存在至少一个已配置公钥的普通用户
# ========================================
KEY_USERS=()
while IFS=: read -r uname _ uid _ _ uhome ushell; do
    if (( uid >= 1000 && uid != 65534 )); then
        if [[ "$ushell" != */nologin && "$ushell" != */false && -s "${uhome}/.ssh/authorized_keys" ]]; then
            KEY_USERS+=("$uname")
        fi
    fi
done < /etc/passwd

if (( ${#KEY_USERS[@]} == 0 )); then
    echo "错误: 未检测到任何普通用户配置了有效的 ~/.ssh/authorized_keys！" >&2
    echo "继续禁用 Root 登录和密码登录将导致服务器彻底失联，已中止执行。" >&2
    exit 1
fi

echo "====================================================="
echo "  SSH 安全加固配置"
echo "  目标 SSH 端口:     $PORT"
echo "  已检测到公钥用户:  ${KEY_USERS[*]}"
echo "  将禁用:            Root 登录、密码登录、交互式密码认证"
echo "====================================================="
echo "提醒: 若服务器启用了云商安全组或本机防火墙 (nftables/ufw/firewalld)，请确保放行 TCP ${PORT}。"

if [[ "$ASSUME_YES" == "false" ]]; then
    if [[ ! -t 0 ]]; then
        echo "错误: 非交互终端请添加 -y 参数确认执行。" >&2
        exit 1
    fi
    read -r -p "按回车键继续执行，或按 Ctrl+C 取消..."
fi

# ========================================
# 1. 备份现有配置（含 root 公钥）
# ========================================
BACKUP_DIR="/var/backups/ssh/sshd_backup_$(date +%Y%m%d_%H%M%S)"
echo "[1/7] 正在备份原始配置到 ${BACKUP_DIR} ..."
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
cp -a /etc/ssh/sshd_config "${BACKUP_DIR}/sshd_config"
if [[ -d /etc/ssh/sshd_config.d ]]; then
    cp -a /etc/ssh/sshd_config.d "${BACKUP_DIR}/sshd_config.d"
fi
if [[ -f /root/.ssh/authorized_keys ]]; then
    cp -a /root/.ssh/authorized_keys "${BACKUP_DIR}/root_authorized_keys"
fi

rollback() {
    echo "正在回滚 SSH 配置..." >&2
    rm -rf /etc/ssh/sshd_config.d
    if [[ -d "${BACKUP_DIR}/sshd_config.d" ]]; then
        cp -a "${BACKUP_DIR}/sshd_config.d" /etc/ssh/
    else
        mkdir -p /etc/ssh/sshd_config.d
    fi
    cp -a "${BACKUP_DIR}/sshd_config" /etc/ssh/sshd_config
    if [[ -f "${BACKUP_DIR}/root_authorized_keys" ]]; then
        mkdir -p /root/.ssh
        chmod 700 /root/.ssh
        cp -a "${BACKUP_DIR}/root_authorized_keys" /root/.ssh/authorized_keys
    fi
    echo "回滚完成，原始配置已恢复。" >&2
}

# ========================================
# 2. 确保 sshd_config.d 被优先加载，且注释掉旧的 Port 防止双端口叠加
# ========================================
echo "[2/7] 正在整理 Include 与旧端口配置（保留发行版原有 drop-in 文件）..."
mkdir -p /etc/ssh/sshd_config.d

# 清理脚本此前可能写过的旧版片段（兼容旧脚本升级）
rm -f /etc/ssh/sshd_config.d/01-port.conf \
      /etc/ssh/sshd_config.d/02-root.conf \
      /etc/ssh/sshd_config.d/03-auth.conf \
      /etc/ssh/sshd_config.d/04-hardening.conf \
      /etc/ssh/sshd_config.d/00-hardening.conf

# 注释主配置和其他子配置里的 Port 行，避免与新端口叠加监听
sed -i -E 's/^([[:space:]]*Port[[:space:]]+)/# Disabled by ssh-hardening: \1/I' /etc/ssh/sshd_config
shopt -s nullglob
for conf_file in /etc/ssh/sshd_config.d/*.conf; do
    sed -i -E 's/^([[:space:]]*Port[[:space:]]+)/# Disabled by ssh-hardening: \1/I' "$conf_file"
done
shopt -u nullglob

# 确保 Include /etc/ssh/sshd_config.d/*.conf 位于主配置最顶部（保证 00-hardening.conf 优先命中）
if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    TMP_CFG="$(mktemp)"
    {
        echo "Include /etc/ssh/sshd_config.d/*.conf"
        cat /etc/ssh/sshd_config
    } > "$TMP_CFG"
    cat "$TMP_CFG" > /etc/ssh/sshd_config
    rm -f "$TMP_CFG"
fi

# ========================================
# 3. 写入高优先级加固配置 (00-hardening.conf)
# ========================================
echo "[3/7] 正在写入加固配置 /etc/ssh/sshd_config.d/00-hardening.conf ..."

# 确保特权分离目录存在，防止极简系统下 sshd -t 失败
mkdir -p /run/sshd
chmod 0755 /run/sshd

# 自动适配 OpenSSH 新旧版本的键盘交互认证指令
if sshd -t -o "KbdInteractiveAuthentication=no" >/dev/null 2>&1; then
    KBD_AUTH_LINE="KbdInteractiveAuthentication no"
else
    KBD_AUTH_LINE="ChallengeResponseAuthentication no"
fi

cat << EOF > /etc/ssh/sshd_config.d/00-hardening.conf
# Generated by SSH hardening script
Port ${PORT}
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
PermitEmptyPasswords no
${KBD_AUTH_LINE}

ClientAliveInterval 300
ClientAliveCountMax 2
LogLevel INFO
MaxAuthTries 3
MaxSessions 5
TCPKeepAlive no
X11Forwarding no
AllowAgentForwarding no
EOF
chmod 600 /etc/ssh/sshd_config.d/00-hardening.conf

# ========================================
# 4. SELinux 端口标签处理（仅在 Enforcing 模式下）
# ========================================
if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null || true)" == "Enforcing" && "$PORT" -ne 22 ]]; then
    echo "[4/7] 检测到 SELinux Enforcing，正在为端口 ${PORT} 添加 ssh_port_t 标签..."
    if command -v semanage >/dev/null 2>&1; then
        semanage port -a -t ssh_port_t -p tcp "$PORT" 2>/dev/null \
            || semanage port -m -t ssh_port_t -p tcp "$PORT"
    else
        echo "错误: SELinux 已开启但未安装 semanage (policycoreutils-python-utils)，修改端口会导致 sshd 无法启动。" >&2
        rollback
        exit 1
    fi
else
    echo "[4/7] 无需额外配置 SELinux 端口标签。"
fi

# ========================================
# 5. 语法校验与实际生效参数核对
# ========================================
echo "[5/7] 正在校验 SSH 配置语法与实际生效值..."
if ! sshd -t; then
    echo "错误: sshd -t 语法检查失败！" >&2
    rollback
    exit 1
fi

EFFECTIVE_CFG="$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || sshd -T 2>/dev/null || true)"
if [[ -n "$EFFECTIVE_CFG" ]]; then
    if ! grep -qx "port ${PORT}" <<< "$EFFECTIVE_CFG" \
       || ! grep -qx "permitrootlogin no" <<< "$EFFECTIVE_CFG" \
       || ! grep -qx "passwordauthentication no" <<< "$EFFECTIVE_CFG"; then
        echo "错误: 检测到主配置中存在更高优先级的冲突项，加固规则未能完全生效！" >&2
        echo "请检查 /etc/ssh/sshd_config 中 Include 行之前是否存在旧配置。" >&2
        rollback
        exit 1
    fi
fi
echo "配置语法与生效项核对通过。"

# ========================================
# 6. 重启 SSH 服务并验证新端口监听
# ========================================
echo "[6/7] 正在重启 SSH 服务..."
SSH_SERVICE=""
if systemctl list-unit-files --type=service 2>/dev/null | awk '{print $1}' | grep -qx 'ssh.service'; then
    SSH_SERVICE="ssh.service"
elif systemctl list-unit-files --type=service 2>/dev/null | awk '{print $1}' | grep -qx 'sshd.service'; then
    SSH_SERVICE="sshd.service"
else
    echo "错误: 未找到 ssh.service 或 sshd.service。" >&2
    rollback
    exit 1
fi

# 若存在 Ubuntu/Debian 的 socket 激活，先关闭以免继续占用旧端口
if systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket 2>/dev/null || true
fi

if ! systemctl enable --now "$SSH_SERVICE" >/dev/null 2>&1 || ! systemctl restart "$SSH_SERVICE"; then
    echo "错误: 重启 ${SSH_SERVICE} 失败！" >&2
    rollback
    systemctl restart "$SSH_SERVICE" 2>/dev/null || true
    exit 1
fi

sleep 1
if ! systemctl is-active --quiet "$SSH_SERVICE" || ! is_port_in_use "$PORT"; then
    echo "错误: 服务未正常监听目标端口 ${PORT}，正在自动回滚！" >&2
    rollback
    systemctl restart "$SSH_SERVICE" 2>/dev/null || true
    exit 1
fi

# ========================================
# 7. 确认新服务已就绪后，再清理 root 公钥
# ========================================
if [[ "$KEEP_ROOT_KEYS" == "false" && -f /root/.ssh/authorized_keys ]]; then
    echo "[7/7] 正在清理 /root/.ssh/authorized_keys（原文件已备份至 ${BACKUP_DIR}）..."
    rm -f /root/.ssh/authorized_keys
else
    echo "[7/7] 跳过 root 公钥清理。"
fi

echo "====================================================="
echo "SSH 加固配置已完成！"
echo "  新 SSH 端口:   $PORT"
echo "  可用登录用户:  ${KEY_USERS[*]}"
echo "  测试连接命令:  ssh -p ${PORT} ${KEY_USERS[0]}@<服务器IP>"
echo "  配置备份目录:  $BACKUP_DIR"
echo ""
echo "重要提示：请先【不要关闭当前终端窗口】！"
echo "请新开一个终端测试用新端口和密钥登录；确认成功后再关闭当前会话。"
echo "====================================================="
