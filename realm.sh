#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

REPO="zhboner/realm"
BIN_PATH="/usr/local/bin/realm"
CONF_DIR="/etc/realm"
CONF_PATH="${CONF_DIR}/config.toml"
CONF_PLACEHOLDER="替换为目标IP或域名:443"
META_PATH="${CONF_DIR}/.realm-meta"
SERVICE_PATH="/etc/systemd/system/realm.service"

# 默认安装完整版（full）；如需精简版可设为 slim
VARIANT="${VARIANT:-full}"
# 运行库策略: auto（自动匹配最佳 glibc，不兼容自动回退 musl）| gnu | musl
LIBC="${LIBC:-auto}"
# 可选 GitHub 反代前缀（如 https://mirror.example.com/）；也可直接用 ALL_PROXY / HTTPS_PROXY
GH_PROXY="${GH_PROXY:-}"
[[ -n "$GH_PROXY" && "$GH_PROXY" != */ ]] && GH_PROXY="${GH_PROXY}/"

FORCE_UPDATE=false
[[ "${1:-}" == "--force" || "${1:-}" == "-f" ]] && FORCE_UPDATE=true

TMP_DIR=""
cleanup() {
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
    rm -f "${BIN_PATH}.new"
}
trap cleanup EXIT

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

[[ "$(id -u)" -eq 0 ]] || die "请使用 root 权限运行此脚本"

for cmd in curl tar install systemctl awk find grep sort; do
    command -v "$cmd" >/dev/null 2>&1 || die "缺少依赖命令: $cmd"
done

case "$VARIANT" in
    full|slim) ;;
    *) die "无效的 VARIANT 配置: $VARIANT（仅支持 full 或 slim）" ;;
esac

case "$LIBC" in
    auto|gnu|musl) ;;
    *) die "无效的 LIBC 配置: $LIBC（仅支持 auto / gnu / musl）" ;;
esac

# 比较两位版本号: $1 >= $2 返回 0
version_ge() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        split(a, x, "."); split(b, y, ".");
        if ((x[1] + 0) != (y[1] + 0)) exit !((x[1] + 0) > (y[1] + 0));
        exit !((x[2] + 0) >= (y[2] + 0));
    }'
}

detect_arch_triples() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   echo "x86_64-unknown-linux-gnu x86_64-unknown-linux-musl" ;;
        aarch64|arm64)  echo "aarch64-unknown-linux-gnu aarch64-unknown-linux-musl" ;;
        armv7l|armv7)   echo "armv7-unknown-linux-gnueabihf armv7-unknown-linux-musleabihf" ;;
        armv6l|arm)     echo "arm-unknown-linux-gnueabihf arm-unknown-linux-musleabihf" ;;
        mips)           echo "mips-unknown-linux-gnu mips-unknown-linux-musl" ;;
        mipsel)         echo "mipsel-unknown-linux-gnu mipsel-unknown-linux-musl" ;;
        mips64)         echo "mips64-unknown-linux-gnuabi64 mips64-unknown-linux-muslabi64" ;;
        mips64el)       echo "mips64el-unknown-linux-gnuabi64 mips64el-unknown-linux-muslabi64" ;;
        *) die "暂不支持的系统架构: $arch" ;;
    esac
}

detect_local_glibc() {
    local ver="" ldd_out=""
    if command -v getconf >/dev/null 2>&1; then
        ver="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"
    fi
    if [[ -z "$ver" ]] && command -v ldd >/dev/null 2>&1; then
        ldd_out="$(ldd --version 2>&1 | head -n1 || true)"
        if grep -Eqi 'glibc|gnu libc' <<< "$ldd_out"; then
            ver="$(grep -Eo '[0-9]+\.[0-9]+' <<< "$ldd_out" | head -n1 || true)"
        fi
    fi
    echo "$ver"
}

get_latest_version() {
    local base_url="${GH_PROXY}https://github.com/${REPO}/releases/latest"
    local loc eff_url ver

    loc="$(curl -fsSI --retry 3 --connect-timeout 10 --max-time 20 "$base_url" 2>/dev/null \
        | awk 'tolower($1) == "location:" && $2 ~ /\/tag\// { sub(/.*\/tag\//, "", $2); print $2; exit }' \
        | tr -d '\r\n' || true)"

    if [[ -z "$loc" ]]; then
        eff_url="$(curl -fsSL --retry 3 --connect-timeout 10 --max-time 20 -o /dev/null -w '%{url_effective}' "$base_url" 2>/dev/null || true)"
        if [[ "$eff_url" == *"/tag/"* ]]; then
            loc="${eff_url##*/tag/}"
        fi
    fi

    ver="${loc%%\?*}"
    ver="${ver%%#*}"

    if [[ ! "$ver" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)*$ ]]; then
        die "获取最新版本号失败（返回值异常: '${ver:-empty}'）"
    fi

    [[ "$ver" == v* ]] && echo "$ver" || echo "v${ver}"
}

