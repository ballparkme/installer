#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 1. 检查 root 权限
if [[ "$EUID" -ne 0 ]]; then
    echo "错误：请使用 root 权限运行 (sudo bash $0)" >&2
    exit 1
fi

# 2. 检查 rsyslog 与 logrotate 是否存在（Debian 12+ 默认仅使用 journald）
if [[ ! -x /usr/lib/rsyslog/rsyslog-rotate ]]; then
    echo "提示：未检测到 rsyslog (/usr/lib/rsyslog/rsyslog-rotate)，当前系统可能仅使用 systemd-journald，无需配置。"
    exit 0
fi

if ! command -v logrotate >/dev/null 2>&1; then
    echo "错误：未找到 logrotate 命令，请先安装。" >&2
    exit 1
fi

TARGET_CONF="/etc/logrotate.d/rsyslog"
BACKUP_DIR="/var/backups/logrotate"
BACKUP_FILE="${BACKUP_DIR}/rsyslog.bak.$(date +%Y%m%d_%H%M%S)"

# 3. 清理此前可能误留在 /etc/logrotate.d/ 下的 .bak 冲突文件
if [[ -f /etc/logrotate.d/rsyslog.bak ]]; then
    mkdir -p "$BACKUP_DIR"
    mv /etc/logrotate.d/rsyslog.bak "${BACKUP_DIR}/rsyslog.old.bak"
    echo "已将旧版冲突备份移出 /etc/logrotate.d/ -> ${BACKUP_DIR}/rsyslog.old.bak"
fi

# 4. 备份原配置到独立目录（不污染 /etc/logrotate.d/）
if [[ -f "$TARGET_CONF" ]]; then
    mkdir -p "$BACKUP_DIR"
    cp -a "$TARGET_CONF" "$BACKUP_FILE"
    echo "原配置已备份至: ${BACKUP_FILE}"
fi

# 5. 写入优化配置（去掉 delaycompress 使 rotate 1 真正压缩；补全常见 rsyslog 日志）
cat << 'EOF' > "$TARGET_CONF"
/var/log/syslog
/var/log/mail.log
/var/log/mail.info
/var/log/mail.warn
/var/log/mail.err
/var/log/kern.log
/var/log/auth.log
/var/log/daemon.log
/var/log/user.log
/var/log/cron.log
/var/log/messages
/var/log/debug
{
    size 20M
    rotate 1
    missingok
    notifempty
    compress
    sharedscripts
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate
    endscript
}
EOF

chown root:root "$TARGET_CONF"
chmod 644 "$TARGET_CONF"

# 6. 语法预检通过后再执行一次强制轮转
if ! logrotate -d "$TARGET_CONF" >/dev/null 2>&1; then
    echo "错误：logrotate 语法预检失败，正在回滚配置..." >&2
    [[ -f "$BACKUP_FILE" ]] && cp -a "$BACKUP_FILE" "$TARGET_CONF"
    exit 1
fi

logrotate -f "$TARGET_CONF"

echo "rsyslog 轮转配置已更新并完成一次强制轮转。"
echo "备份位置: ${BACKUP_FILE}"
