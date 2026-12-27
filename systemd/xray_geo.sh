#!/bin/bash

set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、参数解析与自动清理
# ==========================================
REPO="XTLS/Xray-rules-dat"
ASSET_DIR="/usr/local/share/xray"
BIN_PATH="/usr/local/bin/xray"
CONF_FILE="/usr/local/etc/xray/config.json"
# 与 xray.sh 共用同一把锁，避免核心更新与规则更新并发冲突
LOCK_FILE="/run/xray-core-manager.lock"

# 默认与官方 update-geodata 保持一致（Full + Expanded）
# 如需轻量版可改为：GEOIP_FILE="geoip-lite.dat" / GEOSITE_FILE="geosite.dat"
GEOIP_FILE="${GEOIP_FILE:-geoip-full.dat}"
GEOSITE_FILE="${GEOSITE_FILE:-geosite-expand.dat}"

# 可选环境变量：
#   GH_PROXY         - 仅允许 https:// 开头的 GitHub 反代前缀
#   GITHUB_TOKEN     - 兜底调用 API 时使用
#   GEODATA_VERSION  - 手动指定 Release Tag，跳过版本探测
GH_PROXY="${GH_PROXY:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GEODATA_VERSION="${GEODATA_VERSION:-}"
MANUAL_RESTART=0

for arg in "$@"; do
    case "$arg" in
        --manually-restart-later|--no-restart)
            MANUAL_RESTART=1
            ;;
        *)
            echo "❌ 未知参数: $arg（支持: --manually-restart-later, --no-restart）"
            exit 1
            ;;
    esac
done

validate_safe_name() {
    local label="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[0-9A-Za-z._-]+$ ]] || [ "$val" = "." ] || [[ "$val" == *".."* ]]; then
        echo "❌ 错误: 非法的 $label 值 '$val'。"
        exit 1
    fi
}

validate_safe_name "GEOIP_FILE" "$GEOIP_FILE"
validate_safe_name "GEOSITE_FILE" "$GEOSITE_FILE"

