#!/usr/bin/env bash
# Local harness for `sb update core`. Runs update() from src/core.sh and all of
# src/download.sh against a fake GitHub and fake cores: shell scripts that
# answer `version` and `check` the way a stock or a stats build does.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d /tmp/sb-update-test.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: [$2] lacks [$3]" ;; esac; }
type -P sha256sum >/dev/null || sha256sum() { shasum -a 256 "$@"; }

extract_fn() { awk "/^$1\\(\\) \\{/,/^\\}/" "$ROOT/src/core.sh"; }

# --- fake GitHub -------------------------------------------------------------
WEB=$TMP/web
# fake_core <file> <version> <stats|stock> [dies|loops]; `pid` is the process
# a restart into it gives
fake_core() {
    cat >"$1" <<CORE
#!/bin/bash
case \$1 in
version) echo "sing-box version $2"; echo "Tags: with_clash_api$([ "$3" = stats ] && echo ,with_v2ray_api)" ;;
check) [ $3 = stats ] || ! grep -qs v2ray_api "\$3" "\$5"/*.json || { echo "v2ray api is not included in this build"; exit 1; } ;;
pid) case "${4:-}" in dies) ;; loops) echo \$\$ ;; *) cksum <\$0 | cut -d ' ' -f1 ;; esac ;;
esac
CORE
    chmod +x "$1"
}
# publish <repo> <version> <stats|stock> [dies|loops]
publish() {
    local dir=$WEB/$1/releases/download/v$2 name=sing-box-$2-linux-amd64
    mkdir -p "$dir" "$TMP/pack/$name"
    fake_core "$TMP/pack/$name/sing-box" "$2" "$3" "${4:-}"
    echo licence >"$TMP/pack/$name/LICENSE"
    tar czf "$dir/$name.tar.gz" -C "$TMP/pack" "$name"
    (cd "$dir" && sha256sum "$name.tar.gz" >SHA256SUMS)
}
STOCK=SagerNet/sing-box STATS=LatticeNet/sing-box-core
publish $STOCK 1.14.8 stock
publish $STOCK 1.13.19 stock
publish $STATS 1.13.14-lattice.alpha.2 stats
publish $STATS 1.13.19-lattice.alpha.2 stats
publish $STATS 1.13.19-lattice.alpha.10 stats
publish $STATS 1.14.7-lattice.alpha.3 stats
publish $STATS 1.14.9-lattice.alpha.3 stats dies
publish $STATS 1.14.10-lattice.alpha.3 stats loops

# --- the script under test ---------------------------------------------------
. "$ROOT/src/download.sh"
eval "$(extract_fn update)"
eval "$(extract_fn restart_updated_core)"
eval "$(extract_fn core_stays_up)"
load() { :; }
msg() { echo -e "$@"; }
_green() { echo "$@"; }
err() { echo -e "ERR $*"; exit 1; }
# The network: the list and the checksums come through fetch_verified, the
# archive through _wget.
LIST=
fetch_verified() {
    echo "verified $1" >>"$TMP/net"
    case $1 in
    https://api.github.com/repos/$STATS/releases\?*) [ "$LIST" ] && printf '[%s]' "$LIST" >"$2" ;;
    https://github.com/*) cp "$WEB/${1#https://github.com/}" "$2" 2>/dev/null ;;
    esac
}
_wget() {
    echo "wget $*" >>"$TMP/net"
    case "$*" in
    *api.github.com/repos/$STOCK/releases/latest*) echo '  "tag_name": "v1.14.8",' ;;
    *" -O "*) local url; for url in "$@"; do case $url in https://*) break ;; esac; done
        cp "$WEB/${url#https://github.com/}" "${!#}" 2>/dev/null ;;
    esac
}
# A restart runs whatever core is in place then; `stuck` is one that does nothing.
manage() { echo "$1" >>"$TMP/manage"; [ -f "$TMP/stuck" ] || cp "$is_core_bin" "$TMP/running"; }
# Processes as pgrep -f sees them. The neighbour is another service running the
# same binary with its own config: `steady`, or `cycling` through pids.
NEIGHBOUR=steady
pgrep() {
    local pid cmd
    {
        [ -f "$TMP/running" ] && echo "$("$TMP/running" pid) $is_core_bin run -c $is_config_json -C $is_conf_dir"
        [ $NEIGHBOUR = steady ] && pid=777 || { echo x >>"$TMP/cycle"; pid=900$(wc -l <"$TMP/cycle" | tr -d ' '); }
        echo "$pid $is_core_bin run -c $TMP/other/bank.json"
    } | while read -r pid cmd; do [[ $pid == [0-9]* && $cmd =~ $2 ]] && echo "$pid"; done
}
sleep() { :; }

is_core=sing-box is_core_name=sing-box is_arch=amd64
is_core_dir=$TMP/etc is_core_bin=$TMP/etc/bin/sing-box
is_config_json=$TMP/etc/config.json is_conf_dir=$TMP/etc/conf

# node <version> <stats|stock> <on|off>: a node running that core
node() {
    rm -rf "$is_core_dir" "$TMP/manage" "$TMP/net" "$TMP/stuck"
    mkdir -p "$is_core_dir/bin" "$is_conf_dir"
    : >"$TMP/manage"; : >"$TMP/net"
    fake_core "$is_core_bin" "$1" "$2"
    cp "$is_core_bin" "$TMP/running"
    if [ "$3" = on ]; then echo '{"experimental":{"v2ray_api":{}}}'; else echo '{}'; fi >"$is_config_json"
    LIST=$(for v in 1.14.7-lattice.alpha.3 1.13.19-lattice.alpha.10 1.13.19-lattice.alpha.2 1.13.14-lattice.alpha.2; do printf '{"tag_name": "v%s","name":"x"},' $v; done)
}
run() { # run update in a subshell, as one `sb` call
    out=$(set +u # the script is not written for it
        is_core_repo=$STOCK is_stats_core_repo=$STATS
        is_core_ver=$("$is_core_bin" version | head -n1 | cut -d " " -f3)
        is_new_ver='' proxy=''
        update core ${1:-} 2>&1)
    rc=$?
}
now() { "$is_core_bin" version | head -n1 | cut -d " " -f3; }
restarts() { wc -l <"$TMP/manage" | tr -d ' '; }
untouched() { # label version
    chk "$1: core unchanged" "$(now)" "$2"
    chk "$1: no restart" "$(restarts)" 0
    chk "$1: nothing left behind" "$(ls -A "$is_core_dir/bin" | tr '\n' ' ')" "sing-box "
}

# --- 1. the bug: a node that counts usage ------------------------------------
node 1.13.14-lattice.alpha.2 stats on
run
chk "stats node updates" "$rc $(now)" "0 1.14.7-lattice.alpha.3"
chk "one restart" "$(restarts)" 1
chk "previous core kept" "$("$is_core_bin.prev" version | head -n1)" "sing-box version 1.13.14-lattice.alpha.2"
chk "no staging left" "$(ls -A "$is_core_dir/bin" | tr '\n' ' ')" "LICENSE sing-box sing-box.prev "
chk "nothing fetched from the stock repo" "$(grep -c SagerNet "$TMP/net")" 0
run
chk "already newest" "$rc $(restarts)" "0 1"
has "already newest says so" "$out" "无需更新"

# --- 2. which repo -----------------------------------------------------------
node 1.13.14-lattice.alpha.2 stats off; run
chk "stats core with stats off stays on stats builds" "$(now)" 1.14.7-lattice.alpha.3
node 1.14.7 stock on; run
chk "a node broken by a stock core is repaired" "$rc $(now)" "0 1.14.7-lattice.alpha.3"
node 1.14.7 stock off; echo '{"experimental":{"v2ray_api":{}}}' >"$is_conf_dir/x.json"; run
chk "v2ray_api in conf/ counts too" "$(now)" 1.14.7-lattice.alpha.3
node 1.14.7 stock off; run
chk "a stock node still follows upstream" "$rc $(now) $(restarts)" "0 1.14.8 1"
chk "a stock node does not read the stats repo" "$(grep -c LatticeNet "$TMP/net")" 0
node 1.14.7 stock off; run 1.14.7-lattice.alpha.3
chk "a stock node can move to a stats build by name" "$rc $(now)" "0 1.14.7-lattice.alpha.3"

# --- 3. which version --------------------------------------------------------
node 1.13.14-lattice.alpha.2 stats on; run v1.13.19
chk "upstream version maps to its newest build" "$rc $(now)" "0 1.13.19-lattice.alpha.10"
node 1.13.14-lattice.alpha.2 stats on; run v1.13.14
chk "the running version is recognised" "$rc" 0
untouched "running version" 1.13.14-lattice.alpha.2
node 1.13.14-lattice.alpha.2 stats on; run v1.13.1
chk "a version without a build is refused" "$rc" 1
has "and says why" "$out" "没有 v1.13.1 的构建"
untouched "no build" 1.13.14-lattice.alpha.2
node 1.13.14-lattice.alpha.2 stats on; LIST=; run
chk "an unreadable release list is refused" "$rc" 1
has "unreadable list named" "$out" "版本列表失败"
untouched "no list" 1.13.14-lattice.alpha.2
LIST=; run 1.14.7-lattice.alpha.3
chk "a full version needs no list" "$rc $(now)" "0 1.14.7-lattice.alpha.3"

# --- 4. nothing changes unless the new core is good --------------------------
sums=$WEB/$STATS/releases/download/v1.14.7-lattice.alpha.3/SHA256SUMS
cp "$sums" "$TMP/sums"
node 1.13.14-lattice.alpha.2 stats on; sed 's/^......../00000000/' "$TMP/sums" >"$sums"; run
chk "a wrong checksum is refused" "$rc" 1; has "wrong checksum named" "$out" "校验和不符"; untouched "wrong checksum" 1.13.14-lattice.alpha.2
node 1.13.14-lattice.alpha.2 stats on; : >"$sums"; run
chk "a missing checksum is refused" "$rc" 1; has "missing checksum named" "$out" "校验和不符"; untouched "missing checksum" 1.13.14-lattice.alpha.2
cp "$TMP/sums" "$sums"
# A core that rejects the config, whatever the repo choice said.
node 1.14.7 stock off
eval "real_$(declare -f core_needs_stats)"; core_needs_stats() { return 1; }
echo '{"experimental":{"v2ray_api":{}}}' >"$is_config_json"; run
chk "a core that rejects the config is refused" "$rc" 1
has "with the core's own words" "$out" "v2ray api is not included"
untouched "rejected config" 1.14.7
eval "$(declare -f real_core_needs_stats | sed '1s/real_//')"

# --- 5. a core that passes the check but does not stay up --------------------
for v in 1.14.9 1.14.10; do
    [ $v = 1.14.9 ] && how=dies || how=loops
    node 1.13.14-lattice.alpha.2 stats on; run $v-lattice.alpha.3
    chk "$how: rolled back" "$rc $(now)" "1 1.13.14-lattice.alpha.2"
    chk "$how: restarted into each core once" "$(restarts)" 2
    has "$how: says so" "$out" "已换回 v1.13.14-lattice.alpha.2 并恢复运行"
    case "$out" in *更新成功*) bad "$how: claims success" ;; *) ok "$how: does not claim success" ;; esac
done

# --- 6. odd nodes ------------------------------------------------------------
node 1.13.14-lattice.alpha.2 stats on; touch "$TMP/stuck"; run
chk "a restart that did nothing is not success" "$rc $(now)" "1 1.13.14-lattice.alpha.2"
case "$out" in *更新成功*) bad "stuck: claims success" ;; *) ok "stuck: does not claim success" ;; esac
NEIGHBOUR=cycling; node 1.13.14-lattice.alpha.2 stats on; run
chk "a neighbour restarting does not roll back a good core" "$rc $(now)" "0 1.14.7-lattice.alpha.3"
NEIGHBOUR=steady
node 1.13.14-lattice.alpha.2 stats on; rm "$is_core_bin" "$TMP/running"; run 2>/dev/null
chk "a node that lost its core gets one" "$rc $(now)" "0 1.14.7-lattice.alpha.3"
# With is_dont_auto_exit err returns; nothing after a refusal may still run.
node 1.13.14-lattice.alpha.2 stats on
(set +u; err() { :; }; mktemp() { return 1; }; mv() { echo "mv $*" >>"$TMP/moved"; }
    is_core_repo=$STATS; tmpdir=$TMP/none; install_core /nonexistent)
chk "no staging directory, no mv" "$(cat "$TMP/moved" 2>/dev/null)" ""

echo "PASS=$PASS FAIL=$FAIL"
[ $FAIL -eq 0 ]
