#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --- 日志函数（警告与错误统一走 stderr，避免污染命令替换输出）---
log_info()    { echo -e "\e[32m[INFO]\e[0m $*"; }
log_warn()    { echo -e "\e[33m[WARN]\e[0m $*" >&2; }
log_error()   { echo -e "\e[31m[ERROR]\e[0m $*" >&2; }
log_success() { echo -e "\e[36m[SUCCESS]\e[0m $*"; }

# 1. 权限检查
if [[ "$EUID" -ne 0 ]]; then
    log_error "权限不足！请使用 root 权限运行此脚本 (例如: sudo bash $0)"
    exit 1
fi

MANUAL_PORTS=()

usage() {
    local code="${1:-0}"
    cat << EOF
用法: $0 [选项]

选项:
  -p <端口>    手动指定要放行的 SSH 端口 (可重复使用；不指定则自动探测)
  -h           显示此帮助信息

示例:
  sudo bash $0                  # 自动探测 SSH 端口并配置 UFW
  sudo bash $0 -p 22222         # 手动指定放行 TCP 22222
EOF
    exit "$code"
}

validate_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

while getopts ":p:h" opt; do
    case "$opt" in
        p)
            if ! validate_port "$OPTARG"; then
                log_error "无效端口: $OPTARG（必须为 1-65535 之间的整数）"
                exit 1
            fi
            MANUAL_PORTS+=("$OPTARG")
            ;;
        h) usage 0 ;;
        :) log_error "选项 -$OPTARG 需要参数。"; usage 1 ;;
        \?) log_error "未知选项 -$OPTARG。"; usage 1 ;;
    esac
done

log_info "开始执行 UFW 防火墙自动化配置..."

# 2. 依赖检查与按需安装（apt-get update 最多执行一次）
APT_UPDATED=false

check_and_install() {
    local cmd="$1"
    local pkg="$2"

    if command -v "$cmd" >/dev/null 2>&1; then
        return 0
    fi

    log_warn "未检测到命令: ${cmd}，准备安装软件包: ${pkg} ..."
    if command -v apt-get >/dev/null 2>&1; then
        if [[ "$APT_UPDATED" == "false" ]]; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq
            APT_UPDATED=true
        fi
        if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg"; then
            log_success "依赖包 ${pkg} 安装成功。"
        else
            log_error "依赖包 ${pkg} 安装失败，请检查网络或软件源。"
            exit 1
        fi
    else
        log_error "未检测到 apt-get，请手动安装 ${pkg} 后重试。"
        exit 1
    fi
}

check_and_install ufw ufw
check_and_install ss iproute2

