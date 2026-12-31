#!/bin/bash
set -Eeuo pipefail

TMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_DIR"' EXIT
trap 'echo "❌ 分支安装失败（第 $LINENO 行）。" >&2' ERR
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

# BEGIN SHARED GITHUB BRANCHES
validate_branches() {
    local first records name sha
    first=$(awk 'NF { sub(/^[[:space:]]+/, ""); print substr($0, 1, 1); exit }' "$1")
    [[ "$first" == '[' ]] || return 1
    # GitHub 分支列表中的每个对象包含 name 和 commit.sha。
    records=$(grep -oE '"(name|sha)"[[:space:]]*:[[:space:]]*"[^"]+"' "$1" | awk -F'"' '
        $2 == "name" {
            if (name != "") exit 1
            name = $4
        }
        $2 == "sha" {
            if (sha != "") exit 1
            sha = $4
        }
        name != "" && sha != "" {
            print name "\t" sha
            name = ""
            sha = ""
        }
        END { if (name != "" || sha != "") exit 1 }
    ') || return 1
    BRANCHES=()
    BRANCH_COMMITS=()
    while IFS=$'\t' read -r name sha; do
        [ -n "$name" ] && [[ "$sha" =~ ^[[:xdigit:]]{40}$ ]] || return 1
        BRANCHES+=("$name")
        BRANCH_COMMITS+=("${sha,,}")
    done <<< "$records"
    [ -n "${BRANCHES[0]:-}" ]
}

fetch_branches() {
    local output="$1" api_url
    # 分支名会移动，避免代理重复返回旧分支列表。
    api_url="${GITHUB_HTTPS}api.github.com/repos/warptr/docker/branches?per_page=100&cachebust=$(date +%s)-$$"
    smart_download "$api_url" "$output" validate_branches
}
# END SHARED GITHUB BRANCHES

validate_script() {
    local first_line
    IFS= read -r first_line < "$1" || return 1
    case "$first_line" in
        '#!/bin/bash'|'#!/usr/bin/env bash') bash -n "$1" ;;
        *) echo "❌ 下载内容不是有效的 Bash 安装脚本。" >&2; return 1 ;;
    esac
}

echo "======================================="
echo "  NAS Docker 多分支部署引导器"
echo "======================================="
echo "正在连接 GitHub 获取分支列表..."
if ! fetch_branches "$TMP_DIR/branches.json"; then
    echo "❌ 未能获取有效的分支列表。" >&2
    exit 1
fi
echo "请选择你要部署的分支："
for i in "${!BRANCHES[@]}"; do echo "  $((i+1))) ${BRANCHES[$i]}"; done
read -r -p "请输入对应数字并回车: " choice
if ! [[ "$choice" =~ ^[0-9]{1,3}$ ]]; then
    echo "❌ 输入无效。" >&2
    exit 1
fi
choice=$((10#$choice))
if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#BRANCHES[@]}" ]; then
    echo "❌ 输入无效。" >&2
    exit 1
fi
SELECTED_BRANCH="${BRANCHES[$((choice-1))]}"
SELECTED_COMMIT="${BRANCH_COMMITS[$((choice-1))]}"
TARGET_SCRIPT_URL="${GITHUB_HTTPS}raw.githubusercontent.com/warptr/docker/${SELECTED_COMMIT}/mp-setup.sh"
echo "🔄 正在下载并校验 [$SELECTED_BRANCH] 分支的安装脚本..."
TMP_SCRIPT="$TMP_DIR/mp-setup.sh"
if ! smart_download "$TARGET_SCRIPT_URL" "$TMP_SCRIPT" validate_script; then
    echo "❌ 无法获取安装脚本。" >&2
    exit 1
fi
# 安装脚本与安装包使用同一提交，无需再次读取分支列表。
bash "$TMP_SCRIPT" "$SELECTED_BRANCH" "$SELECTED_COMMIT"
