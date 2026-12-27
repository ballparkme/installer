#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 1. 检查 root 权限
if [[ "$EUID" -ne 0 ]]; then
    echo -e "\e[31m错误：此脚本需要修改 /etc 目录，请使用 sudo 或 root 账户运行。\e[0m" >&2
    exit 1
fi

# 2. 检查核心依赖
for cmd in logrotate zstd unzstd stat; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "\e[31m错误：未找到 ${cmd} 命令，请先安装对应软件包（如 apt install logrotate zstd）。\e[0m" >&2
        exit 1
    fi
done

ZSTD_BIN="$(command -v zstd)"
UNZSTD_BIN="$(command -v unzstd)"
mkdir -p /etc/logrotate.d

# 辅助函数：根据目标目录属主/属组生成 su 指令，避免 logrotate 因目录组写权限跳过轮转
detect_su_directive() {
    local dir="$1"
    local default_user="$2"
    local default_group="$3"

    if [[ -d "$dir" ]]; then
        local owner group
        owner="$(stat -c '%U' "$dir" 2>/dev/null || echo "$default_user")"
        group="$(stat -c '%G' "$dir" 2>/dev/null || echo "$default_group")"
        echo "    su ${owner} ${group}"
    elif [[ -n "$default_user" && -n "$default_group" ]]; then
        echo "    su ${default_user} ${default_group}"
    fi
}

# 辅助函数：写入后立即用 logrotate -d 验证语法
verify_config() {
    local target_file="$1"
    if logrotate -d "$target_file" >/dev/null 2>&1; then
        echo -e "\e[32m[OK]\e[0m 语法预检通过: ${target_file}"
    else
        echo -e "\e[33m[WARN]\e[0m 语法预检存在告警，请手动运行查看详情: logrotate -d ${target_file}" >&2
    fi
}

# 3. 定义写入函数
write_xray_config() {
    local target_file="/etc/logrotate.d/xray_logs"
    local su_line=""
    su_line="$(detect_su_directive "/var/log/xray" "" "")"

    echo -e "\e[34m[INFO]\e[0m 正在写入 Xray 日志轮转配置到 ${target_file}..."
    cat << EOF > "$target_file"
/var/log/xray/*.log {
${su_line:+${su_line}
}    daily
    rotate 100
    missingok
    notifempty
    compress
    compresscmd ${ZSTD_BIN}
    uncompresscmd ${UNZSTD_BIN}
    compressoptions -19 -T1
    compressext .zst
    delaycompress
    dateext
    dateyesterday
    dateformat -%Y-%m-%d-%H%M%S
    copytruncate
}
EOF
    chown root:root "$target_file"
    chmod 644 "$target_file"
    echo -e "\e[32m[SUCCESS]\e[0m Xray 配置写入完成 (root:root, 644)。"
    verify_config "$target_file"
}

write_mail_config() {
    local target_file="/etc/logrotate.d/mails_archive"
    local su_line=""
    su_line="$(detect_su_directive "/var/mail" "root" "mail")"

    echo -e "\e[34m[INFO]\e[0m 正在写入 Mail 日志轮转配置到 ${target_file}..."
    cat << EOF > "$target_file"
/var/mail/root /root/mbox {
${su_line:+${su_line}
}    daily
    rotate 60
    missingok
    notifempty
    compress
    compresscmd ${ZSTD_BIN}
    uncompresscmd ${UNZSTD_BIN}
    compressoptions -19 -T1
    compressext .zst
    delaycompress
    dateext
    dateyesterday
    dateformat -%Y-%m-%d-%H%M%S
    copytruncate
}
EOF
    chown root:root "$target_file"
    chmod 644 "$target_file"
    echo -e "\e[32m[SUCCESS]\e[0m Mail 配置写入完成 (root:root, 644)。"
    verify_config "$target_file"
}

# 4. 菜单与参数路由
usage() {
    cat << EOF
用法: $0 [选项]
  1    仅写入 Xray 规则 (/etc/logrotate.d/xray_logs)
  2    仅写入 Mail 规则 (/etc/logrotate.d/mails_archive)
  3    全部写入 (默认)
  -h   显示此帮助信息
EOF
    exit "${1:-0}"
}

run_action() {
    case "$1" in
        1)
            write_xray_config
            ;;
        2)
            write_mail_config
            ;;
        3)
            write_xray_config
            write_mail_config
            ;;
        *)
            echo -e "\e[31m错误：无效选项 '$1'，仅支持 1 / 2 / 3。\e[0m" >&2
            exit 1
            ;;
    esac
}

main() {
    local choice="${1:-}"

    if [[ -n "$choice" ]]; then
        case "$choice" in
            -h|--help) usage 0 ;;
            *) run_action "$choice" ;;
        esac
    else
        if [[ ! -t 0 ]]; then
            echo -e "\e[31m错误：非交互模式下请直接传入参数 1 / 2 / 3。\e[0m" >&2
            exit 1
        fi

        echo "======================================================"
        echo "          Logrotate 规则自动化配置脚本                "
        echo "======================================================"
        echo "请选择要配置的日志轮转规则："
        echo "  1) 仅写入 Xray 规则 (/etc/logrotate.d/xray_logs)"
        echo "  2) 仅写入 Mail 规则 (/etc/logrotate.d/mails_archive)"
        echo "  3) 全部写入 (默认)"
        echo "  0) 退出"
        echo "------------------------------------------------------"

        while true; do
            read -r -p "请输入选项 [0/1/2/3] (直接回车默认全选): " choice
            choice="${choice:-3}"
            if [[ "$choice" == "0" ]]; then
                echo "已退出。"
                exit 0
            elif [[ "$choice" =~ ^[1-3]$ ]]; then
                echo ""
                run_action "$choice"
                break
            else
                echo -e "\e[31m无效输入，请输入 0、1、2 或 3。\e[0m"
            fi
        done
    fi

    echo ""
    echo -e "\e[32m[DONE]\e[0m 任务结束！如需查看详细演习输出，可运行："
    echo "  sudo logrotate -d /etc/logrotate.d/xray_logs"
    echo "  sudo logrotate -d /etc/logrotate.d/mails_archive"
}

main "$@"