get_local_version() {
    if [[ -x "$BIN_PATH" ]]; then
        local raw
        raw="$("$BIN_PATH" -v 2>/dev/null | grep -Eo '[0-9]+(\.[0-9]+)+' | head -n1 || true)"
        [[ -n "$raw" ]] && echo "v${raw}" || echo ""
    else
        echo ""
    fi
}

get_local_variant() {
    if [[ -f "$META_PATH" ]]; then
        awk -F= '$1 == "VARIANT" { print $2; exit }' "$META_PATH" | tr -d '\r\n' || true
    else
        echo ""
    fi
}

# 按优先级生成候选包列表（动态感知最新 glibcX.Y 文件名，不依赖 api.github.com）
build_candidate_assets() {
    local latest="$1" variant="$2" gnu_triple="$3" musl_triple="$4" local_glibc="$5"
    local prefix="realm"
    [[ "$variant" == "slim" ]] && prefix="realm-slim"

    local gnu_plain="${prefix}-${gnu_triple}.tar.gz"
    local musl_pkg="${prefix}-${musl_triple}.tar.gz"

    if [[ "$LIBC" == "musl" ]]; then
        echo "$musl_pkg"
        return 0
    fi

    if [[ -z "$local_glibc" && "$LIBC" == "auto" ]]; then
        echo "$musl_pkg"
        return 0
    fi

    local assets_html glibc_assets="" compatible_lines="" total_glibc_found=0
    assets_html="$(curl -fsSL --retry 2 --connect-timeout 10 --max-time 20 \
        "${GH_PROXY}https://github.com/${REPO}/releases/expanded_assets/${latest}" 2>/dev/null || true)"

    if [[ -n "$assets_html" ]]; then
        glibc_assets="$(grep -Eo "${prefix}-${gnu_triple}-glibc[0-9]+\.[0-9]+\.tar\.gz" <<< "$assets_html" | sort -u || true)"
    fi

    if [[ -n "$glibc_assets" ]]; then
        local file req_ver maj min
        while IFS= read -r file; do
            [[ -n "$file" ]] || continue
            total_glibc_found=$((total_glibc_found + 1))
            req_ver="${file##*-glibc}"
            req_ver="${req_ver%.tar.gz}"
            if [[ -z "$local_glibc" ]] || version_ge "$local_glibc" "$req_ver"; then
                maj="${req_ver%%.*}"
                min="${req_ver#*.}"
                compatible_lines+="${maj} ${min} ${file}"$'\n'
            fi
        done <<< "$glibc_assets"
    fi

    # 1. 优先尝试满足本机 glibc 的最高版本 glibcX.Y 构建
    if [[ -n "$compatible_lines" ]]; then
        printf '%s' "$compatible_lines" | sort -k1,1nr -k2,2nr | awk '{print $3}'
    fi

    # 2. 若发行页无 glibcX.Y 后缀（或页面拉取失败），尝试标准 gnu 构建并由 -v 自检把关
    if [[ "$total_glibc_found" -eq 0 ]]; then
        echo "$gnu_plain"
        if [[ -z "$assets_html" ]] && { [[ -z "$local_glibc" ]] || version_ge "$local_glibc" "2.28"; }; then
            echo "${prefix}-${gnu_triple}-glibc2.28.tar.gz"
        fi
    elif [[ -n "$compatible_lines" ]]; then
        echo "$gnu_plain"
    fi

    # 3. 除非显式锁定 gnu，否则最终由静态 musl 兜底
    if [[ "$LIBC" != "gnu" ]]; then
        echo "$musl_pkg"
    fi
}

fetch_and_verify_bin() {
    local latest="$1" asset="$2" sub="$3"
    local url="${GH_PROXY}https://github.com/${REPO}/releases/download/${latest}/${asset}"
    local work_dir="${TMP_DIR}/${sub}"
    local bin_file

    mkdir -p "$work_dir"
    curl -fSL --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "${work_dir}/${asset}" || return 1
    tar -xzf "${work_dir}/${asset}" -C "$work_dir" || return 1

    bin_file="$(find "$work_dir" -maxdepth 2 -type f \( -name "realm" -o -name "realm-slim" \) | head -n1 || true)"
    [[ -n "$bin_file" ]] || return 1

    chmod 0755 "$bin_file"
    "$bin_file" -v >/dev/null 2>&1 || return 1

    echo "$bin_file"
}

