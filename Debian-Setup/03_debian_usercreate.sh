#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if [[ $EUID -ne 0 ]]; then
    echo "错误: 请使用 root 权限运行此脚本。" >&2
    exit 1
fi

# ========================================
# 变量初始化与参数解析
# ========================================
INTERACTIVE=true
USERNAME=""
SET_PASSWORD=""
SSH_KEY_IN=""
FLAG_ADMIN=false
FLAG_NOPASSWD=false
FLAG_NO_HOME=false
FLAG_FORCE=false

TMP_DIR=""
cleanup() {
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT

usage() {
    local code="${1:-1}"
    cat << EOF
========================================
          新用户初始化配置脚本
========================================
用法: $0 [选项]
选项 (带参数即进入非交互模式):
  -u <username>   指定用户名 (非交互模式必填，禁止操作 root)
  -p <password>   设置系统密码 (不建议明文传参，推荐通过环境变量 USER_PASSWORD 传递)
  -k <ssh_key>    设置 SSH 公钥字符串 (也支持通过环境变量 USER_SSH_KEY 传递)
  -a              将用户加入管理员组 (sudo/wheel)
  -n              配置免密 sudo (NOPASSWD，自动隐含 -a)
  -M              不创建独立主目录 (仅在配置 SSH 密钥时创建必要目录结构)
  -f              强制覆盖而非追加 SSH 密钥
  -h              显示此帮助信息

示例 (环境变量安全传参):
  USER_PASSWORD='YourStrongPassword' $0 -u deploy -a -k 'ssh-ed25519 AAAA...'
EOF
    exit "$code"
}

while getopts ":u:p:k:anMfh" opt; do
    case "$opt" in
        u) USERNAME="$OPTARG"; INTERACTIVE=false ;;
        p) SET_PASSWORD="$OPTARG"; INTERACTIVE=false ;;
        k) SSH_KEY_IN="$OPTARG"; INTERACTIVE=false ;;
        a) FLAG_ADMIN=true; INTERACTIVE=false ;;
        n) FLAG_NOPASSWD=true; FLAG_ADMIN=true; INTERACTIVE=false ;;
        M) FLAG_NO_HOME=true; INTERACTIVE=false ;;
        f) FLAG_FORCE=true; INTERACTIVE=false ;;
        h) usage 0 ;;
        :) echo "错误: 选项 -$OPTARG 需要参数。" >&2; usage 1 ;;
        \?) echo "错误: 未知选项 -$OPTARG。" >&2; usage 1 ;;
    esac
done

# 校验必要基础命令
for cmd in useradd usermod chpasswd awk id chmod chown; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要系统命令 $cmd。" >&2
        exit 1
    fi
done

# 非交互模式下回退读取环境变量（避免密码出现在 ps 命令列表中）
if [[ "$INTERACTIVE" == "false" ]]; then
    [[ -z "$SET_PASSWORD" && -n "${USER_PASSWORD:-}" ]] && SET_PASSWORD="$USER_PASSWORD"
    [[ -z "$SSH_KEY_IN" && -n "${USER_SSH_KEY:-}" ]] && SSH_KEY_IN="$USER_SSH_KEY"
    if [[ -z "$USERNAME" ]]; then
        echo "错误: 非交互模式下必须通过 -u 指定用户名！" >&2
        exit 1
    fi
elif [[ ! -t 0 ]]; then
    echo "错误: 当前为非交互终端，请使用命令行参数运行（-h 查看用法）。" >&2
    exit 1
fi