# 3. 多策略探测全部有效 SSH 端口（合并去重）
detect_ssh_ports() {
    local raw_ports=()
    local p

    # 策略 A: 正在监听的 sshd 进程端口
    while IFS= read -r p; do
        validate_port "$p" && raw_ports+=("$p")
    done < <(ss -H -tlnp 2>/dev/null | awk '/"sshd"/ { n = split($4, a, ":"); print a[n] }' || true)

    # 策略 B: 兼容 Ubuntu/Debian 的 ssh.socket 激活模式
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet ssh.socket 2>/dev/null; then
        while IFS= read -r p; do
            validate_port "$p" && raw_ports+=("$p")
        done < <(systemctl show -p Listen --value ssh.socket 2>/dev/null | awk '{ n = split($1, a, ":"); print a[n] }' || true)
    fi

    # 策略 C: sshd -T（自动解析 Include /etc/ssh/sshd_config.d/*.conf）
    if command -v sshd >/dev/null 2>&1; then
        mkdir -p /run/sshd 2>/dev/null || true
        while IFS= read -r p; do
            validate_port "$p" && raw_ports+=("$p")
        done < <(
            (sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || sshd -T 2>/dev/null || true) \
            | awk 'tolower($1)=="port" {print $2}'
        )
    fi

    # 策略 D: 前三者均为空时，直接扫描主配置与 drop-in 子目录
    if (( ${#raw_ports[@]} == 0 )); then
        local cfg_files=()
        [[ -f /etc/ssh/sshd_config ]] && cfg_files+=(/etc/ssh/sshd_config)
        shopt -s nullglob
        cfg_files+=(/etc/ssh/sshd_config.d/*.conf)
        shopt -u nullglob

        if (( ${#cfg_files[@]} > 0 )); then
            while IFS= read -r p; do
                validate_port "$p" && raw_ports+=("$p")
            done < <(grep -h -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' "${cfg_files[@]}" 2>/dev/null | awk '{print $2}' || true)
        fi
    fi

    # 策略 E: 兜底读取当前 SSH 连接的服务端端口
    if (( ${#raw_ports[@]} == 0 )) && [[ -n "${SSH_CONNECTION:-}" ]]; then
        p="$(awk '{print $4}' <<< "$SSH_CONNECTION" || true)"
        if validate_port "$p"; then
            log_warn "未能从服务状态或配置读取端口，回退使用当前 SSH 会话端口: ${p}"
            raw_ports+=("$p")
        fi
    fi

    # 最终兜底: 22
    if (( ${#raw_ports[@]} == 0 )); then
        log_warn "无法检测到 SSH 端口，回退至默认端口: 22"
        raw_ports+=(22)
    fi

    printf '%s\n' "${raw_ports[@]}" | sort -n -u
}

SSH_PORTS=()
if (( ${#MANUAL_PORTS[@]} > 0 )); then
    mapfile -t SSH_PORTS < <(printf '%s\n' "${MANUAL_PORTS[@]}" | sort -n -u)
    log_success "使用手动指定的 SSH 端口: ${SSH_PORTS[*]}"
else
    mapfile -t SSH_PORTS < <(detect_ssh_ports)
    log_success "检测到 SSH 端口: ${SSH_PORTS[*]}"
fi

# 若当前终端会话端口不在放行列表中，给出温和提醒（已建立连接一般不会立刻断开，但重连需用新端口）
if [[ -n "${SSH_CONNECTION:-}" ]]; then
    CURRENT_CONN_PORT="$(awk '{print $4}' <<< "$SSH_CONNECTION" || true)"
    if validate_port "$CURRENT_CONN_PORT" && ! printf '%s\n' "${SSH_PORTS[@]}" | grep -qx "$CURRENT_CONN_PORT"; then
        log_warn "当前终端连接端口为 ${CURRENT_CONN_PORT}，但本次放行的是 ${SSH_PORTS[*]}（若是刚修改完 SSH 端口则属正常，现有会话不会立即中断）。"
    fi
fi

# 4. 内核支持 IPv6 时，确保 /etc/default/ufw 开启了双栈过滤
if [[ -f /proc/net/if_inet6 && -f /etc/default/ufw ]]; then
    if grep -Eq '^[[:space:]]*IPV6=no' /etc/default/ufw; then
        log_warn "检测到系统支持 IPv6 但 UFW 未开启 IPv6 支持，正在自动启用 IPV6=yes ..."
        sed -i -E 's/^[[:space:]]*IPV6=.*/IPV6=yes/' /etc/default/ufw
    elif ! grep -Eq '^[[:space:]]*IPV6=' /etc/default/ufw; then
        echo 'IPV6=yes' >> /etc/default/ufw
    fi
fi

# 5. 写入 UFW 规则（先放行 SSH，再设定默认策略）
log_info "正在写入 UFW 规则..."
for port in "${SSH_PORTS[@]}"; do
    if ! ufw allow "${port}/tcp" comment "SSH" >/dev/null; then
        log_error "放行 ${port}/tcp 端口失败！"
        exit 1
    fi
done

if ! ufw default deny incoming >/dev/null || ! ufw default allow outgoing >/dev/null; then
    log_error "设置 UFW 默认策略失败！"
    exit 1
fi

# 6. 启用 UFW 与 systemd 开机自启
log_info "正在启用 UFW 防火墙与系统服务..."
if ! ufw --force enable >/dev/null; then
    log_error "UFW 启用失败！请检查内核 netfilter/iptables 模块或容器权限。"
    exit 1
fi

if command -v systemctl >/dev/null 2>&1; then
    if systemctl enable --now ufw >/dev/null 2>&1; then
        log_success "Systemd: ufw.service 已设为开机自启并运行。"
    else
        log_warn "Systemd 启用 ufw.service 失败（在部分容器环境中可忽略此提示）。"
    fi
fi

# 7. 输出最终状态
echo ""
log_success "UFW 防火墙配置已就绪！当前状态如下："
echo "------------------------------------------------"
ufw status verbose
echo "------------------------------------------------"
echo -e "\e[1;33m重要提醒：当前已放行的 SSH 端口为 【 ${SSH_PORTS[*]} 】，请先新开窗口验证连接后再关闭当前终端。\e[0m"
echo ""
