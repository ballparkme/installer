#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if [[ "$EUID" -ne 0 ]]; then
    echo -e "\033[0;31m错误：请使用 root 权限运行 (sudo bash $0)\033[0m" >&2
    exit 1
fi

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

NOTIFY_SCRIPT="/usr/local/bin/login-notify.sh"
TG_SCRIPT="/usr/local/bin/mail-to-tg.sh"
CONF_DIR="/etc/login-notify"
CONF_FILE="${CONF_DIR}/telegram.env"
ALIAS_NAME="login-alert"
PAM_RULE="session optional pam_exec.so quiet ${NOTIFY_SCRIPT}"
MANAGED_PAM_FILES=(
    /etc/pam.d/common-session
    /etc/pam.d/sshd
    /etc/pam.d/login
    /etc/pam.d/su
    /etc/pam.d/su-l
    /etc/pam.d/sudo-i
    /etc/pam.d/sudo
)

usage() {
    cat << EOF
用法: $0 [选项]

选项:
  1, --install      部署或更新 Telegram PAM 登录与提权监控
  2, --uninstall    卸载监控配置（移除 PAM 规则、邮件别名、脚本与凭证）
  -h, --help        显示此帮助信息

环境变量（可选，适用于非交互部署）:
  TG_BOT_TOKEN      Telegram Bot Token
  TG_CHAT_ID        Telegram Chat ID
  SERVICE_CHOICES   监控服务序号（如 "1 2 3 4"）

示例:
  sudo bash $0              # 进入交互菜单
  sudo bash $0 2            # 非交互卸载（保留 postfix）
EOF
    exit "${1:-0}"
}

clean_pam_rules() {
    local f cleaned=0
    for f in "${MANAGED_PAM_FILES[@]}"; do
        if [[ -f "$f" ]] && grep -qF "$NOTIFY_SCRIPT" "$f"; then
            sed -i "\|${NOTIFY_SCRIPT}|d" "$f"
            echo "  已移除 PAM 规则: ${f}"
            cleaned=1
        fi
    done
    return 0
}

