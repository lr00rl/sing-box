get_latest_version_from_redirect() {
    local repo=$1 latest_url final
    latest_url="https://github.com/${repo}/releases/latest"

    if [[ $(type -P curl) ]]; then
        local curl_args=(-fsSLI -o /dev/null -w '%{url_effective}')
        [[ $proxy ]] && curl_args+=(--proxy "$proxy")
        final=$(curl "${curl_args[@]}" "$latest_url" 2>/dev/null)
    else
        final=$(_wget -T 8 -t 1 --spider -S "$latest_url" 2>&1 | awk '/^[[:space:]]*Location: /{loc=$2} END{print loc}')
    fi

    echo "$final" | sed -n 's#.*/releases/tag/\(v[0-9][0-9A-Za-z._-]*\).*#\1#p' | head -n 1
}

get_latest_version() {
    case $1 in
    core)
        name=$is_core_name
        repo=$is_core_repo
        url="https://api.github.com/repos/${is_core_repo}/releases/latest?v=$RANDOM"
        ;;
    sh)
        name="$is_core_name 脚本"
        repo=$is_sh_repo
        url="https://api.github.com/repos/$is_sh_repo/releases/latest?v=$RANDOM"
        ;;
    caddy)
        name="Caddy"
        repo=$is_caddy_repo
        url="https://api.github.com/repos/$is_caddy_repo/releases/latest?v=$RANDOM"
        ;;
    esac
    latest_ver=$(_wget -qO- $url | grep tag_name | grep -E -o 'v[0-9][0-9A-Za-z._-]*')
    [[ $latest_ver ]] || latest_ver=$(get_latest_version_from_redirect "$repo")
    [[ ! $latest_ver ]] && {
        err "获取 ${name} 最新版本失败."
    }
    unset name url repo
}

# Fetch $1 into $2 with the certificate checked, which _wget does not do.
fetch_verified() {
    if [[ $(type -P curl) ]]; then
        local curl_args=(-fsSL --retry 3 --connect-timeout 15 -m 60 -o "$2")
        [[ $proxy ]] && curl_args+=(--proxy "$proxy")
        curl "${curl_args[@]}" "$1"
    else
        wget -q -t 3 -T 15 -O "$2" "$1"
    fi
}

# Succeeds when this node must take its core from is_stats_core_repo. A stock
# core exits at once on a config with experimental.v2ray_api, so a node whose
# core has the stats API, or whose config uses it, stays on the builds that
# have it. $1 is the version asked for, if any.
core_needs_stats() {
    [[ $1 == *-lattice.* ]] && return 0
    "$is_core_bin" version 2>/dev/null | grep with_v2ray_api >/dev/null && return 0
    grep -qs '"v2ray_api"' "$is_config_json" "$is_conf_dir"/*.json
}

# Print the newest is_stats_core_repo release, or with $1 (v1.13.19) the newest
# build of that upstream version. All its releases are prereleases, which
# releases/latest leaves out, so this reads the list. Returns 1 when the list
# cannot be read; prints nothing when it has no match.
get_stats_core_version() {
    local list
    list=$(mktemp) || return 1
    fetch_verified "https://api.github.com/repos/$is_stats_core_repo/releases?per_page=100" "$list" || {
        rm -f "$list"
        return 1
    }
    grep -Eo '"tag_name": *"v[0-9][0-9A-Za-z._-]*"' "$list" | grep -Eo 'v[0-9][0-9A-Za-z._-]*' |
        grep -F -- "$1-lattice." | sort -V | tail -n 1
    rm -f "$list"
}

# Compare $tmpfile with the SHA256SUMS of its release.
verify_stats_core() {
    local sums=$tmpdir/SHA256SUMS want
    fetch_verified "${link%/*}/SHA256SUMS" "$sums" || return 1
    want=$(awk -v f="${link##*/}" '$2 == f {print $1}' "$sums")
    [[ $want && $(sha256sum "$tmpfile" | cut -d ' ' -f1) == "$want" ]]
}