ensure_config() {
    mkdir -p "$CONF_DIR"
    if [[ ! -f "$CONF_PATH" ]]; then
        cat << EOF > "$CONF_PATH"
[network]
no_tcp = false
use_udp = true

[[endpoints]]
listen = "[::]:443"
remote = "${CONF_PLACEHOLDER}"
EOF
        chmod 600 "$CONF_PATH"
        log "已生成配置模板: ${CONF_PATH}（请填入目标地址后启动）"
    fi
}

ensure_systemd() {
    if [[ ! -f "$SERVICE_PATH" ]]; then
        cat << EOF > "$SERVICE_PATH"
[Unit]
Description=Realm High Performance Relay Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} -c ${CONF_PATH}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable realm >/dev/null 2>&1 || true
        log "已创建并启用 systemd 服务: ${SERVICE_PATH}"
    fi
}

main() {
    local triples gnu_triple musl_triple local_glibc latest local_ver local_variant
    local candidates_str cand selected_asset="" extracted_bin="" idx=0

    triples="$(detect_arch_triples)"
    read -r gnu_triple musl_triple <<< "$triples"
    local_glibc="$(detect_local_glibc)"
    latest="$(get_latest_version)"
    local_ver="$(get_local_version)"
    local_variant="$(get_local_variant)"

    if [[ "$FORCE_UPDATE" == false && -n "$local_ver" && "$local_ver" == "$latest" && "$local_variant" == "$VARIANT" ]]; then
        ensure_config
        ensure_systemd
        log "realm 已是最新版本 (${local_ver}, ${VARIANT})，跳过更新。"
        return 0
    fi

    if [[ -z "$local_ver" ]]; then
        log "开始安装 realm ${latest}（变体=${VARIANT}, 本机 glibc=${local_glibc:-musl/未知}）..."
    elif [[ "$FORCE_UPDATE" == true ]]; then
        log "强制重装 realm ${latest}（变体=${VARIANT}, 本机 glibc=${local_glibc:-musl/未知}）..."
    elif [[ "$local_ver" == "$latest" && "$local_variant" != "$VARIANT" ]]; then
        log "切换版本变体: ${local_variant:-未知} -> ${VARIANT} (${latest})..."
    else
        log "发现新版本: ${local_ver} -> ${latest}（变体=${VARIANT}, 本机 glibc=${local_glibc:-musl/未知}）..."
    fi

    candidates_str="$(build_candidate_assets "$latest" "$VARIANT" "$gnu_triple" "$musl_triple" "$local_glibc")"
    [[ -n "$candidates_str" ]] || die "未找到适配当前环境（架构=${gnu_triple}, LIBC=${LIBC}, glibc=${local_glibc:-无}）的候选包，建议改用 LIBC=musl 或 LIBC=auto 重试"

    TMP_DIR="$(mktemp -d)"

    while IFS= read -r cand; do
        [[ -n "$cand" ]] || continue
        idx=$((idx + 1))
        log "尝试候选包 (${idx}): ${cand}"
        if extracted_bin="$(fetch_and_verify_bin "$latest" "$cand" "try_${idx}")"; then
            selected_asset="$cand"
            break
        else
            log "WARNING: ${cand} 下载或自检失败，继续尝试下一个候选包..."
        fi
    done <<< "$candidates_str"

    [[ -n "$selected_asset" && -n "$extracted_bin" ]] || die "所有候选包均安装失败，已保留原版本"

    install -m 0755 "$extracted_bin" "${BIN_PATH}.new"
    mv -f "${BIN_PATH}.new" "$BIN_PATH"

    ensure_config
    ensure_systemd

    cat << EOF > "$META_PATH"
VERSION=${latest}
VARIANT=${VARIANT}
ASSET=${selected_asset}
EOF

    if systemctl is-active --quiet realm; then
        systemctl daemon-reload
        systemctl restart realm
        log "更新完成并已重启 realm 服务 (${latest}, ${selected_asset})"
    elif ! grep -Fq "$CONF_PLACEHOLDER" "$CONF_PATH"; then
        systemctl daemon-reload
        systemctl start realm
        log "安装完成并已启动 realm 服务 (${latest}, ${selected_asset})"
    else
        log "安装完成 (${latest}, ${selected_asset})。请先编辑 ${CONF_PATH} 替换 ${CONF_PLACEHOLDER}，再执行: systemctl start realm"
    fi
}

main "$@"
