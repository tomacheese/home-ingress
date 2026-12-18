#!/bin/sh
# 公開 IPv4 を Cloudflare の trace と ipify の 2 か所で検出し、両方が一致したときだけ、
# Zero Trust の Gateway List のうち、自分の出口の枠（description が egress:<EGRESS_ID>）だけを <IP>/32 に更新する。
# 相手の出口の枠には触らない。自分の枠が無いときは、検出値と同じ無コメントのアイテムを取り込むか、追加する。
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

case "${EGRESS_ID:-}" in
pppoe | ipoe) ;;
*)
	echo "error: EGRESS_ID must be pppoe or ipoe" >&2
	exit 1
	;;
esac
SLOT="egress:$EGRESS_ID"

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
	want="$ip/32"
	plan=$(echo "$resp" | jq -c --arg want "$want" --arg slot "$SLOT" '
		[.result[]? | (if type == "array" then .[] else . end) | {value: .value, description: (.description // "")}] as $items
		| ($items | map(select(.value == $want and .description != "" and .description != $slot))) as $clash
		| if ($clash | length) > 0 then {clash: $clash[0].description}
		  else ($items | map(select(.description == $slot))) as $own
			| ($items | map(select(.value == $want and .description == ""))) as $adopt
			| if ($own | any(.value == $want))
			  then {append: [], remove: ($own | map(select(.value != $want) | .value) | unique)}
			  else {append: [{value: $want, description: $slot}], remove: ((($adopt | map(.value)) + ($own | map(.value))) | unique)}
			  end
		  end') || {
		log "error: could not read list items"
		return 1
	}
	clash=$(echo "$plan" | jq -r '.clash // empty')
	if [ -n "$clash" ]; then
		log "error: $want is already held by another entry ($clash)"
		return 1
	fi
	if echo "$plan" | jq -e '(.append | length) == 0 and (.remove | length) == 0' >/dev/null; then
		log "unchanged: $want ($SLOT)"
		return 0
	fi
	resp=$(api PATCH "/accounts/$CF_ACCOUNT_ID/gateway/lists/$list_id" --data "$plan") || {
		log "error: list update request failed"
		return 1
	}
	if echo "$resp" | jq -e '.success == true' >/dev/null; then
		log "updated: $want ($SLOT)"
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
