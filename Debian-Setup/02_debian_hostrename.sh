#!/usr/bin/env bash
set -euo pipefail

# 1. 检查 root 权限
if [[ "$EUID" -ne 0 ]]; then
    echo "错误: 请使用 root 权限或 sudo 运行此脚本。" >&2
    exit 1
fi

# 2. 安全防护：拦截 Proxmox VE 宿主机，避免破坏集群与 /etc/pve 映射
if command -v pveversion >/dev/null 2>&1 || [[ -d /etc/pve ]]; then
    echo "错误: 检测到当前为 Proxmox VE 宿主机。" >&2
    echo "PVE 宿主机不应通过本脚本直接修改主机名或写入 127.0.1.1，已终止操作。" >&2
    exit 1
fi

OLD_HOSTNAME="$(uname -n)"

echo "=================================================="
echo "  主机名修改与 /etc/hosts 自愈工具"
echo "=================================================="

# 3. 支持参数非交互运行 或 终端交互输入
if [[ -n "${1:-}" ]]; then
    NEW_HOSTNAME="$1"
    echo "使用传入参数作为新主机名: $NEW_HOSTNAME"
elif [[ -t 0 ]]; then
    read -r -p "请输入新的主机名: " NEW_HOSTNAME
else
    echo "错误: 非交互模式下请通过参数指定新主机名，例如: bash $0 my-node" >&2
    exit 1
fi

# 4. 校验主机名（非空、去重、RFC 1123 单标签规则）
if [[ -z "$NEW_HOSTNAME" ]]; then
    echo "错误: 主机名不能为空。" >&2
    exit 1
fi

if [[ "$NEW_HOSTNAME" == "$OLD_HOSTNAME" ]]; then
    echo "提示: 新主机名与当前主机名 ($OLD_HOSTNAME) 相同，无需修改。"
    exit 0
fi

