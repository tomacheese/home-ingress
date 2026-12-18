#!/bin/sh
# Cloudflare Access の App Launcher のブックマークを同期する。
# 望ましい集合は、全トンネルの ingress ホスト名（T。ワイルドカードの `*` を含むものは除く）と、各マシンの Traefik のルーターから作る
# {サービス}-{マシン}.{ドメイン}（R）の和。ブックマークの削除は、T にも R にも無いものだけ。
# 取得に失敗した回は削除しない。
set -u

CF_API_BASE=${CF_API_BASE:-https://api.cloudflare.com/client/v4}
LAUNCHER_MACHINES=${LAUNCHER_MACHINES:-tomapi nuts orange pine recpi}
INTERVAL_SECONDS=${INTERVAL_SECONDS:-600}
MAX_PAGES=100

log() { echo "$(date -u +%FT%TZ) $*"; }

for v in CF_API_TOKEN CF_ACCOUNT_ID INGRESS_DOMAIN; do
    eval "val=\${$v:-}"
    if [ -z "$val" ]; then
        echo "error: $v is required" >&2
        exit 1
    fi
done

INGRESS_DOMAIN=$(echo "$INGRESS_DOMAIN" | tr '[:upper:]' '[:lower:]')
case $INGRESS_DOMAIN in
    '' | *[!a-z0-9.-]* | .* | *. | -*)
        echo "error: invalid INGRESS_DOMAIN: $INGRESS_DOMAIN" >&2
        exit 1
        ;;
esac
for m in $LAUNCHER_MACHINES; do
    case $m in
        *[!a-z0-9]*)
            echo "error: invalid machine name: $m" >&2
            exit 1
            ;;
    esac
done

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 0' TERM INT

# api METHOD PATH [curl args...]: トークンは設定として標準入力から渡し、プロセスの引数に出さない
api() {
    method=$1
    path=$2
    shift 2
    printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" |
        curl -fsS --max-time 20 -K - -X "$method" -H 'Content-Type: application/json' "$@" \
            "$CF_API_BASE/accounts/$CF_ACCOUNT_ID$path"
}

# cf_list PATH EXTRA_QUERY JQ_FILTER: 全ページに jq を適用して出力する。途中で失敗したら 1 を返す
cf_list() {
    page=1
    while :; do
        [ "$page" -gt "$MAX_PAGES" ] && return 1
        resp=$(api GET "$1?page=$page&per_page=100$2") || return 1
        printf '%s\n' "$resp" | jq -e '.success == true' >/dev/null || return 1
        printf '%s\n' "$resp" | jq -r "$3" || return 1
        total=$(printf '%s\n' "$resp" | jq -r '.result_info.total_pages // 1') || return 1
        case $total in '' | *[!0-9]*) return 1 ;; esac
        [ "$page" -ge "$total" ] && return 0
        page=$((page + 1))
    done
}

# traefik_rules MACHINE: ルーターの rule を 1 行ずつ出力する。途中で失敗したら 1 を返す
traefik_rules() {
    if [ -n "${TRAEFIK_BASE:-}" ]; then
        base=$TRAEFIK_BASE/$1
    else
        base=https://traefik.$1.$INGRESS_DOMAIN
    fi
    page=1
    while :; do
        [ "$page" -gt "$MAX_PAGES" ] && return 1
        resp=$(curl -fsS --max-time 20 -D "$tmp/headers" "$base/api/http/routers?per_page=100&page=$page") || return 1
        printf '%s\n' "$resp" | jq -r 'if type == "array" then .[] | .rule // empty else error("not an array") end' || return 1
        next=$(tr '[:upper:]' '[:lower:]' <"$tmp/headers" | sed -n 's/^x-next-page: *\([0-9][0-9]*\).*/\1/p' | tail -n 1)
        [ -n "$next" ] && [ "$next" -gt "$page" ] || return 0
        page=$next
    done
}

