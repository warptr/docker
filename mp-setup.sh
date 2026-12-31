#!/bin/bash
set -Eeuo pipefail

TMP_DIR=""
ENV_TMP=""
cleanup() {
    local status=$?
    if [ -n "$ENV_TMP" ]; then rm -f -- "$ENV_TMP"; fi
    if [ -n "$TMP_DIR" ]; then rm -rf -- "$TMP_DIR"; fi
    return "$status"
}
trap cleanup EXIT
trap 'echo "❌ 部署失败（第 $LINENO 行），请查看上方错误；已有配置和备份已保留。" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM

echo "======================================="
echo "  NAS Docker 交互式部署脚本"
echo "======================================="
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

validate_zip() {
    if command -v unzip >/dev/null 2>&1; then
        unzip -tq "$1" >/dev/null
    elif command -v 7zz >/dev/null 2>&1; then
        7zz t "$1" >/dev/null
    elif command -v 7z >/dev/null 2>&1; then
        7z t "$1" >/dev/null
    else
        echo "❌ 需要 unzip、7zz 或 7z。" >&2
        return 1
    fi
}


extract_zip() {
    local archive="$1" destination="$2"
    mkdir -p -- "$destination"
    if command -v unzip >/dev/null 2>&1; then
        unzip -qo "$archive" -d "$destination"
    elif command -v 7zz >/dev/null 2>&1; then
        7zz x "$archive" -o"$destination" -y >/dev/null
    else
        7z x "$archive" -o"$destination" -y >/dev/null
    fi
}

validate_deployment_archive() {
    local archive="$1" root="$TMP_DIR/source/docker-${SELECTED_COMMIT}"
    validate_zip "$archive" || return 1
    rm -rf -- "$TMP_DIR/source"
    extract_zip "$archive" "$TMP_DIR/source" || return 1
    local roots=("$TMP_DIR/source/"*/)
    if [ "${#roots[@]}" -ne 1 ] || [ "${roots[0]}" != "$root/" ]; then
        echo "❌ 安装包提交号不匹配，可能是代理缓存的旧 ZIP。" >&2
        return 1
    fi
    if [ ! -f "$root/docker/moviepilot-v2/docker-compose.yml" ] || [ ! -f "$root/update_mp_core.sh" ]; then
        echo "❌ 安装包缺少 Compose 文件或内核更新脚本。" >&2
        return 1
    fi
    bash -n "$root/update_mp_core.sh"
}

