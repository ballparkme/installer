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

TG_SCRIPT="/usr/local/bin/rkhunter-to-tg.sh"
CONF_DIR="/etc/rkhunter-notify"
CONF_FILE="${CONF_DIR}/telegram.env"
RKHUNTER_DEFAULT="/etc/default/rkhunter"
RKHUNTER_LOCAL="/etc/rkhunter.conf.local"
ALIAS_NAME="rkhunter-alert"

usage() {
    cat << EOF
用法: $0 [选项]

选项:
  1, --install      部署或更新 RKHunter Telegram 转发
  2, --uninstall    卸载转发脚本、别名与自定义配置（保留 rkhunter 与 postfix）
  -h, --help        显示帮助信息

环境变量（可选，适用于非交互部署）:
  TG_BOT_TOKEN      Telegram Bot Token
  TG_CHAT_ID        Telegram Chat ID
EOF
    exit "${1:-0}"
}

# 幂等写入 KEY="VALUE" 到 /etc/default/rkhunter
set_kv() {
    local file="$1" key="$2" val="$3"
    if grep -Eq "^#*[[:space:]]*${key}=" "$file"; then
        sed -i -E "s|^#*[[:space:]]*${key}=.*|${key}=\"${val}\"|" "$file"
    else
        printf '%s="%s"\n' "$key" "$val" >> "$file"
    fi
}