# Unpack the core archive $1 next to the running core and swap it in, or leave
# the node as it was. The new core must run on this machine and accept the
# config the service loads. The old one stays as $is_core_bin.prev.
install_core() {
    local new out
    # err returns instead of exiting under is_dont_auto_exit, hence the returns.
    new=$(mktemp -d "$is_core_dir/bin/.update.XXXXXX") || {
        err "无法创建临时目录, 未更新."
        return 1
    }
    # Upstream archives carry uid 1001, which must not own a binary root runs.
    if ! tar zxf "$1" --no-same-owner --strip-components 1 -C "$new" || [[ ! -f $new/$is_core ]]; then
        rm -rf "$new" "$tmpdir"
        err "$is_core_name 安装包不完整, 未更新."
        return 1
    fi
    chmod +x "$new/$is_core"
    if ! out=$("$new/$is_core" version 2>&1) ||
        ! out=$("$new/$is_core" check -c "$is_config_json" -C "$is_conf_dir" 2>&1); then
        rm -rf "$new" "$tmpdir"
        err "$is_core_name $latest_ver 无法使用当前配置, 未更新, 正在运行的版本不受影响:\n$(tail -n 5 <<<"$out")"
        return 1
    fi
    # Renames within one directory tree, so the core is never half written. The
    # previous one is a second link to the old file until then. A node that has
    # lost its core has nothing to keep.
    if { [[ -f $is_core_bin ]] && ! ln -f "$is_core_bin" "$is_core_bin.prev"; } || ! mv -f "$new"/* "$is_core_dir/bin/"; then
        rm -rf "$new" "$tmpdir"
        err "替换 $is_core_name 失败."
        return 1
    fi
    rm -rf "$new"
}

download() {
    latest_ver=$2
    [[ ! $latest_ver ]] && get_latest_version $1
    # tmp dir
    tmpdir=$(mktemp -u)
    [[ ! $tmpdir ]] && {
        tmpdir=/tmp/tmp-$RANDOM
    }
    mkdir -p $tmpdir
    case $1 in
    core)
        name=$is_core_name
        tmpfile=$tmpdir/$is_core.tar.gz
        link="https://github.com/${is_core_repo}/releases/download/${latest_ver}/${is_core}-${latest_ver:1}-linux-${is_arch}.tar.gz"
        download_file
        [[ $is_core_repo != "$is_stats_core_repo" ]] || verify_stats_core || {
            rm -rf $tmpdir
            err "$is_core_name $latest_ver 校验和不符或无法获取, 未更新."
            return 1
        }
        install_core "$tmpfile" || return 1
        ;;
    sh)
        name="$is_core_name 脚本"
        tmpfile=$tmpdir/sh.tar.gz
        link="https://github.com/${is_sh_repo}/releases/download/${latest_ver}/code.tar.gz"
        download_file
        tar zxf $tmpfile -C $is_sh_dir
        chmod +x $is_sh_bin ${is_sh_bin/$is_core/sb}
        ;;
    caddy)
        name="Caddy"
        tmpfile=$tmpdir/caddy.tar.gz
        # https://github.com/caddyserver/caddy/releases/download/v2.6.4/caddy_2.6.4_linux_amd64.tar.gz
        link="https://github.com/${is_caddy_repo}/releases/download/${latest_ver}/caddy_${latest_ver:1}_linux_${is_arch}.tar.gz"
        download_file
        tar zxf $tmpfile -C $tmpdir
        cp -f $tmpdir/caddy $is_caddy_bin
        chmod +x $is_caddy_bin
        ;;
    esac
    rm -rf $tmpdir
    unset latest_ver
}
download_file() {
    if ! _wget -t 5 -c $link -O $tmpfile; then
        rm -rf $tmpdir
        err "\n下载 ${name} 失败.\n"
    fi
}
