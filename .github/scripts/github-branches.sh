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
