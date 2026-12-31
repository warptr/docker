#!/bin/bash
set -Eeuo pipefail

WORK_DIR=""
LOCK_DIR=""
LOCK_HELD=false
BACKUP_PATH=""
PROMOTED=false
CHECKSUM_INVALID=false
cleanup() {
    local status=$?
    trap - EXIT
    if [ "$PROMOTED" = false ] && [ -n "$BACKUP_PATH" ] && [ -d "$BACKUP_PATH" ]; then
        if [ ! -e "$TARGET_PATH" ]; then
            if ! mv -- "$BACKUP_PATH" "$TARGET_PATH"; then
                echo "❌ 自动恢复失败，旧内核仍保存在 $BACKUP_PATH。" >&2
                status=1
            fi
        fi
    fi
    if [ -n "$WORK_DIR" ]; then rm -rf -- "$WORK_DIR"; fi
    if [ "$LOCK_HELD" = true ]; then rmdir -- "$LOCK_DIR" || true; fi
    exit "$status"
}
trap cleanup EXIT
trap 'echo "❌ 内核更新失败（第 $LINENO 行），旧内核及备份已保留。" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM

# BEGIN SHARED GITHUB DOWNLOADER
# 默认优先使用列表首项。修改列表后运行 sync_download_helpers.py 更新三个独立脚本。
if [ -z "${GITHUB_PROXIES+x}" ]; then
    GITHUB_PROXIES='https://gh.jjj.gv.uy
https://gh-proxy.com
https://fastly.jsdelivr.net
https://gh.acmsz.top
https://cdn.jsdelivr.net
https://github.chenc.dev'
fi
export GITHUB_PROXIES

# 部分代理会改写脚本中的 GitHub 链接，因此在运行时拼接原始地址。
GITHUB_HTTPS='https://'

download_file() {
    local url="$1" output="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fSL --compressed --connect-timeout 8 --max-time 900 --speed-limit 1024 --speed-time 8 -o "$output" "$url"
    elif command -v wget >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            timeout 900 wget --timeout=8 --tries=1 -O "$output" "$url"
        else
            wget --timeout=8 --tries=1 -O "$output" "$url"
        fi
    else
        echo "❌ 需要 curl 或 wget。" >&2
        return 1
    fi
}

proxy_url() {
    local proxy="${1%/https://}" url="$2" owner repo ref path
    proxy="${proxy%/}"
    case "$proxy" in
        http://*|https://*) ;;
        *) proxy="https://$proxy" ;;
    esac
    case "$proxy" in
        https://fastly.jsdelivr.net|https://cdn.jsdelivr.net)
            # jsDelivr 仅支持仓库文件，不能代理 GitHub API、ZIP 或 Release。
            local raw_base="${GITHUB_HTTPS}raw.githubusercontent.com/"
            [[ "$url" == "$raw_base"* ]] || return 1
            IFS=/ read -r owner repo ref path <<< "${url#"$raw_base"}"
            printf '%s/gh/%s/%s@%s/%s\n' "$proxy" "$owner" "$repo" "$ref" "$path"
            ;;
        *) printf '%s/%s\n' "$proxy" "$url" ;;
    esac
}

