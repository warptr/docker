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