if ! [[ "$NEW_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
    echo "错误: 主机名格式不合法！" >&2
    echo "规则: 长度 1-63 位，仅允许字母、数字、连字符，且不能以连字符开头或结尾。" >&2
    exit 1
fi

# 5. 检测虚拟化环境（LXC）
IS_LXC=false
if command -v systemd-detect-virt >/dev/null 2>&1; then
    [[ "$(systemd-detect-virt 2>/dev/null || true)" == "lxc" ]] && IS_LXC=true
elif grep -qa 'container=lxc' /proc/1/environ 2>/dev/null || \
     [[ -d /dev/lxc ]] || \
     grep -qa 'lxc' /proc/1/cgroup 2>/dev/null; then
    IS_LXC=true
fi

# 6. 设置主机名（优先 hostnamectl，失败时回退到直接写文件 + 内核参数）
set_system_hostname() {
    if command -v hostnamectl >/dev/null 2>&1 && hostnamectl set-hostname "$NEW_HOSTNAME" 2>/dev/null; then
        systemctl restart systemd-hostnamed 2>/dev/null || true
    else
        printf '%s\n' "$NEW_HOSTNAME" > /etc/hostname
        chmod 644 /etc/hostname
        if command -v hostname >/dev/null 2>&1; then
            hostname "$NEW_HOSTNAME"
        else
            sysctl -w "kernel.hostname=${NEW_HOSTNAME}" >/dev/null
        fi
    fi
}

set_system_hostname

if [[ "$IS_LXC" == true ]]; then
    echo "检测到环境: LXC 容器，正在写入 PVE 忽略标记..."
    # 同时保护 /etc/hostname 与 /etc/hosts，防止 PVE 重启容器时覆盖
    touch /etc/.pve-ignore.hostname /etc/.pve-ignore.hosts
else
    echo "检测到环境: 普通主机 / 虚拟机，主机名已更新。"
fi

# 若存在 cloud-init，持久化锁定主机名防止重启被云端元数据还原
if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    printf 'preserve_hostname: true\n' > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
    echo "已写入 cloud-init 持久化配置: /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg"
fi

# 7. 备份并字段级精确修复 /etc/hosts
[[ -f /etc/hosts ]] || { touch /etc/hosts && chmod 644 /etc/hosts; }

BACKUP_FILE="/etc/hosts.bak.$(date +%Y%m%d%H%M%S)"
cp -p /etc/hosts "$BACKUP_FILE"
echo "已备份原 hosts 文件至: $BACKUP_FILE"

TMP_HOSTS="$(mktemp)"
trap 'rm -f "$TMP_HOSTS"' EXIT

awk -v old="$OLD_HOSTNAME" -v new="$NEW_HOSTNAME" '
{
    # 原样保留空行与纯注释行
    if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) {
        print
        next
    }

    # 拆离行尾注释
    comment = ""
    line = $0
    cpos = index(line, "#")
    if (cpos > 0) {
        comment = substr(line, cpos)
        line = substr(line, 1, cpos - 1)
    }

    sub(/^[[:space:]]+/, "", line)
    sub(/[[:space:]]+$/, "", line)
    n = split(line, f, /[[:space:]]+/)
    if (n == 0) {
        print
        next
    }

    ip = f[1]

    # 规范化 127.0.1.1，防止多次改名残留旧主机名
    if (ip == "127.0.1.1") {
        if (!has_127011) {
            out_line = "127.0.1.1\t" new (comment != "" ? " " comment : "")
            if (!seen[out_line]++) print out_line
            has_127011 = 1
        }
        next
    }

    # 仅对回环地址行执行精确整词替换（不受连字符或点号影响）
    if (old != "" && old != "localhost" && (ip ~ /^127\./ || ip == "::1")) {
        changed = 0
        split("", tok_seen)
        out = ip
        first = 1
        for (i = 2; i <= n; i++) {
            if (f[i] == old) {
                f[i] = new
                changed = 1
            }
            if (!tok_seen[f[i]]++) {
                out = out (first ? "\t" : " ") f[i]
                first = 0
            }
        }
        if (changed) {
            $0 = out (comment != "" ? " " comment : "")
        }
    }

    # 记录基础条目是否存在（以替换后的字段为准）
    if (ip == "127.0.0.1") {
        for (i = 2; i <= n; i++) if (f[i] == "localhost") has_v4_lo = 1
    } else if (ip == "::1") {
        for (i = 2; i <= n; i++) {
            if (f[i] == "localhost") has_v6_lo = 1
            if (f[i] == new) has_v6_new = 1
        }
    } else if (ip == "ff02::1") {
        has_ff02_1 = 1
    } else if (ip == "ff02::2") {
        has_ff02_2 = 1
    }

    if (!seen[$0]++) {
        print
    }
}
END {
    if (!has_v4_lo)  print "127.0.0.1\tlocalhost"
    if (!has_v6_lo)  print "::1\t\tlocalhost ip6-localhost ip6-loopback"
    if (!has_127011) print "127.0.1.1\t" new
    if (!has_v6_new) print "::1\t\t" new
    if (!has_ff02_1) print "ff02::1\t\tip6-allnodes"
    if (!has_ff02_2) print "ff02::2\t\tip6-allrouters"
}
' /etc/hosts > "$TMP_HOSTS"

# 原地覆写以保留原 inode / 兼容 bind-mount，并确保全局可读权限
cat "$TMP_HOSTS" > /etc/hosts
chmod 644 /etc/hosts

# 8. 最终校验
CURRENT_HOSTNAME="$(uname -n)"
if [[ "$CURRENT_HOSTNAME" == "$NEW_HOSTNAME" ]]; then
    echo ""
    echo "修改完成！"
    echo "  旧主机名: $OLD_HOSTNAME"
    echo "  新主机名: $CURRENT_HOSTNAME"
    if [[ "$IS_LXC" == true ]]; then
        echo "建议: LXC 容器可在方便时重启，以验证 PVE 不会覆写主机名与 hosts。"
    else
        echo "提示: 重新登录 SSH 或新开终端后即可看到提示符刷新。"
    fi
else
    echo "警告: 脚本已执行完毕，但当前生效主机名 ($CURRENT_HOSTNAME) 与目标 ($NEW_HOSTNAME) 不一致，请手动检查。" >&2
    exit 1
fi