probe_archive() {
    local url="$1" output="$2" magic="$3" bytes last
    bytes=${#magic}
    last=$((bytes - 1))
    # 只取实际文件头；即使代理忽略 Range，也在读完所需字节后关闭管道。
    if command -v curl >/dev/null 2>&1; then
        curl -fSL --compressed --connect-timeout 5 --max-time 6 --range "0-$last" -o - "$url" 2>/dev/null | head -c "$bytes" > "$output" || true
    else
        timeout 6 wget --timeout=5 --tries=1 --header="Range: bytes=0-$last" -O - "$url" 2>/dev/null | head -c "$bytes" > "$output" || true
    fi
    [[ "$(cat "$output")" == "$magic" ]]
}

prioritize_archive_sources() {
    local output="$1" magic="$2" probe_dir index pid
    shift 2
    local candidates=("$@") pids=() ready=()
    # 最后一项为 GitHub 直连，始终留作最后的回退地址。
    if ! probe_dir=$(mktemp -d "${output}.probe.XXXXXX"); then
        printf '%s\n' "$@"
        return
    fi
    echo "🔎 首选代理失败，并行检测其余代理的文件响应（最多约 6 秒）..." >&2
    for ((index=0; index<${#candidates[@]}-1; index++)); do
        (
            if probe_archive "${candidates[index]}" "$probe_dir/$index" "$magic"; then
                printf '%s\n' "$index" >> "$probe_dir/ready"
            fi
        ) 2>/dev/null &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" || true; done
    if [ -s "$probe_dir/ready" ]; then
        while IFS= read -r index; do
            ready[index]=1
            printf '%s\n' "${candidates[index]}"
        done < "$probe_dir/ready"
    fi
    for index in "${!candidates[@]}"; do
        if [ -z "${ready[index]:-}" ]; then
            printf '%s\n' "${candidates[index]}"
        fi
    done
    rm -rf -- "$probe_dir"
}

smart_download() {
    local url="$1" output="$2" validator="$3" magic="${4:-}" proxy source
    local proxies=() sources=()
    # 旧代理可能把上游地址改为「代理/https://主机/路径」或「代理/主机/路径」。
    # 先还原 GitHub 地址，所有候选及直连回退均从原始地址生成。
    if [[ "$url" =~ ^https?://.+/((api\.github\.com|raw\.githubusercontent\.com|github\.com)/.+)$ ]]; then
        url="${GITHUB_HTTPS}${BASH_REMATCH[1]}"
    fi
    if [ -n "${GITHUB_PROXY+x}" ]; then
        # 保留单代理覆盖行为；显式空值表示只使用直连。
        if [ -n "$GITHUB_PROXY" ]; then proxies=("$GITHUB_PROXY"); fi
    else
        read -r -a proxies <<< "${GITHUB_PROXIES//$'\n'/ }"
    fi
    for proxy in "${proxies[@]:-}"; do
        [ -n "$proxy" ] || continue
        if source=$(proxy_url "$proxy" "$url"); then
            sources+=("$source")
            # 兼容原有单代理设置使用的不带协议前缀的 GitHub 地址。
            if [ -n "${GITHUB_PROXY+x}" ] && [[ "$source" == */"$url" ]]; then
                sources+=("${source%"$url"}${url#https://}")
            fi
        fi
    done
    sources+=("$url")
    while [ -n "${sources[0]:-}" ]; do
        source="${sources[0]}"
        sources=("${sources[@]:1}")
        rm -f -- "$output"
        echo "🔗 尝试下载：$source"
        if download_file "$source" "$output" && [ -s "$output" ] && "$validator" "$output"; then
            echo "✅ 下载并校验成功：$source"
            return 0
        fi
        echo "⚠️ 下载超时或校验失败，切换到下一地址：$source" >&2
        # 首选地址下载失败后，才探测其余归档代理，并且只探测一次。
        if [ -n "$magic" ]; then
            if [ -n "${sources[0]:-}" ] && [ "${#sources[@]}" -gt 2 ] && command -v head >/dev/null 2>&1 &&
                { command -v curl >/dev/null 2>&1 || command -v timeout >/dev/null 2>&1; }; then
                mapfile -t sources < <(prioritize_archive_sources "$output" "$magic" "${sources[@]}")
            fi
            magic=""
        fi
    done
    rm -f -- "$output"
    return 1
}
# END SHARED GITHUB DOWNLOADER

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        echo "❌ 校验文件要求 sha256sum 或 shasum。" >&2
        return 1
    fi
}

validate_checksum() {
    local hash name extra
    if read -r hash name extra < "$1" && [[ "$hash" =~ ^[[:xdigit:]]{64}$ && "${name#\*}" == "$ASSET_NAME" && -z "$extra" ]]; then
        return 0
    fi
    CHECKSUM_INVALID=true
    return 1
}

validate_core() {
    local archive="$1" actual
    tar -tzf "$archive" > "$WORK_DIR/members.txt" || return 1
    if ! awk '/^\// || /(^|\/)\.\.(\/|$)/ { bad=1 } END { exit bad }' "$WORK_DIR/members.txt"; then
        echo "❌ 内核包包含异常路径。" >&2
        return 1
    fi
    if [ -n "$EXPECTED_HASH" ]; then
        actual=$(sha256_file "$archive") || return 1
        if [ "$actual" != "${EXPECTED_HASH,,}" ]; then
            echo "❌ 内核包 SHA256 不匹配。" >&2
            return 1
        fi
    fi
}

echo "========================================================="
echo "🚀 MoviePilot 浏览器内核更新器"
echo "========================================================="
DEFAULT_DOCKER_PATH="${DOCKER_PATH:-/vol1/1000/docker}"
read -r -p "📂 请输入 docker 根目录路径 [默认: $DEFAULT_DOCKER_PATH]: " USER_INPUT
BASE_PATH="${USER_INPUT:-$DEFAULT_DOCKER_PATH}"
if [[ "$BASE_PATH" != /* || "$BASE_PATH" == / || "$BASE_PATH" == *$'\n'* || "$BASE_PATH" == *$'\r'* ]]; then
    echo "❌ 必须提供非根目录的绝对路径。" >&2
    exit 1
fi
case "$(uname -m)" in
    x86_64) MP_ARCH=amd64 ;;
    aarch64|arm64) MP_ARCH=arm64 ;;
    *) echo "❌ 不支持的 CPU 架构。" >&2; exit 1 ;;
esac
mkdir -p -- "$BASE_PATH"
BASE_PATH=$(cd "$BASE_PATH" && pwd -P)
if [ "$BASE_PATH" = / ]; then
    echo "❌ 部署路径不能解析为根目录。" >&2
    exit 1
fi
mkdir -p -- "$BASE_PATH/moviepilot-v2"
CORE_PARENT=$(cd "$BASE_PATH/moviepilot-v2" && pwd -P)
TARGET_PATH="$CORE_PARENT/core"
if [ -L "$TARGET_PATH" ] || { [ -e "$TARGET_PATH" ] && [ ! -d "$TARGET_PATH" ]; }; then
    echo "❌ core 必须是普通目录，不能是链接或文件。" >&2
    exit 1
fi
LOCK_DIR="$CORE_PARENT/.core-update.lock"
if ! mkdir -- "$LOCK_DIR"; then
    echo "❌ 已有内核更新正在执行；若上次被强制终止，请确认无更新进程后移除 $LOCK_DIR。" >&2
    exit 1
fi
LOCK_HELD=true
WORK_DIR=$(mktemp -d "$CORE_PARENT/.core-update.XXXXXX")
ASSET_NAME="mp-core-all-${MP_ARCH}.tar.gz"
DOWNLOAD_URL="${GITHUB_HTTPS}github.com/warptr/docker/releases/download/v2-latest/$ASSET_NAME"
EXPECTED_HASH=""
if smart_download "$DOWNLOAD_URL.sha256" "$WORK_DIR/$ASSET_NAME.sha256" validate_checksum; then
    read -r EXPECTED_HASH _ < "$WORK_DIR/$ASSET_NAME.sha256"
else
    if [ "$CHECKSUM_INVALID" = true ]; then
        echo "❌ 已收到校验文件，但格式无效；拒绝跳过 SHA256 校验。" >&2
        exit 1
    fi
    # 旧版 v2-latest 没有伴随校验文件，保留兼容并说明验证范围。
    echo "⚠️ 校验文件不可用：兼容旧版 Release，仅检查压缩包完整性和目录结构。" >&2
fi
echo "📥 正在下载并校验内核，旧版本暂不改动..."
smart_download "$DOWNLOAD_URL" "$WORK_DIR/$ASSET_NAME" validate_core $'\x1f\x8b'
mkdir "$WORK_DIR/new-core"
tar -xzpf "$WORK_DIR/$ASSET_NAME" -C "$WORK_DIR/new-core"
shopt -s nullglob dotglob
ENTRIES=("$WORK_DIR/new-core/"*)
BROWSERS=("$WORK_DIR/new-core/"chromium-*)
if [ "${#BROWSERS[@]}" -ne 1 ] || [ ! -x "${BROWSERS[0]}/chrome" ]; then
    echo "❌ 内核包缺少唯一的 chromium 目录或可执行 chrome。" >&2
    exit 1
fi
for entry in "${ENTRIES[@]}"; do
    case "$(basename "$entry")" in
        chromium-*|.last_update_check|.welcome_shown) ;;
        *) echo "❌ 内核包顶层结构异常：$entry" >&2; exit 1 ;;
    esac
done

echo "📦 校验和解压成功，开始替换内核..."
if [ -d "$TARGET_PATH" ]; then
    BACKUP_PATH="$CORE_PARENT/core.backup.$(date +%Y%m%d-%H%M%S).$$"
    mv -- "$TARGET_PATH" "$BACKUP_PATH"
fi
mv -- "$WORK_DIR/new-core" "$TARGET_PATH"
PROMOTED=true
echo "✅ 内核更新完成：$TARGET_PATH"
if [ -n "$BACKUP_PATH" ]; then echo "📂 上一版本备份：$BACKUP_PATH"; fi
echo "🐳 请重建或重启 MoviePilot 容器，以重新挂载新的内核目录。"