# ========================================
# 公共校验辅助函数
# ========================================
validate_username() {
    local u="$1"
    if [[ "$u" == "root" ]]; then
        echo "错误: 禁止通过本脚本修改 root 账户。" >&2
        return 1
    fi
    if [[ ! "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        echo "错误: 用户名 '$u' 不合法（限 1-32 位，须以小写字母或下划线开头，仅含小写字母/数字/下划线/连字符）。" >&2
        return 1
    fi
    return 0
}

# 检查用户当前在 /etc/shadow 中是否拥有可用密码（兼容 Debian/RHEL/Alpine）
user_has_password() {
    local hash
    hash="$(awk -F: -v u="$1" '$1 == u {print $2; exit}' /etc/shadow 2>/dev/null || true)"
    [[ -n "$hash" && "$hash" != \!* && "$hash" != \** ]]
}

# 规范化并校验单行 SSH 公钥
normalize_ssh_key() {
    local raw="$1"
    # 去除回车符及首尾空白
    raw="$(printf '%s' "$raw" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    printf '%s' "$raw"
}

validate_ssh_key() {
    local key="$1"
    # 拒绝多行注入
    if [[ "$key" == *$'\n'* ]]; then
        return 1
    fi
    # 前缀格式校验
    if [[ ! "$key" =~ ^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
        return 1
    fi
    # 若系统存在 ssh-keygen，做真实密钥结构验证
    if command -v ssh-keygen >/dev/null 2>&1; then
        [[ -n "$TMP_DIR" ]] || TMP_DIR="$(mktemp -d)"
        printf '%s\n' "$key" > "${TMP_DIR}/check.pub"
        ssh-keygen -lf "${TMP_DIR}/check.pub" >/dev/null 2>&1 || return 1
    fi
    return 0
}

# ========================================
# 状态追踪变量
# ========================================
USER_EXISTS=false
HOME_CREATED_BY_SCRIPT=false
STATUS_PASSWORD="未设置"
STATUS_HOME="未知"
STATUS_ADMIN="否"
STATUS_NOPASSWD="否"
STATUS_SSH="未配置"

# ========================================
# 1. 交互式数据采集
# ========================================
if [[ "$INTERACTIVE" == "true" ]]; then
    echo "========================================"
    echo "          新用户初始化配置脚本          "
    echo "========================================"

    while true; do
        read -r -p "请输入要操作的用户名 [默认: workforce]: " INPUT_USER
        USERNAME="${INPUT_USER:-workforce}"
        if validate_username "$USERNAME"; then
            break
        fi
    done

    if id "$USERNAME" >/dev/null 2>&1; then
        echo "提示: 用户 '$USERNAME' 已存在，后续操作将作为 [更新] 执行。"
        USER_EXISTS=true
        STATUS_PASSWORD="原有状态 (未修改)"
    fi

    echo "----------------------------------------"
    if [[ "$USER_EXISTS" == "true" ]]; then
        echo "该用户已存在，若要重置密码请输入，否则直接回车跳过:"
    else
        echo "请为 '$USERNAME' 设置密码 (直接按回车可跳过):"
    fi

    while true; do
        read -r -s -p "密码: " PASS1
        echo
        if [[ -z "$PASS1" ]]; then
            if [[ "$USER_EXISTS" == "false" ]]; then
                read -r -s -p "密码为空！【再次按回车】确认跳过 (输入任意字符重新输入): " PASS2
                echo
                if [[ -z "$PASS2" ]]; then
                    echo "确认跳过，用户将无初始密码。"
                    STATUS_PASSWORD="无密码"
                    break
                fi
            else
                break
            fi
        else
            read -r -s -p "请再次输入密码以确认: " PASS2
            echo
            if [[ "$PASS1" == "$PASS2" ]]; then
                SET_PASSWORD="$PASS1"
                break
            else
                echo "两次密码不一致，请重试。"
            fi
        fi
    done

    if [[ "$USER_EXISTS" == "false" ]]; then
        echo "----------------------------------------"
        read -r -p "是否为 '$USERNAME' 创建独立主目录？[Y/n 默认: Y]: " PROMPT_HOME
        if [[ ! "${PROMPT_HOME:-Y}" =~ ^[Yy]$ ]]; then
            FLAG_NO_HOME=true
        fi
    fi

    echo "----------------------------------------"
    read -r -p "是否将 '$USERNAME' 加入管理员组 (sudo/wheel)？[Y/n 默认: Y]: " PROMPT_ADMIN
    if [[ "${PROMPT_ADMIN:-Y}" =~ ^[Yy]$ ]]; then
        FLAG_ADMIN=true
        read -r -p "是否配置免密 sudo (NOPASSWD)？[y/N 默认: N]: " PROMPT_NOPASSWD
        if [[ "${PROMPT_NOPASSWD:-N}" =~ ^[Yy]$ ]]; then
            FLAG_NOPASSWD=true
        fi
    fi

    echo "----------------------------------------"
    while true; do
        echo "请输入 '$USERNAME' 的 SSH 公钥 (粘贴后回车，直接回车或输入 'skip' 跳过):"
        read -r SSH_KEY_RAW
        SSH_KEY_RAW="$(normalize_ssh_key "$SSH_KEY_RAW")"
        if [[ "$SSH_KEY_RAW" == "skip" || -z "$SSH_KEY_RAW" ]]; then
            SSH_KEY_IN=""
            break
        fi
        if ! validate_ssh_key "$SSH_KEY_RAW"; then
            echo "错误: SSH 公钥格式无效，请检查是否完整复制。"
            continue
        fi
        SSH_KEY_IN="$SSH_KEY_RAW"
        break
    done

    if [[ -n "$SSH_KEY_IN" ]]; then
        read -r -p "是否强制覆盖现有的 SSH 密钥 (选 n 则去重追加)？[y/N 默认: N]: " PROMPT_FORCE
        if [[ "${PROMPT_FORCE:-N}" =~ ^[Yy]$ ]]; then
            FLAG_FORCE=true
        fi
    fi
else
    validate_username "$USERNAME"
    if id "$USERNAME" >/dev/null 2>&1; then
        USER_EXISTS=true
        STATUS_PASSWORD="原有状态 (未修改)"
    else
        STATUS_PASSWORD="无密码"
    fi
    if [[ -n "$SSH_KEY_IN" ]]; then
        SSH_KEY_IN="$(normalize_ssh_key "$SSH_KEY_IN")"
    fi
fi

# ========================================
# 2. 执行与部署逻辑
# ========================================
DEFAULT_SHELL="$(command -v bash || echo /bin/sh)"

if [[ "$USER_EXISTS" == "false" ]]; then
    if [[ "$FLAG_NO_HOME" == "true" ]]; then
        useradd -M -s "$DEFAULT_SHELL" "$USERNAME"
    else
        useradd -m -s "$DEFAULT_SHELL" "$USERNAME"
        HOME_CREATED_BY_SCRIPT=true
    fi
fi

if [[ -n "$SET_PASSWORD" ]]; then
    printf '%s:%s\n' "$USERNAME" "$SET_PASSWORD" | chpasswd
    STATUS_PASSWORD="已设置"
fi

USER_GROUP="$(id -gn "$USERNAME")"
USER_HOME="$(getent passwd "$USERNAME" 2>/dev/null | awk -F: '{print $6}' || true)"
if [[ -z "$USER_HOME" ]]; then
    USER_HOME="$(awk -F: -v user="$USERNAME" '$1 == user {print $6; exit}' /etc/passwd 2>/dev/null || true)"
fi
if [[ -z "$USER_HOME" ]]; then
    USER_HOME="/home/$USERNAME"
    echo "警告: 无法通过系统接口获取家目录，使用兜底路径 $USER_HOME" >&2
fi

# 仅对本次新建的家目录调整权限，避免误改既有用户或系统特殊目录权限
if [[ -d "$USER_HOME" ]]; then
    STATUS_HOME="已就绪"
    if [[ "$HOME_CREATED_BY_SCRIPT" == "true" && "$USER_HOME" != "/" ]]; then
        chmod 750 "$USER_HOME"
    fi
else
    STATUS_HOME="未创建"
fi

# 提权配置（同时覆盖新用户与无密码的既有用户，防止 sudo 死锁）
if [[ "$FLAG_ADMIN" == "true" ]]; then
    if [[ "$FLAG_NOPASSWD" == "false" ]] && ! user_has_password "$USERNAME"; then
        echo "错误: 用户 '$USERNAME' 当前无可用密码且未开启 NOPASSWD，提权会导致 sudo 密码验证死锁，已中止提权。" >&2
    else
        if getent group sudo >/dev/null 2>&1; then
            usermod -aG sudo "$USERNAME"
            STATUS_ADMIN="是 (sudo组)"
        elif getent group wheel >/dev/null 2>&1; then
            usermod -aG wheel "$USERNAME"
            STATUS_ADMIN="是 (wheel组)"
        else
            echo "警告: 系统中既无 sudo 组也无 wheel 组，请确认是否已安装 sudo。" >&2
        fi

        if [[ "$FLAG_NOPASSWD" == "true" && "$STATUS_ADMIN" != "否" ]]; then
            if [[ -d /etc/sudoers.d ]]; then
                [[ -n "$TMP_DIR" ]] || TMP_DIR="$(mktemp -d)"
                TMP_SUDOERS="${TMP_DIR}/99-${USERNAME}"
                SUDOERS_FILE="/etc/sudoers.d/99-${USERNAME}"

                printf '%s ALL=(ALL:ALL) NOPASSWD:ALL\n' "$USERNAME" > "$TMP_SUDOERS"
                chmod 0440 "$TMP_SUDOERS"

                if command -v visudo >/dev/null 2>&1 && ! visudo -cf "$TMP_SUDOERS" >/dev/null 2>&1; then
                    echo "错误: 生成的 sudoers 规则未通过 visudo 校验，已中止写入。" >&2
                    exit 1
                fi

                install -m 0440 -o root -g root "$TMP_SUDOERS" "$SUDOERS_FILE"
                STATUS_NOPASSWD="是"
            else
                echo "警告: 未检测到 /etc/sudoers.d 目录（可能未安装 sudo），跳过免密配置。" >&2
            fi
        fi
    fi
fi

# SSH 密钥写入
if [[ -n "$SSH_KEY_IN" ]]; then
    if validate_ssh_key "$SSH_KEY_IN"; then
        if [[ "$USER_HOME" == "/" || "$USER_HOME" == "/nonexistent" ]]; then
            echo "错误: 用户家目录为 '$USER_HOME'，拒绝在其下创建 .ssh 目录。" >&2
            exit 1
        fi

        # 若使用 -M 导致家目录不存在，先以正确属主和权限建好父目录，避免 SSH StrictModes 或权限拒绝
        if [[ ! -d "$USER_HOME" ]]; then
            install -d -m 750 -o "$USERNAME" -g "$USER_GROUP" "$USER_HOME"
            STATUS_HOME="已创建 (仅 SSH 结构)"
        fi

        SSH_DIR="${USER_HOME}/.ssh"
        AUTH_FILE="${SSH_DIR}/authorized_keys"

        install -d -m 700 -o "$USERNAME" -g "$USER_GROUP" "$SSH_DIR"

        if [[ "$FLAG_FORCE" == "true" ]]; then
            printf '%s\n' "$SSH_KEY_IN" > "$AUTH_FILE"
            STATUS_SSH="已配置 (强制覆盖)"
        else
            touch "$AUTH_FILE"
            if grep -Fqx "$SSH_KEY_IN" "$AUTH_FILE"; then
                STATUS_SSH="已存在 (跳过重复写入)"
            else
                # 若原文件末尾缺少换行符，先补齐换行再追加
                if [[ -s "$AUTH_FILE" && -n "$(tail -c1 "$AUTH_FILE")" ]]; then
                    printf '\n' >> "$AUTH_FILE"
                fi
                printf '%s\n' "$SSH_KEY_IN" >> "$AUTH_FILE"
                STATUS_SSH="已配置 (追加写入)"
            fi
        fi

        chmod 600 "$AUTH_FILE"
        chown -R "${USERNAME}:${USER_GROUP}" "$SSH_DIR"

        # 兼容开启 SELinux 的发行版
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -RF "$SSH_DIR" >/dev/null 2>&1 || true
        fi
    else
        echo "错误: 传入的 SSH 公钥格式无效，已拒绝写入。" >&2
        exit 1
    fi
fi

# ========================================
# 3. 部署总结
# ========================================
echo "========================================"
echo "               部署总结                 "
echo "========================================"
printf '%-12s %s\n' "用户名:" "$USERNAME (主组: $USER_GROUP)"
printf '%-12s %s\n' "家目录状态:" "$STATUS_HOME ($USER_HOME)"
printf '%-12s %s\n' "系统密码:" "$STATUS_PASSWORD"
printf '%-12s %s\n' "管理员组:" "$STATUS_ADMIN"
printf '%-12s %s\n' "免密 sudo:" "$STATUS_NOPASSWD"
printf '%-12s %s\n' "SSH 密钥:" "$STATUS_SSH"
echo "========================================"