# ================= 选项 1：部署 / 更新 =================
deploy_rkhunter_tg() {
    if ! command -v apt-get >/dev/null 2>&1; then
        echo -e "${RED}错误：当前脚本仅适用于 Debian / Ubuntu (apt-get) 系统。${NC}" >&2
        exit 1
    fi

    echo -e "${CYAN}=================================================${NC}"
    echo -e "${GREEN}    RKHunter 扫描报告 Telegram 转发 - 自动化部署  ${NC}"
    echo -e "${CYAN}=================================================${NC}\n"

    # 1. 获取并校验 Telegram 凭证
    local tg_bot_token="${TG_BOT_TOKEN:-}"
    local tg_chat_id="${TG_CHAT_ID:-}"

    while true; do
        if [[ -z "$tg_bot_token" ]]; then
            [[ -t 0 ]] || { echo -e "${RED}错误：非交互模式下请通过环境变量 TG_BOT_TOKEN 传入 Token。${NC}" >&2; exit 1; }
            printf '%b' "${YELLOW}[1/2] 请输入 Telegram Bot Token (格式 123456:ABC...): ${NC}"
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
            printf '%b' "${YELLOW}[2/2] 请输入 Telegram Chat ID (例如 123456789 或 -100...): ${NC}"
            read -r tg_chat_id
        fi
        if [[ "$tg_chat_id" =~ ^-?[0-9]+$ ]]; then
            break
        fi
        echo -e "${RED}Chat ID 必须为纯数字（群组可带负号），请重新输入。${NC}"
        tg_chat_id=""
    done

    # 2. 安装依赖（rkhunter 的 cron 脚本依赖 mail 命令，因此保留 mailutils）
    echo -e "\n${CYAN}[1/6] 更新软件源并安装依赖 (postfix, mailutils, curl, rkhunter)...${NC}"
    local mailname
    mailname="$(hostname -f 2>/dev/null || uname -n)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    if ! dpkg -s postfix >/dev/null 2>&1; then
        echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections
        echo "postfix postfix/mailname string ${mailname}" | debconf-set-selections
    fi
    apt-get install -y -qq postfix mailutils curl rkhunter
    systemctl enable --now postfix >/dev/null 2>&1 || true

    local postfix_user postfix_grp
    postfix_user="$(postconf -h default_privs 2>/dev/null || echo nobody)"
    postfix_grp="$(id -gn "$postfix_user" 2>/dev/null || echo nogroup)"

    # 3. 写入分离的凭证文件
    echo -e "${CYAN}[2/6] 写入独立凭证文件 (${CONF_FILE})...${NC}"
    install -d -m 0750 -o root -g "$postfix_grp" "$CONF_DIR"
    printf 'TG_BOT_TOKEN=%q\nTG_CHAT_ID=%q\n' "$tg_bot_token" "$tg_chat_id" > "$CONF_FILE"
    chown "${postfix_user}:${postfix_grp}" "$CONF_FILE"
    chmod 0600 "$CONF_FILE"

    # 4. 配置 /etc/default/rkhunter（指向专用别名，避免污染 root 邮箱）
    echo -e "${CYAN}[3/6] 配置 RKHunter 运行参数 (${RKHUNTER_DEFAULT})...${NC}"
    touch "$RKHUNTER_DEFAULT"
    set_kv "$RKHUNTER_DEFAULT" "CRON_DAILY_RUN" "true"
    set_kv "$RKHUNTER_DEFAULT" "CRON_DB_UPDATE" "true"
    set_kv "$RKHUNTER_DEFAULT" "DB_UPDATE_EMAIL" "false"
    set_kv "$RKHUNTER_DEFAULT" "REPORT_EMAIL" "$ALIAS_NAME"
    set_kv "$RKHUNTER_DEFAULT" "APT_AUTOGEN" "true"
    set_kv "$RKHUNTER_DEFAULT" "NICE" "10"
    set_kv "$RKHUNTER_DEFAULT" "RUN_CHECK_ON_BATTERY" "true"

    # 5. 写入本地规则并初始化属性数据库
    echo -e "${CYAN}[4/6] 写入 RKHunter 本地配置 (${RKHUNTER_LOCAL}) 并更新属性库...${NC}"
cat << 'EOF' > "$RKHUNTER_LOCAL"
UPDATE_MIRRORS=1
MIRRORS_MODE=0
WEB_CMD=""
ALLOWHIDDENFILE=/etc/.updated
ALLOW_SSH_ROOT_USER=no
EOF

# 若当前为 LXC 或已存在 02 创建的 PVE 忽略标记，自动加入白名单
for pve_flag in /etc/.pve-ignore.hostname /etc/.pve-ignore.hosts; do
    if [[ -e "$pve_flag" ]]; then
        echo "ALLOWHIDDENFILE=${pve_flag}" >> "$RKHUNTER_LOCAL"
    fi
done
    rkhunter --propupd >/dev/null 2>&1 || true

    # 6. 创建 Telegram 转发脚本（HTML 转义 + URL 编码 + 超时 + Postfix 队列重试）
    echo -e "${CYAN}[5/6] 创建/更新 Telegram 转发脚本 (${TG_SCRIPT})...${NC}"
    cat << EOF > "$TG_SCRIPT"
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

CONF_FILE="${CONF_FILE}"
EOF

    cat << 'EOF' >> "$TG_SCRIPT"
if [[ ! -r "$CONF_FILE" ]]; then
    logger -t rkhunter-to-tg -p mail.err "Cannot read config file: $CONF_FILE" 2>/dev/null || true
    exit 75
fi

# shellcheck source=/dev/null
source "$CONF_FILE"

html_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

FULL_MAIL="$(tr -d '\r')"

# 提取 Subject 与正文（空行之后）
SUBJECT="$(printf '%s\n' "$FULL_MAIL" | awk 'BEGIN{IGNORECASE=1} /^Subject:/ {sub(/^Subject:[[:space:]]*/, ""); print; exit}')"
BODY="$(printf '%s\n' "$FULL_MAIL" | awk 'in_body {print} !in_body && /^$/ {in_body=1}')"

if [[ -z "${BODY//[[:space:]]/}" ]]; then
    exit 0
fi

WARNINGS="$(printf '%s\n' "$BODY" | grep -i 'Warning:' || true)"
SUMMARY="$(printf '%s\n' "$BODY" | sed -n '/System checks summary/,$p' || true)"

# 若未匹配到固定摘要段落（例如测试邮件或异常报错），则直接转发正文前段
FALLBACK_BODY=""
if [[ -z "$WARNINGS" && -z "$SUMMARY" ]]; then
    FALLBACK_BODY="$BODY"
    if (( ${#FALLBACK_BODY} > 2500 )); then
        FALLBACK_BODY="${FALLBACK_BODY:0:2500}"$'\n... [TRUNCATED]'
    fi
fi

if (( ${#WARNINGS} > 1400 )); then
    WARNINGS="${WARNINGS:0:1400}"$'\n... [WARNINGS TRUNCATED]'
fi
if (( ${#SUMMARY} > 1400 )); then
    SUMMARY="${SUMMARY:0:1400}"$'\n... [SUMMARY TRUNCATED]'
fi

HOST_ESC="$(html_escape "$(hostname -f 2>/dev/null || uname -n)")"
SUBJ_ESC="$(html_escape "${SUBJECT:-rkhunter report}")"

CONTENT="<b>[rkhunter 扫描报告]</b>"$'\n'
CONTENT+="<b>主机:</b> ${HOST_ESC}"$'\n'
CONTENT+="<b>主题:</b> ${SUBJ_ESC}"$'\n'

if [[ -n "$WARNINGS" ]]; then
    CONTENT+=$'\n'"<b>发现警告:</b>"$'\n'"<pre>$(html_escape "$WARNINGS")</pre>"$'\n'
fi

if [[ -n "$SUMMARY" ]]; then
    CONTENT+=$'\n'"<b>扫描总结:</b>"$'\n'"<pre>$(html_escape "$SUMMARY")</pre>"$'\n'
fi

if [[ -n "$FALLBACK_BODY" ]]; then
    CONTENT+=$'\n'"<pre>$(html_escape "$FALLBACK_BODY")</pre>"$'\n'
fi

HTTP_STATUS="$(curl -sS --connect-timeout 10 --max-time 20 \
    -o /dev/null -w '%{http_code}' \
    -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT_ID}" \
    --data-urlencode "parse_mode=HTML" \
    --data-urlencode "text=${CONTENT}" 2>/dev/null || true)"

if [[ "$HTTP_STATUS" == "200" ]]; then
    exit 0
fi

if [[ "$HTTP_STATUS" =~ ^4[0-9]{2}$ && "$HTTP_STATUS" != "429" ]]; then
    logger -t rkhunter-to-tg -p mail.err "Telegram API permanent error (HTTP ${HTTP_STATUS}), dropping message." 2>/dev/null || true
    exit 0
fi

logger -t rkhunter-to-tg -p mail.warning "Telegram API temporary error (HTTP ${HTTP_STATUS:-000}), deferring via Postfix queue." 2>/dev/null || true
exit 75
EOF
    chown root:root "$TG_SCRIPT"
    chmod 0755 "$TG_SCRIPT"

    # 7. 配置专用本地邮件别名（同时清理旧版挂在 root 上的片段）
    echo -e "${CYAN}[6/6] 配置专用本地邮件别名 (${ALIAS_NAME})...${NC}"
    touch /etc/aliases

    # 清理旧版 V2 可能挂载在 root 行上的管道引用
    sed -i 's/,[[:space:]]*"|\/usr\/local\/bin\/rkhunter-to-tg\.sh"//g' /etc/aliases
    sed -i 's/,[[:space:]]*|\/usr\/local\/bin\/rkhunter-to-tg\.sh//g' /etc/aliases
    sed -i "/^${ALIAS_NAME}:/d" /etc/aliases

    printf '%s: "|%s"\n' "$ALIAS_NAME" "$TG_SCRIPT" >> /etc/aliases
    newaliases

    # 8. 端到端链路测试
    echo -e "\n正在通过 Postfix 队列发送一条测试报告..."
    /usr/sbin/sendmail -oi -- "$ALIAS_NAME" << TEST_EOF
To: ${ALIAS_NAME}
Subject: [rkhunter] Deployment Test on ${mailname}
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8
Content-Transfer-Encoding: 8bit

System checks summary
=====================
状态: RKHunter Telegram 转发链路测试成功 (<HTML & 编码校验通过>)
时间: $(date '+%Y-%m-%d %H:%M:%S %Z')
TEST_EOF

    echo -e "\n${GREEN}部署完成！请检查 Telegram 是否收到测试消息。${NC}"
    echo "常用命令："
    echo "  手动触发扫描测试:  sudo /etc/cron.daily/rkhunter"
    echo "  查看 Postfix 队列: postqueue -p"
    echo "  查看转发日志:      journalctl -u postfix -t rkhunter-to-tg -n 30 --no-pager"
}

# ================= 选项 2：卸载 =================
uninstall_rkhunter_tg() {
    echo -e "${YELLOW}=================================================${NC}"
    echo -e "${YELLOW}    卸载 RKHunter Telegram 转发配置              ${NC}"
    echo -e "${YELLOW}=================================================${NC}"

    rm -f "$TG_SCRIPT" "$CONF_FILE"
    rmdir "$CONF_DIR" 2>/dev/null || true
    echo "  已清理转发脚本与凭证文件"

    if [[ -f /etc/aliases ]]; then
        sed -i 's/,[[:space:]]*"|\/usr\/local\/bin\/rkhunter-to-tg\.sh"//g' /etc/aliases
        sed -i 's/,[[:space:]]*|\/usr\/local\/bin\/rkhunter-to-tg\.sh//g' /etc/aliases
        sed -i "/^${ALIAS_NAME}:/d" /etc/aliases
        command -v newaliases >/dev/null 2>&1 && newaliases
        echo "  已清理 /etc/aliases 中的转发别名"
    fi

    if [[ -f "$RKHUNTER_DEFAULT" ]]; then
        set_kv "$RKHUNTER_DEFAULT" "REPORT_EMAIL" "root"
        echo "  已将 ${RKHUNTER_DEFAULT} 中的 REPORT_EMAIL 恢复为 root"
    fi

    echo -e "\n${GREEN}卸载完成（已保留 rkhunter 与 postfix 软件包）。${NC}"
}

# ================= 菜单与入口路由 =================
show_menu() {
    echo -e "${CYAN}=================================================${NC}"
    echo -e "${GREEN}    RKHunter Telegram 转发管理工具               ${NC}"
    echo -e "${CYAN}=================================================${NC}"
    echo -e "  ${GREEN}1)${NC} 部署 / 更新 RKHunter Telegram 转发"
    echo -e "  ${RED}2)${NC} 卸载转发配置"
    echo -e "  ${YELLOW}0)${NC} 退出"
    echo -e "${CYAN}=================================================${NC}"
}

main() {
    local action="${1:-}"

    if [[ -n "$action" ]]; then
        case "$action" in
            1|--install)   deploy_rkhunter_tg ;;
            2|--uninstall) uninstall_rkhunter_tg ;;
            -h|--help)     usage 0 ;;
            *) echo -e "${RED}错误：未知参数 '${action}'${NC}" >&2; usage 1 ;;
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
            1) deploy_rkhunter_tg; break ;;
            2) uninstall_rkhunter_tg; break ;;
            0) echo "已退出。"; exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0、1 或 2。${NC}\n" ;;
        esac
    done
}

main "$@"