# ================= 选项 1：部署 / 更新监控 =================
deploy_monitor() {
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${RED}错误：当前脚本仅适用于 Debian / Ubuntu (apt-get) 系统。${NC}" >&2
        exit 1
    fi

    echo -e "${CYAN}=================================================${NC}"
    echo -e "${GREEN}    Telegram PAM 登录与提权监控 - 自动化部署     ${NC}"
    echo -e "${CYAN}=================================================${NC}\n"

    # 1. 获取并校验凭证
    local tg_bot_token="${TG_BOT_TOKEN:-}"
    local tg_chat_id="${TG_CHAT_ID:-}"

    while true; do
        if [[ -z "$tg_bot_token" ]]; then
            [[ -t 0 ]] || { echo -e "${RED}错误：非交互模式下请通过环境变量 TG_BOT_TOKEN 传入 Token。${NC}" >&2; exit 1; }
            printf '%b' "${YELLOW}[1/3] 请输入 Telegram Bot Token (格式 123456:ABC...): ${NC}"
            read -r tg_bot_token
        fi
        if [[ "$tg_bot_token" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; then
            break
        fi
        echo -e "${RED}Token 格式无效，请重新输入。${NC}"
        tg_bot_token=""
    done

    while true; do
        if [[ -z "$tg_chat_id" ]]; then
            [[ -t 0 ]] || { echo -e "${RED}错误：非交互模式下请通过环境变量 TG_CHAT_ID 传入 Chat ID。${NC}" >&2; exit 1; }
            printf '%b' "${YELLOW}[2/3] 请输入 Telegram Chat ID (例如 123456789 或 -100...): ${NC}"
            read -r tg_chat_id
        fi
        if [[ "$tg_chat_id" =~ ^-?[0-9]+$ ]]; then
            break
        fi
        echo -e "${RED}Chat ID 必须为纯数字（群组可带负号），请重新输入。${NC}"
        tg_chat_id=""
    done

    # 2. 选择监控服务
    echo -e "\n${CYAN}[3/3] 请选择需要监控的服务 (输入数字序号，多个选项用空格分隔):${NC}"
    echo -e "  ${GREEN}1)${NC} sshd      (SSH 远程登录)"
    echo -e "  ${GREEN}2)${NC} login     (本地 TTY 终端登录)"
    echo -e "  ${GREEN}3)${NC} su        (切换用户身份 su / su -)"
    echo -e "  ${GREEN}4)${NC} sudo-i    (交互式提权 sudo -i)"
    echo -e "  ${RED}5)${NC} sudo-all  (${YELLOW}偏执狂模式: 监控所有单次 sudo 命令${NC})"
    echo -e "${CYAN}提示: 直接回车默认监控 1 2 3 4。${NC}"

    local service_choices="${SERVICE_CHOICES:-}"
    if [[ -z "$service_choices" && -t 0 ]]; then
        read -r -p "您的选择 [默认: 1 2 3 4]: " service_choices
    fi
    service_choices="${service_choices:-1 2 3 4}"

    local -A svc_seen=()
    local selected_services=()
    local mount_sshd=false mount_login=false mount_su=false mount_sudo_i=false mount_sudo=false
    local choice s

    for choice in $service_choices; do
        case "$choice" in
            1)
                mount_sshd=true
                for s in sshd; do [[ -n "${svc_seen[$s]:-}" ]] || { svc_seen[$s]=1; selected_services+=("$s"); }; done
                ;;
            2)
                mount_login=true
                for s in login; do [[ -n "${svc_seen[$s]:-}" ]] || { svc_seen[$s]=1; selected_services+=("$s"); }; done
                ;;
            3)
                mount_su=true
                for s in su su-l; do [[ -n "${svc_seen[$s]:-}" ]] || { svc_seen[$s]=1; selected_services+=("$s"); }; done
                ;;
            4)
                mount_sudo_i=true
                for s in sudo-i; do [[ -n "${svc_seen[$s]:-}" ]] || { svc_seen[$s]=1; selected_services+=("$s"); }; done
                ;;
            5)
                mount_sudo=true
                for s in sudo; do [[ -n "${svc_seen[$s]:-}" ]] || { svc_seen[$s]=1; selected_services+=("$s"); }; done
                ;;
            *)
                echo -e "${YELLOW}忽略无效选项: ${choice}${NC}"
                ;;
        esac
    done

    if (( ${#selected_services[@]} == 0 )); then
        selected_services=(sshd login su su-l sudo-i)
        mount_sshd=true
        mount_login=true
        mount_su=true
        mount_sudo_i=true
    fi

    local services
    services="$(IFS="|"; echo "${selected_services[*]}")"
    echo -e "\n${GREEN}配置确认：将监控以下服务 -> [ ${services} ]${NC}\n"

    # 3. 安装 Postfix 与 curl
    echo "[1/6] 安装并启动 Postfix 与 curl..."
    local mailname
    mailname="$(hostname -f 2>/dev/null || uname -n)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    if ! dpkg -s postfix >/dev/null 2>&1; then
        echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections
        echo "postfix postfix/mailname string ${mailname}" | debconf-set-selections
    fi
    apt-get install -y -qq postfix curl
    systemctl enable --now postfix >/dev/null 2>&1 || true

    local postfix_user postfix_grp
    postfix_user="$(postconf -h default_privs 2>/dev/null || echo nobody)"
    postfix_grp="$(id -gn "$postfix_user" 2>/dev/null || echo nogroup)"

    # 4. 写入独立凭证文件
    echo "[2/6] 写入独立凭证文件 (${CONF_FILE})..."
    install -d -m 0750 -o root -g "$postfix_grp" "$CONF_DIR"
    printf 'TG_BOT_TOKEN=%q\nTG_CHAT_ID=%q\n' "$tg_bot_token" "$tg_chat_id" > "$CONF_FILE"
    chown "${postfix_user}:${postfix_grp}" "$CONF_FILE"
    chmod 0600 "$CONF_FILE"

    # 5. 创建 PAM 触发脚本
    echo "[3/6] 创建/更新 PAM 触发脚本 (${NOTIFY_SCRIPT})..."
    cat << EOF > "$NOTIFY_SCRIPT"
#!/usr/bin/env bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
MONITOR_SERVICES="${services}"
ALIAS_NAME="${ALIAS_NAME}"
EOF

    cat << 'EOF' >> "$NOTIFY_SCRIPT"
# 仅在会话建立时触发；全程静默并保证返回 0，避免干扰 scp/sftp/rsync
[[ "${PAM_TYPE:-}" == "open_session" ]] || exit 0
[[ "|${MONITOR_SERVICES}|" == *"|${PAM_SERVICE:-}|"* ]] || exit 0

{
    HOST_SHORT="$(uname -n)"
    HOST_FQDN="$(hostname -f 2>/dev/null || echo "$HOST_SHORT")"

    if [[ -n "${PAM_RUSER:-}" && "$PAM_RUSER" != "${PAM_USER:-}" ]]; then
        USER_INFO="${PAM_RUSER} -> ${PAM_USER}"
    else
        USER_INFO="${PAM_USER:-unknown}"
    fi

    SOURCE_INFO="${PAM_RHOST:-${PAM_TTY:-unknown}}"
    NOW_TIME="$(date '+%Y-%m-%d %H:%M:%S %Z')"

    /usr/sbin/sendmail -oi -- "$ALIAS_NAME" << MAIL_EOF
To: ${ALIAS_NAME}
Subject: [Login Alert] ${PAM_USER:-unknown}@${HOST_SHORT} via ${PAM_SERVICE:-unknown}
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8
Content-Transfer-Encoding: 8bit

主机: ${HOST_FQDN}
用户: ${USER_INFO}
来源: ${SOURCE_INFO}
时间: ${NOW_TIME}
服务: ${PAM_SERVICE:-unknown}
MAIL_EOF
} >/dev/null 2>&1 || true

exit 0
EOF
    chmod 0755 "$NOTIFY_SCRIPT"

    # 6. 创建 Telegram 转发脚本
    echo "[4/6] 创建/更新 Telegram 转发脚本 (${TG_SCRIPT})..."
    cat << EOF > "$TG_SCRIPT"
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

CONF_FILE="${CONF_FILE}"
EOF

    cat << 'EOF' >> "$TG_SCRIPT"
if [[ ! -r "$CONF_FILE" ]]; then
    logger -t mail-to-tg -p mail.err "Cannot read config file: $CONF_FILE" 2>/dev/null || true
    exit 75
fi

# shellcheck source=/dev/null
source "$CONF_FILE"

# 提取空行之后的纯邮件正文（兼容 mawk/gawk）
CONTENT="$(tr -d '\r' | awk 'in_body {print} !in_body && /^$/ {in_body=1}')"

if [[ -z "${CONTENT//[[:space:]]/}" ]]; then
    exit 0
fi

if (( ${#CONTENT} > 3900 )); then
    CONTENT="${CONTENT:0:3900}"$'\n...[TRUNCATED]'
fi

HTTP_STATUS="$(curl -sS --connect-timeout 10 --max-time 20 \
    -o /dev/null -w '%{http_code}' \
    -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT_ID}" \
    --data-urlencode "text=${CONTENT}" 2>/dev/null || true)"

if [[ "$HTTP_STATUS" == "200" ]]; then
    exit 0
fi

# 永久性 4xx（非 429 限流）记录日志并丢弃，避免坏凭证反复堆积队列；其余均返回 75 交由 Postfix 重试
if [[ "$HTTP_STATUS" =~ ^4[0-9]{2}$ && "$HTTP_STATUS" != "429" ]]; then
    logger -t mail-to-tg -p mail.err "Telegram API permanent error (HTTP ${HTTP_STATUS}), dropping message." 2>/dev/null || true
    exit 0
fi

logger -t mail-to-tg -p mail.warning "Telegram API temporary error (HTTP ${HTTP_STATUS:-000}), deferring via Postfix queue." 2>/dev/null || true
exit 75
EOF
    chown root:root "$TG_SCRIPT"
    chmod 0755 "$TG_SCRIPT"

    # 7. 配置专用邮件别名
    echo "[5/6] 配置专用本地邮件别名 (${ALIAS_NAME})..."
    touch /etc/aliases

    if grep -Eq '^root:[[:space:]]*\\root,[[:space:]]*"\|/usr/local/bin/mail-to-tg\.sh"$' /etc/aliases; then
        sed -i '\|^root:[[:space:]]*\\root,[[:space:]]*"|/usr/local/bin/mail-to-tg\.sh"$|d' /etc/aliases
        echo -e "${GREEN}已清理旧版挂载在 root 别名上的重复转发规则。${NC}"
    fi

    sed -i "/^${ALIAS_NAME}:/d" /etc/aliases
    printf '%s: "|%s"\n' "$ALIAS_NAME" "$TG_SCRIPT" >> /etc/aliases
    newaliases

    # 8. 精准挂载到独立 PAM 服务文件
    echo "[6/6] 正在精准配置 PAM 服务挂载..."
    clean_pam_rules

    mount_pam_file() {
        local pam_file="$1"
        if [[ -f "$pam_file" ]]; then
            printf '%s\n' "$PAM_RULE" >> "$pam_file"
            echo "  已挂载: ${pam_file}"
        else
            echo -e "${YELLOW}  跳过: 未找到 ${pam_file}（对应服务可能未安装）${NC}"
        fi
    }

    [[ "$mount_sshd" == true ]]  && mount_pam_file /etc/pam.d/sshd
    [[ "$mount_login" == true ]] && mount_pam_file /etc/pam.d/login

    if [[ "$mount_su" == true ]]; then
        mount_pam_file /etc/pam.d/su
        if [[ -f /etc/pam.d/su-l ]] && ! grep -Eq '^[[:space:]]*@include[[:space:]]+su([[:space:]]|$)' /etc/pam.d/su-l; then
            mount_pam_file /etc/pam.d/su-l
        fi
    fi

    [[ "$mount_sudo" == true ]] && mount_pam_file /etc/pam.d/sudo

    if [[ "$mount_sudo_i" == true ]]; then
        if [[ "$mount_sudo" == true && -f /etc/pam.d/sudo-i ]] && grep -Eq '^[[:space:]]*@include[[:space:]]+sudo([[:space:]]|$)' /etc/pam.d/sudo-i; then
            echo "  已覆盖: /etc/pam.d/sudo-i (通过 @include sudo 继承)"
        else
            mount_pam_file /etc/pam.d/sudo-i
        fi
    fi

    if [[ "$mount_sudo" == true ]]; then
        echo -e "${RED}注意：已开启偏执狂模式，任何单次 sudo 命令都将触发报警。${NC}"
    fi

    # 9. 端到端链路测试
    echo -e "\n正在通过 Postfix 队列发送一条测试通知..."
    /usr/sbin/sendmail -oi -- "$ALIAS_NAME" << TEST_EOF
To: ${ALIAS_NAME}
Subject: [Login Alert] Deployment Test
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8
Content-Transfer-Encoding: 8bit

主机: ${mailname}
状态: Telegram PAM 登录监控部署成功 (测试消息)
监控: ${services}
时间: $(date '+%Y-%m-%d %H:%M:%S %Z')
TEST_EOF

    echo -e "\n${GREEN}部署完成！请检查 Telegram 是否收到测试消息。${NC}"
    echo "排查命令："
    echo "  查看待重试队列:  postqueue -p"
    echo "  查看投递日志:    journalctl -u postfix -t mail-to-tg -n 30 --no-pager"
}

# ================= 选项 2：彻底卸载监控配置 =================
uninstall_monitor() {
    local interactive_mode="${1:-true}"

    echo -e "${YELLOW}=================================================${NC}"
    echo -e "${YELLOW}    卸载 Telegram PAM 登录与提权监控             ${NC}"
    echo -e "${YELLOW}=================================================${NC}"

    echo "[1/3] 清理 PAM 挂载规则..."
    clean_pam_rules

    echo "[2/3] 删除监控脚本与凭证文件..."
    local f
    for f in "$NOTIFY_SCRIPT" "$TG_SCRIPT" "$CONF_FILE"; do
        if [[ -e "$f" ]]; then
            rm -f "$f"
            echo "  已删除: ${f}"
        fi
    done
    if [[ -d "$CONF_DIR" ]]; then
        rmdir "$CONF_DIR" 2>/dev/null && echo "  已删除空目录: ${CONF_DIR}" || true
    fi

    echo "[3/3] 清理本地邮件别名..."
    if [[ -f /etc/aliases ]]; then
        local alias_changed=false
        if grep -Eq "^${ALIAS_NAME}:" /etc/aliases; then
            sed -i "/^${ALIAS_NAME}:/d" /etc/aliases
            echo "  已移除别名: ${ALIAS_NAME}"
            alias_changed=true
        fi
        if grep -Eq '^root:[[:space:]]*\\root,[[:space:]]*"\|/usr/local/bin/mail-to-tg\.sh"$' /etc/aliases; then
            sed -i '\|^root:[[:space:]]*\\root,[[:space:]]*"|/usr/local/bin/mail-to-tg\.sh"$|d' /etc/aliases
            echo "  已移除旧版 root 转发别名"
            alias_changed=true
        fi
        if [[ "$alias_changed" == true ]] && command -v newaliases >/dev/null 2>&1; then
            newaliases
        fi
    fi

    if [[ "$interactive_mode" == "true" && -t 0 ]] && dpkg -s postfix >/dev/null 2>&1; then
        echo ""
        read -r -p "是否同时卸载 postfix 软件包？(若系统其他服务依赖本地发信请选 N) [y/N]: " remove_postfix
        if [[ "${remove_postfix:-N}" =~ ^[Yy]$ ]]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get purge -y postfix || true
            apt-get autoremove -y || true
            echo -e "${GREEN}已卸载 postfix。${NC}"
        else
            echo "已保留 postfix 软件包。"
        fi
    fi

    echo -e "\n${GREEN}卸载完成！所有 PAM 监控规则、脚本与凭证均已清理。${NC}"
}

# ================= 菜单与入口路由 =================
show_menu() {
    echo -e "${CYAN}=================================================${NC}"
    echo -e "${GREEN}    Telegram PAM 登录与提权监控管理工具          ${NC}"
    echo -e "${CYAN}=================================================${NC}"
    echo -e "  ${GREEN}1)${NC} 部署 / 更新监控配置"
    echo -e "  ${RED}2)${NC} 卸载监控配置（移除全部规则、脚本与凭证）"
    echo -e "  ${YELLOW}0)${NC} 退出"
    echo -e "${CYAN}=================================================${NC}"
}

main() {
    local action="${1:-}"

    if [[ -n "$action" ]]; then
        case "$action" in
            1|--install)   deploy_monitor ;;
            2|--uninstall) uninstall_monitor "false" ;;
            -h|--help)     usage 0 ;;
            *)
                echo -e "${RED}错误：未知参数 '${action}'${NC}" >&2
                usage 1
                ;;
        esac
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo -e "${RED}错误：非交互模式下请通过参数指定操作，例如: sudo bash $0 1 或 sudo bash $0 2${NC}" >&2
        exit 1
    fi

    while true; do
        show_menu
        read -r -p "请选择操作 [0-2]: " menu_choice
        case "$menu_choice" in
            1) deploy_monitor; break ;;
            2) uninstall_monitor "true"; break ;;
            0) echo "已退出。"; exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0、1 或 2。${NC}\n" ;;
        esac
    done
}

main "$@"