# router_domains MACHINE: 標準入力の rule から、{サービス}-{マシン}.{ドメイン} と名前を「ドメイン<TAB>名前」で出力する。
# Traefik の応答は信頼しないため、{サービス}.{マシン}.{ドメイン}（サービスは 1 ラベル）の形のホスト名だけを通す。
router_domains() {
    jq -Rr --arg m "$1" --arg d "$INGRESS_DOMAIN" '
        scan("(?:^|[^A-Za-z])Host\\(([^)]*)\\)") | .[0] | scan("`([^`]*)`") | .[0] | ascii_downcase
        | select(test("^[a-z0-9]([a-z0-9-]*[a-z0-9])?\\." + $m + "\\." + ($d | gsub("\\."; "\\.")) + "$"))
        | (split(".")[0] + "-" + $m) as $label
        | select(($label | length) <= 63)
        | "\($label).\($d)\t\($label)"'
}

sync_once() {
    fetch_failed=
    : >"$tmp/tunnel" && : >"$tmp/router"

    bookmarks=$(cf_list /access/apps '' \
        '.result[]? | select(.type == "bookmark") | [.id, (.domain | ascii_downcase)] | @tsv') || {
        log "error: could not list bookmarks; skipping this run"
        return 1
    }
    printf '%s\n' "$bookmarks" | sed '/^$/d' >"$tmp/bookmarks"

    if tunnels=$(cf_list /cfd_tunnel '&is_deleted=false' '.result[]? | [.id, .name] | @tsv'); then
        printf '%s\n' "$tunnels" | sed '/^$/d' >"$tmp/tunnels"
        while IFS="$(printf '\t')" read -r id name; do
            if cfg=$(api GET "/cfd_tunnel/$id/configurations") &&
                printf '%s\n' "$cfg" | jq -e '.success == true' >/dev/null &&
                hosts=$(printf '%s\n' "$cfg" | jq -r '.result.config.ingress[]? | .hostname // empty | select(. != "" and (contains("*") | not)) | ascii_downcase'); then
                printf '%s\n' "$hosts" | sed '/^$/d' | while read -r h; do
                    printf '%s\t%s\n' "$h" "$name"
                done >>"$tmp/tunnel"
            else
                log "error: could not read the configuration of tunnel $name"
                fetch_failed=1
            fi
        done <"$tmp/tunnels"
    else
        log "error: could not list tunnels"
        fetch_failed=1
    fi

    for m in $LAUNCHER_MACHINES; do
        if rules=$(traefik_rules "$m"); then
            printf '%s\n' "$rules" | router_domains "$m" >>"$tmp/router"
        else
            log "error: could not read the routers of $m"
            fetch_failed=1
        fi
    done

    # 同じドメインは先に出たもの（トンネル）の名前を使う
    cat "$tmp/tunnel" "$tmp/router" | awk -F'\t' '!seen[$1]++' >"$tmp/desired"

    created=0
    awk -F'\t' 'FILENAME == ARGV[1] { have[$2] = 1; next } !($1 in have)' "$tmp/bookmarks" "$tmp/desired" >"$tmp/create"
    while IFS="$(printf '\t')" read -r domain name; do
        body=$(jq -nc --arg n "$name" --arg d "$domain" '{name: $n, type: "bookmark", domain: $d}')
        if api POST /access/apps --data "$body" | jq -e '.success == true' >/dev/null; then
            log "created: $domain ($name)"
            created=$((created + 1))
        else
            log "error: could not create $domain"
        fi
    done <"$tmp/create"

    deleted=0
    if [ -n "$fetch_failed" ]; then
        log "summary: created=$created deleted=0 (deletion skipped: incomplete fetch)"
        return 1
    fi
    awk -F'\t' 'FILENAME == ARGV[1] { want[$1] = 1; next } !($2 in want)' "$tmp/desired" "$tmp/bookmarks" >"$tmp/delete"
    while IFS="$(printf '\t')" read -r id domain; do
        if api DELETE "/access/apps/$id" | jq -e '.success == true' >/dev/null; then
            log "deleted: $domain"
            deleted=$((deleted + 1))
        else
            log "error: could not delete $domain"
        fi
    done <"$tmp/delete"
    log "summary: created=$created deleted=$deleted"
}

while :; do
    sync_once || true
    [ "${ONCE:-}" = 1 ] && exit 0
    sleep "$INTERVAL_SECONDS" &
    wait $!
done