if [ -n "$GH_PROXY" ]; then
    if [[ ! "$GH_PROXY" =~ ^https://[^[:space:]]+$ ]]; then
        echo "❌ 错误: GH_PROXY 必须以 https:// 开头且不能包含空白字符。"
        exit 1
    fi
    if [[ "$GH_PROXY" != */ ]]; then
        GH_PROXY="${GH_PROXY}/"
    fi
    echo "⚠️ 提示: 已启用 GH_PROXY，规则文件与校验文件均经由该反代拉取，请确保其完全可信。"
fi

CURL_BASE=(--proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 10)

TMP_DIR=""
STAGING_FILES=()
cleanup() {
    cd / 2>/dev/null || true
    if [ "${#STAGING_FILES[@]}" -gt 0 ]; then
        for f in "${STAGING_FILES[@]}"; do
            if [ -n "$f" ] && [ -e "$f" ]; then
                rm -f "$f"
            fi
        done
    fi
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT INT TERM HUP

# ==========================================
# 1. 权限、防并发锁与目录属主校准
# ==========================================
if [ "$EUID" -ne 0 ]; then
    echo "❌ 错误: 此脚本需要 root 权限，请使用 sudo -E $0"
    exit 1
fi

for cmd in curl sha256sum systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ 错误: 缺少必要命令 '$cmd'，请先安装。"
        exit 1
    fi
done

if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -w 60 9; then
        echo "⚠️ 另一个 Xray 核心或 GeoData 更新任务仍在运行（等待超时），本次跳过。"
        exit 0
    fi
fi

# 对齐加固版最小权限：存在 xray 组时保持 root:xray 只读权限
if getent group xray >/dev/null 2>&1; then
    OWNER_USER="root"
    OWNER_GROUP="xray"
    DIR_MODE="0750"
    FILE_MODE="0640"
else
    OWNER_USER="root"
    OWNER_GROUP="root"
    DIR_MODE="0755"
    FILE_MODE="0644"
fi

mkdir -p "$ASSET_DIR"
chown "$OWNER_USER:$OWNER_GROUP" "$ASSET_DIR"
chmod "$DIR_MODE" "$ASSET_DIR"

# ==========================================
# 2. 无 API 限流获取并校验最新 Release Tag
# ==========================================
get_latest_tag() {
    if [ -n "$GEODATA_VERSION" ]; then
        echo "$GEODATA_VERSION"
        return 0
    fi

    local location tag=""

    # 首选：HEAD 302 重定向提取 tag
    location=$(curl -fsSI "${CURL_BASE[@]}" --max-time 30 \
        -A "xray-geodata-updater/1.1" \
        "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null \
        | awk 'tolower($1) == "location:" {loc=$2} END {print loc}' | tr -d '\r\n' || true)

    if [[ "$location" == *"/tag/"* ]]; then
        tag="${location##*/tag/}"
        tag="${tag%%\?*}"
    fi

    # 兜底 1：跟随重定向读取最终 URL
    if [ -z "$tag" ]; then
        local effective_url
        effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            "${CURL_BASE[@]}" --max-time 30 \
            -A "xray-geodata-updater/1.1" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    # 兜底 2：调用 GitHub API（支持 GITHUB_TOKEN）
    if [ -z "$tag" ]; then
        local api_headers=(-A "xray-geodata-updater/1.1")
        if [ -n "$GITHUB_TOKEN" ]; then
            api_headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
        fi
        tag=$(curl -fsSL "${CURL_BASE[@]}" --max-time 30 \
            "${api_headers[@]}" \
            "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
            | awk 'NR==1 {print}' || true)
    fi

    echo "$tag"
}

echo "[$(date '+%F %T')] ☁️ 正在检查 Xray-rules-dat 最新版本..."
LATEST_TAG=$(get_latest_tag)

if [ -z "$LATEST_TAG" ] || [ "$LATEST_TAG" = "null" ]; then
    echo "❌ 错误: 无法获取 GeoData 最新版本号，请检查网络或配置 GH_PROXY。"
    exit 1
fi
validate_safe_name "Release Tag" "$LATEST_TAG"
echo "📌 云端最新规则集版本: $LATEST_TAG"

# ==========================================
# 3. 准备临时暂存区、哈希预检与下载校验
# ==========================================
BASE_URL="${GH_PROXY}https://github.com/$REPO/releases/download/$LATEST_TAG"
TMP_DIR=$(mktemp -d)
STAGE_DIR="$TMP_DIR/stage"
mkdir -p "$STAGE_DIR"
cd "$TMP_DIR"

# 将现有资产目录中的 .dat 软链到暂存区（保留未变更文件及自定义 .dat 供预检读取）
for existing_dat in "$ASSET_DIR"/*.dat; do
    [ -e "$existing_dat" ] || continue
    ln -s "$existing_dat" "$STAGE_DIR/$(basename "$existing_dat")"
done

UPDATED_FILES=()

stage_dat() {
    local remote_name="$1"
    local local_name="$2"
    local target_path="$ASSET_DIR/$local_name"
    local sha_file="${remote_name}.sha256sum"

    curl -fsSL "${CURL_BASE[@]}" --max-time 30 \
        -o "$sha_file" "$BASE_URL/$sha_file"

    local expected_sha
    expected_sha=$(awk 'NR==1 {print tolower($1)}' "$sha_file")
    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ ]]; then
        echo "❌ 错误: 无法从 $sha_file 解析有效 SHA256。"
        exit 1
    fi

    # 若本地文件已存在且哈希一致，跳过下载
    if [ -f "$target_path" ]; then
        local local_sha
        local_sha=$(sha256sum "$target_path" | awk '{print tolower($1)}')
        if [ "$local_sha" = "$expected_sha" ]; then
            echo "✅ $local_name 已是最新（SHA256 一致），跳过下载。"
            return 0
        fi
    fi

    echo "🚀 正在下载 $remote_name -> $local_name ..."
    if [ -t 1 ]; then
        curl -fL# "${CURL_BASE[@]}" --max-time 300 \
            -o "$TMP_DIR/$remote_name" "$BASE_URL/$remote_name"
    else
        curl -fsSL "${CURL_BASE[@]}" --max-time 300 \
            -o "$TMP_DIR/$remote_name" "$BASE_URL/$remote_name"
    fi

    local actual_sha
    actual_sha=$(sha256sum "$TMP_DIR/$remote_name" | awk '{print tolower($1)}')
    if [ "$actual_sha" != "$expected_sha" ]; then
        echo "❌ 错误: $remote_name SHA256 校验失败！"
        echo "   期望: $expected_sha"
        echo "   实际: $actual_sha"
        exit 1
    fi

    # 替换暂存区中的对应文件（尚未改动线上 $ASSET_DIR）
    rm -f "$STAGE_DIR/$local_name"
    mv -f "$TMP_DIR/$remote_name" "$STAGE_DIR/$local_name"
    UPDATED_FILES+=("$local_name")
    echo "✅ $local_name 已下载并通过 SHA256 校验（待预检落盘）。"
}

stage_dat "$GEOIP_FILE" "geoip.dat"
stage_dat "$GEOSITE_FILE" "geosite.dat"

if [ "${#UPDATED_FILES[@]}" -eq 0 ]; then
    echo "ℹ️ 所有 GeoData 均无变化，无需重启 Xray。"
    exit 0
fi

# ==========================================
# 4. 在临时目录中以服务运行用户降权预检配置
# ==========================================
run_config_test_unprivileged() {
    local asset_path="$1"
    local test_user test_group primary_group

    test_user=$(systemctl show -p User --value xray.service 2>/dev/null || true)
    test_group=$(systemctl show -p Group --value xray.service 2>/dev/null || true)

    if [ -z "$test_user" ] || [ "$test_user" = "root" ]; then
        if getent passwd xray >/dev/null 2>&1; then
            test_user="xray"
            test_group="xray"
        else
            echo "⚠️ 警告: 未检测到非 root 运行用户，为防止以 root 解析远端规则文件，已跳过预检。建议先运行 xray.sh --harden。"
            return 0
        fi
    fi

    if ! getent passwd "$test_user" >/dev/null 2>&1; then
        echo "❌ 错误: 服务配置的用户 '$test_user' 不存在，无法执行降权预检。"
        return 1
    fi

    primary_group=$(id -gn "$test_user")
    if [ -z "$test_group" ]; then
        test_group="$primary_group"
    fi

    # 仅授予目标用户组对临时暂存区及新下载 .dat 的只读访问权限
    chown "root:${test_group}" "$TMP_DIR" "$STAGE_DIR"
    chmod 0750 "$TMP_DIR" "$STAGE_DIR"
    for name in "${UPDATED_FILES[@]}"; do
        chown "root:${test_group}" "$STAGE_DIR/$name"
        chmod 0640 "$STAGE_DIR/$name"
    done

    if command -v runuser >/dev/null 2>&1; then
        if [ "$test_group" != "$primary_group" ]; then
            runuser -u "$test_user" -g "$test_group" -- env XRAY_LOCATION_ASSET="$asset_path" "$BIN_PATH" run -test -config "$CONF_FILE"
        else
            runuser -u "$test_user" -- env XRAY_LOCATION_ASSET="$asset_path" "$BIN_PATH" run -test -config "$CONF_FILE"
        fi
    else
        local q_asset q_bin q_conf
        printf -v q_asset '%q' "$asset_path"
        printf -v q_bin '%q' "$BIN_PATH"
        printf -v q_conf '%q' "$CONF_FILE"
        su -s /bin/sh "$test_user" -c "XRAY_LOCATION_ASSET=$q_asset $q_bin run -test -config $q_conf"
    fi
}

if [ -x "$BIN_PATH" ] && [ -f "$CONF_FILE" ]; then
    echo "🧪 正在以服务运行用户降权预检新规则集..."
    if ! test_output=$(run_config_test_unprivileged "$STAGE_DIR" 2>&1); then
        echo "❌ 错误: 新 GeoData 无法通过 Xray 降权配置校验，已中止更新（线上文件未被修改）："
        echo "$test_output"
        exit 1
    fi
    echo "✅ 新规则集兼容性与权限预检通过。"
fi

# ==========================================
# 5. 原子落盘并按需重启服务
# ==========================================
for local_name in "${UPDATED_FILES[@]}"; do
    staging_target="${ASSET_DIR}/.${local_name}.new.$$"
    STAGING_FILES+=("$staging_target")
    install -m "$FILE_MODE" -o "$OWNER_USER" -g "$OWNER_GROUP" "$STAGE_DIR/$local_name" "$staging_target"
    mv -f "$staging_target" "$ASSET_DIR/$local_name"
done
STAGING_FILES=()
echo "✅ 新 GeoData 已按 ${OWNER_USER}:${OWNER_GROUP} (${FILE_MODE}) 原子落盘至 $ASSET_DIR。"

if [ "$MANUAL_RESTART" -eq 1 ]; then
    echo "⏭️ 已启用 --manually-restart-later，跳过重启。"
elif systemctl is-active --quiet xray.service; then
    echo "🔄 正在重启 xray.service 以加载新规则集..."
    systemctl restart xray.service
    echo "🎉 GeoData ($LATEST_TAG) 更新生效，当前状态: $(systemctl is-active xray.service)"
else
    echo "ℹ️ xray.service 未在运行，新 GeoData 已写入 $ASSET_DIR。"
fi