read_env_path() {
    local file="$1" key="$2" line value="" result=""
    local single_quoted="^'([^']*)'[[:space:]]*(#.*)?$"
    local double_quoted='^"([^"]*)"[[:space:]]*(#.*)?$'
    if [ ! -f "$file" ]; then return 0; fi
    # 只读取路径键，不 source/eval 分支中的 .env。
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*$key[[:space:]]*=(.*)$ ]]; then
            value="${BASH_REMATCH[1]}"
            value="${value#"${value%%[![:space:]]*}"}"
            value="${value%"${value##*[![:space:]]}"}"
            if [[ "$value" =~ $single_quoted || "$value" =~ $double_quoted ]]; then
                value="${BASH_REMATCH[1]}"
            elif [[ "$value" == \"* || "$value" == \'* ]]; then
                echo "❌ 分支 .env 中的 $key 引号格式无效。" >&2
                return 1
            else
                value="${value%%[[:space:]]#*}"
                value="${value%"${value##*[![:space:]]}"}"
            fi
            result="$value"
        fi
    done < "$file"
    printf '%s' "$result"
}

TMP_DIR=$(mktemp -d)
if [ "$#" -gt 2 ] || { [ "$#" -gt 0 ] && ! [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; }; then
    echo "❌ 请提供有效的分支名及可选的提交号，或不带参数运行以选择分支。" >&2
    exit 1
fi
if [ "$#" -eq 2 ]; then
    if ! [[ "$2" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "❌ 必须提供完整的 Git 提交号。" >&2
        exit 1
    fi
    SELECTED_BRANCH="$1"
    SELECTED_COMMIT="${2,,}"
else
    echo "正在连接 GitHub 获取分支列表..."
    if ! fetch_branches "$TMP_DIR/branches.json"; then
        echo "❌ 未能获取有效的分支列表。" >&2
        exit 1
    fi
fi
if [ "$#" -eq 0 ]; then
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
elif [ "$#" -eq 1 ]; then
    SELECTED_BRANCH="$1"
    SELECTED_COMMIT=""
    for i in "${!BRANCHES[@]}"; do
        if [ "${BRANCHES[$i]}" = "$SELECTED_BRANCH" ]; then
            SELECTED_COMMIT="${BRANCH_COMMITS[$i]}"
            break
        fi
    done
    if [ -z "$SELECTED_COMMIT" ]; then
        echo "❌ 未找到指定分支的提交：$SELECTED_BRANCH" >&2
        exit 1
    fi
fi
echo "-> 已选择分支: $SELECTED_BRANCH"
echo "📌 正在使用提交：$SELECTED_COMMIT"

ZIP_URL="${GITHUB_HTTPS}github.com/warptr/docker/archive/${SELECTED_COMMIT}.zip"
echo "📦 正在下载并校验分支代码..."
shopt -s nullglob
smart_download "$ZIP_URL" "$TMP_DIR/archive.zip" validate_deployment_archive $'PK\x03\x04'
EXTRACTED_ROOT="$TMP_DIR/source/docker-${SELECTED_COMMIT}/"
SOURCE_COMPOSE="${EXTRACTED_ROOT}docker/moviepilot-v2/docker-compose.yml"
SOURCE_UPDATER="${EXTRACTED_ROOT}update_mp_core.sh"

SOURCE_ENV="${EXTRACTED_ROOT}docker/moviepilot-v2/.env"
DEFAULT_DOCKER_PATH=$(read_env_path "$SOURCE_ENV" DOCKER_PATH)
DEFAULT_MEDIA_PATH=$(read_env_path "$SOURCE_ENV" MEDIA_PATH)
if [ -z "$DEFAULT_DOCKER_PATH" ] || [ -z "$DEFAULT_MEDIA_PATH" ]; then
    echo "提示：所选分支的 .env 未配置完整路径，缺失的路径请手动输入。"
fi

case "$SELECTED_BRANCH" in
    zspace|zspace-arm|zspace-z4s)
        echo "📂 极空间安装路径查询："
        echo "   Docker → Compose → 新增项目 → 查询路径 → 选择目标文件夹 → 复制路径。"
        echo "   请分别查询 Docker 安装目录和媒体目录，并在下方粘贴完整的主机路径。"
        echo "   路径中的用户名一般是完整手机号；若带 a、b 等字母后缀，也要一并填写。"
        echo "   sata11、nvme11 等存储池名称以查询结果为准；158******** 是占位符，不能直接使用。"
        echo "   若下方默认路径仍包含占位符，请替换为实际用户名和存储池后再输入。"
        ;;
esac

read -r -p "请输入 DOCKER_PATH [默认: ${DEFAULT_DOCKER_PATH:-未配置，必须手动输入}]: " INPUT_DOCKER
DOCKER_PATH=${INPUT_DOCKER:-$DEFAULT_DOCKER_PATH}
read -r -p "请输入 MEDIA_PATH [默认: ${DEFAULT_MEDIA_PATH:-未配置，必须手动输入}]: " INPUT_MEDIA
MEDIA_PATH=${INPUT_MEDIA:-$DEFAULT_MEDIA_PATH}
for path in "$DOCKER_PATH" "$MEDIA_PATH"; do
    if [[ "$path" == *'*'* ]]; then
        echo "❌ 路径中仍有星号占位符，请通过极空间查询路径并填写实际用户名和存储池。" >&2
        exit 1
    fi
    if [[ "$path" != /* || "$path" == / || "$path" == *$'\n'* || "$path" == *$'\r'* ]]; then
        echo "❌ 部署路径必须是非根目录的绝对路径，且不能包含换行。" >&2
        exit 1
    fi
done
mkdir -p -- "$DOCKER_PATH" "$MEDIA_PATH"
DOCKER_PATH=$(cd "$DOCKER_PATH" && pwd -P)
MEDIA_PATH=$(cd "$MEDIA_PATH" && pwd -P)
if [ "$DOCKER_PATH" = / ] || [ "$MEDIA_PATH" = / ]; then
    echo "❌ 部署路径不能解析为根目录。" >&2
    exit 1
fi
cd "$DOCKER_PATH"
if command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
else
    echo "❌ 未找到可用的 Docker Compose。" >&2
    exit 1
fi

# 媒体预设先完整解压到临时目录，再只补齐缺失文件。
if [ -f "${EXTRACTED_ROOT}media.zip" ]; then
    validate_zip "${EXTRACTED_ROOT}media.zip"
    extract_zip "${EXTRACTED_ROOT}media.zip" "$TMP_DIR/media"
    cp -Rn "$TMP_DIR/media/." "$MEDIA_PATH/"
fi

DEPLOY_DIR="$DOCKER_PATH/moviepilot-v2"
BACKUP_DIR="$DOCKER_PATH/.nas-deploy-backups/$(date +%Y%m%d-%H%M%S)-$$"
for file in docker-compose.yml .env; do
    if [ -e "$DEPLOY_DIR/$file" ]; then
        mkdir -p "$BACKUP_DIR"
        cp -p "$DEPLOY_DIR/$file" "$BACKUP_DIR/$file"
    fi
done
# 数据库、账号、插件和用户修改的配置均不覆盖。
cp -Rn "${EXTRACTED_ROOT}docker/." "$DOCKER_PATH/"
cp "$SOURCE_COMPOSE" "$DEPLOY_DIR/docker-compose.yml"

# 只更新用户本次选择的两个路径变量，保留 .env 中的其他设置。
ENV_TMP=$(mktemp "$DEPLOY_DIR/.env.XXXXXX")
if [ -f "$DEPLOY_DIR/.env" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ ! "$line" =~ ^[[:space:]]*(DOCKER_PATH|MEDIA_PATH)[[:space:]]*= ]]; then
            printf '%s\n' "$line" >> "$ENV_TMP"
        fi
    done < "$DEPLOY_DIR/.env"
fi
printf "DOCKER_PATH='%s'\nMEDIA_PATH='%s'\n" "${DOCKER_PATH//\'/\\\'}" "${MEDIA_PATH//\'/\\\'}" >> "$ENV_TMP"
mv -f "$ENV_TMP" "$DEPLOY_DIR/.env"
cd "$DEPLOY_DIR"
# 防止调用者的同名环境变量覆盖交互输入。
export DOCKER_PATH MEDIA_PATH
"${COMPOSE[@]}" config -q
echo "⚙️ 正在初始化浏览器内核..."
printf '%s\n' "$DOCKER_PATH" | bash "$SOURCE_UPDATER"

echo "🚀 正在启动 Docker 容器..."
"${COMPOSE[@]}" up -d
# 内核目录经过替换，需要重建 MoviePilot 的 bind mount。
"${COMPOSE[@]}" up -d --no-deps --force-recreate moviepilot

# 不要求镜像新增 HEALTHCHECK；若已有检查则等待 healthy，否则检查 running。
ready=false
services_output=$("${COMPOSE[@]}" config --services)
mapfile -t SERVICES <<< "$services_output"
if [ -z "$services_output" ]; then
    echo "❌ Compose 未返回任何服务。" >&2
    exit 1
fi
for attempt in {1..30}; do
    ready=true
    for service in "${SERVICES[@]}"; do
        ids=$("${COMPOSE[@]}" ps -q "$service")
        if [ -z "$ids" ]; then ready=false; break; fi
        for id in $ids; do
            state=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id")
            case "$state" in
                'running healthy'|'running none') ;;
                *unhealthy*|exited*|dead*)
                    echo "❌ 容器 $service 状态异常：$state" >&2
                    exit 1
                    ;;
                *) ready=false ;;
            esac
        done
    done
    if [ "$ready" = true ] && [ "${#SERVICES[@]}" -gt 0 ]; then break; fi
    ready=false
    sleep 2
done
if [ "$ready" != true ]; then
    echo "❌ 容器未在 60 秒内进入运行/健康状态，请检查容器日志。" >&2
    exit 1
fi
if [ -d "$BACKUP_DIR" ]; then echo "📂 部署文件备份：$BACKUP_DIR"; fi
echo "✅ 部署完成！当前运行分支：$SELECTED_BRANCH"
echo "提示：未配置 HEALTHCHECK 的镜像仅确认容器正在运行。"
