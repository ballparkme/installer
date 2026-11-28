#!/bin/bash

set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==========================================
# 0. 基础变量、防并发锁与自动清理
# ==========================================
REPO="XTLS/Xray-rules-dat"
ASSET_DIR="/usr/local/share/xray"
BIN_PATH="/usr/local/bin/xray"
CONF_FILE="/usr/local/etc/xray/config.json"
LOCK_FILE="/run/xray-geodata-updater.lock"

# 默认与官方 update-geodata 保持一致（Full + Expanded）
# 如需轻量版可改为：GEOIP_FILE="geoip-lite.dat" / GEOSITE_FILE="geosite.dat"
GEOIP_FILE="${GEOIP_FILE:-geoip-full.dat}"
GEOSITE_FILE="${GEOSITE_FILE:-geosite-expand.dat}"

# 可选环境变量：
#   GH_PROXY         - GitHub 反代前缀，例如 https://gh-proxy.com/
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
            echo "❌ 未知参数: $arg（仅支持 --manually-restart-later）"
            exit 1
            ;;
    esac
done

if [ -n "$GH_PROXY" ] && [[ "$GH_PROXY" != */ ]]; then
    GH_PROXY="${GH_PROXY}/"
fi

TMP_DIR=""
cleanup() {
    cd / 2>/dev/null || true
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT INT TERM HUP

# ==========================================
# 1. 权限、防重入与依赖检查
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
    if ! flock -n 9; then
        echo "⚠️ 另一个 GeoData 更新任务正在运行，本次跳过。"
        exit 0
    fi
fi

# 自动适配现有资产目录属主（兼容官方新旧版本的 xray / nobody / root）
mkdir -p "$ASSET_DIR"
if id -u xray >/dev/null 2>&1; then
    OWNER_USER="xray"
    OWNER_GROUP="xray"
else
    OWNER_USER="root"
    OWNER_GROUP="root"
fi

# ==========================================
# 2. 无 API 限流获取最新 Release Tag
# ==========================================
get_latest_tag() {
    if [ -n "$GEODATA_VERSION" ]; then
        echo "$GEODATA_VERSION"
        return 0
    fi

    local location tag=""

    location=$(curl -fsSI --retry 3 --retry-delay 2 --connect-timeout 10 \
        -A "xray-geodata-updater/1.0" \
        "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null \
        | awk 'tolower($1) == "location:" {loc=$2} END {print loc}' | tr -d '\r\n' || true)

    if [[ "$location" == *"/tag/"* ]]; then
        tag="${location##*/tag/}"
        tag="${tag%%\?*}"
    fi

    if [ -z "$tag" ]; then
        local effective_url
        effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            --retry 2 --retry-delay 2 --connect-timeout 10 \
            -A "xray-geodata-updater/1.0" \
            "${GH_PROXY}https://github.com/$REPO/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/tag/"* ]]; then
            tag="${effective_url##*/tag/}"
            tag="${tag%%\?*}"
        fi
    fi

    if [ -z "$tag" ]; then
        local api_headers=(-A "xray-geodata-updater/1.0")
        if [ -n "$GITHUB_TOKEN" ]; then
            api_headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
        fi
        tag=$(curl -fsSL --retry 2 --connect-timeout 10 \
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
echo "📌 云端最新规则集版本: $LATEST_TAG"

BASE_URL="${GH_PROXY}https://github.com/$REPO/releases/download/$LATEST_TAG"
TMP_DIR=$(mktemp -d)
cd "$TMP_DIR"

UPDATED=0

# ==========================================
# 3. 哈希预检、下载校验与备份替换函数
# ==========================================
update_dat() {
    local remote_name="$1"
    local local_name="$2"
    local target_path="$ASSET_DIR/$local_name"
    local sha_file="${remote_name}.sha256sum"

    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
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
        curl -fL# --retry 3 --retry-delay 2 --connect-timeout 15 \
            -o "$remote_name" "$BASE_URL/$remote_name"
    else
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
            -o "$remote_name" "$BASE_URL/$remote_name"
    fi

    local actual_sha
    actual_sha=$(sha256sum "$remote_name" | awk '{print tolower($1)}')
    if [ "$actual_sha" != "$expected_sha" ]; then
        echo "❌ 错误: $remote_name SHA256 校验失败！"
        exit 1
    fi

    # 备份旧文件，供配置校验失败时自动回滚
    if [ -f "$target_path" ]; then
        cp -a "$target_path" "$TMP_DIR/${local_name}.bak"
    fi

    install -m 0644 -o "$OWNER_USER" -g "$OWNER_GROUP" "$remote_name" "$target_path"
    echo "✅ $local_name 更新并校验成功。"
    UPDATED=1
}

update_dat "$GEOIP_FILE" "geoip.dat"
update_dat "$GEOSITE_FILE" "geosite.dat"

if [ "$UPDATED" -eq 0 ]; then
    echo "ℹ️ 所有 GeoData 均无变化，无需重启 Xray。"
    exit 0
fi

# ==========================================
# 4. 校验配置并在失败时自动回滚，通过后重启服务
# ==========================================
if [ -x "$BIN_PATH" ] && [ -f "$CONF_FILE" ]; then
    echo "🧪 正在验证新规则集与当前配置兼容性..."
    if ! XRAY_LOCATION_ASSET="$ASSET_DIR" "$BIN_PATH" run -test -config "$CONF_FILE" >/dev/null 2>&1; then
        echo "❌ 严重警告: 新 GeoData 导致 Xray 配置校验失败，正在自动回滚旧文件！"
        for dat in geoip.dat geosite.dat; do
            if [ -f "$TMP_DIR/${dat}.bak" ]; then
                cp -a "$TMP_DIR/${dat}.bak" "$ASSET_DIR/$dat"
            fi
        done
        XRAY_LOCATION_ASSET="$ASSET_DIR" "$BIN_PATH" run -test -config "$CONF_FILE" || true
        exit 1
    fi
    echo "✅ 配置兼容性验证通过。"
fi

if [ "$MANUAL_RESTART" -eq 1 ]; then
    echo "⏭️ 已启用 --manually-restart-later，跳过重启。"
elif systemctl is-active --quiet xray.service; then
    echo "🔄 正在重启 xray.service 以加载新规则集..."
    systemctl restart xray.service
    echo "🎉 GeoData ($LATEST_TAG) 更新生效，当前状态: $(systemctl is-active xray.service)"
else
    echo "ℹ️ xray.service 未在运行，新 GeoData 已写入 $ASSET_DIR。"
fi
