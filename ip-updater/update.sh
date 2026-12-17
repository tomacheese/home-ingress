#!/bin/sh
# 公開 IPv4 を Cloudflare の trace と ipify の 2 か所で検出し、両方が一致したときだけ、
# Zero Trust の Gateway List の中身を <IP>/32 の 1 件に差し替える。
# 検出や更新に失敗した回はリストを書き換えない。
set -u

CF_API_BASE=${CF_API_BASE:-https://api.cloudflare.com/client/v4}
TRACE_URL=${TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}
IPIFY_URL=${IPIFY_URL:-https://api.ipify.org}
LIST_NAME=${LIST_NAME:-home_ip}
INTERVAL_SECONDS=${INTERVAL_SECONDS:-300}

log() { echo "$(date -u +%FT%TZ) $*"; }

for v in CF_API_TOKEN CF_ACCOUNT_ID; do
	eval "val=\${$v:-}"
	if [ -z "$val" ]; then
		echo "error: $v is required" >&2
		exit 1
	fi
done

valid_ipv4() {
	echo "$1" | awk -F. 'NF == 4 { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1; exit 0 } { exit 1 }'
}

# detect_ip: 2 か所で検出した IPv4 が一致したときだけ、それを出力する
detect_ip() {
	a=$(curl -4 -fsS --max-time 10 "$TRACE_URL" 2>/dev/null | sed -n 's/^ip=//p' | tr -d '[:space:]')
	b=$(curl -4 -fsS --max-time 10 "$IPIFY_URL" 2>/dev/null | tr -d '[:space:]')
	valid_ipv4 "$a" && valid_ipv4 "$b" && [ "$a" = "$b" ] || return 1
	echo "$a"
}

# api METHOD PATH [curl args...]: トークンは設定として標準入力から渡し、プロセスの引数に出さない
api() {
	method=$1
	path=$2
	shift 2
	printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" |
		curl -fsS --max-time 20 -K - -X "$method" -H 'Content-Type: application/json' "$@" "$CF_API_BASE$path"
}

list_id=

resolve_list_id() {
	[ -n "$list_id" ] && return 0
	resp=$(api GET "/accounts/$CF_ACCOUNT_ID/gateway/lists?type=IP") || return 1
	list_id=$(echo "$resp" | jq -r --arg n "$LIST_NAME" '[.result[]? | select(.name == $n) | .id][0] // empty') || return 1
	[ -n "$list_id" ]
}

sync_once() {
	ip=$(detect_ip) || {
		log "skip: could not detect a consistent public IPv4"
		return 1
	}
	resolve_list_id || {
		log "error: could not find list $LIST_NAME"
		return 1
	}
	resp=$(api GET "/accounts/$CF_ACCOUNT_ID/gateway/lists/$list_id/items") || {
		log "error: could not get list items"
		return 1
	}
	cur=$(echo "$resp" | jq -c '[.result[]? | (if type == "array" then .[] else . end) | .value]') || return 1
	if echo "$cur" | jq -e --arg v "$ip/32" '. == [$v]' >/dev/null; then
		log "unchanged: $ip/32"
		return 0
	fi
	body=$(jq -nc --arg v "$ip/32" --argjson cur "$cur" \
		'{append: (if ($cur | index($v)) then [] else [{value: $v}] end), remove: ($cur - [$v])}')
	resp=$(api PATCH "/accounts/$CF_ACCOUNT_ID/gateway/lists/$list_id" --data "$body") || {
		log "error: list update request failed"
		return 1
	}
	if echo "$resp" | jq -e '.success == true' >/dev/null; then
		log "updated: $ip/32"
	else
		log "error: list update was rejected"
		return 1
	fi
}

trap 'exit 0' TERM INT

while :; do
	sync_once || true
	[ "${ONCE:-}" = 1 ] && exit 0
	sleep "$INTERVAL_SECONDS" &
	wait $!
done
