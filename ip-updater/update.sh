#!/bin/sh
# 公開 IPv4 を Cloudflare の trace と ipify の 2 か所で検出し、両方が一致したときだけ、
# Zero Trust の Gateway List のうち、自分の出口の枠（description が egress:<EGRESS_ID>）だけを <IP>/32 に更新する。
# 相手の出口の枠には触らない。自分の枠が無いときは、検出値と同じ無コメントのアイテムを取り込むか、追加する。
# 検出や更新に失敗した回はリストを書き換えない。
# IPV6_ENABLED=1 のときは、IPv6 の検出（trace と ipify の 2 か所が一致）で得たアドレスの /64 を、
# 説明が egress:ipv6 の枠へ同じ流儀で反映する（EGRESS_ID とは無関係。ULA・リンクローカルは対象外）。
set -u

CF_API_BASE=${CF_API_BASE:-https://api.cloudflare.com/client/v4}
TRACE_URL=${TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}
IPIFY_URL=${IPIFY_URL:-https://api.ipify.org}
TRACE6_URL=${TRACE6_URL:-https://www.cloudflare.com/cdn-cgi/trace}
IPIFY6_URL=${IPIFY6_URL:-https://api6.ipify.org}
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
SLOT6="egress:ipv6"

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

# prefix64 ADDR: グローバルユニキャスト（2000::/3）の IPv6 の上位 64 ビットを、正規形（各グループの先頭の 0 と末尾の 0 のグループを省く。例: 2001:db8:1:2::/64、2001:db8::/64）で出力する。
# 16 進と : だけで、:: の展開後に 8 グループになるものだけを受け付ける。それ以外は何も出さずに失敗する。
prefix64() {
	echo "$1" | awk '
	{
		a = tolower($0)
		if (a !~ /^[0-9a-f:]+$/ || a ~ /:::/) exit 1
		i = index(a, "::")
		if (i > 0) {
			left = substr(a, 1, i - 1)
			right = substr(a, i + 2)
			if (index(right, "::") > 0) exit 1
			nl = (left == "") ? 0 : split(left, L, ":")
			nr = (right == "") ? 0 : split(right, R, ":")
			if (nl + nr > 7) exit 1
			for (k = 1; k <= 8; k++) g[k] = "0"
			for (k = 1; k <= nl; k++) g[k] = L[k]
			for (k = 1; k <= nr; k++) g[8 - nr + k] = R[k]
		} else {
			if (split(a, g, ":") != 8) exit 1
		}
		for (k = 1; k <= 8; k++) if (length(g[k]) < 1 || length(g[k]) > 4) exit 1
		if (length(g[1]) != 4 || substr(g[1], 1, 1) !~ /[23]/) exit 1
		for (k = 1; k <= 4; k++) { sub(/^0+/, "", g[k]); if (g[k] == "") g[k] = "0" }
		m = 4
		while (m > 1 && g[m] == "0") m--
		out = g[1]
		for (k = 2; k <= m; k++) out = out ":" g[k]
		print out "::/64"
	}'
}

# detect_ip6: 2 か所で検出した IPv6 が一致したときだけ、その /64 を出力する
detect_ip6() {
	a=$(curl -6 -fsS --max-time 10 "$TRACE6_URL" 2>/dev/null | sed -n 's/^ip=//p' | tr -d '[:space:]' | tr 'A-F' 'a-f')
	b=$(curl -6 -fsS --max-time 10 "$IPIFY6_URL" 2>/dev/null | tr -d '[:space:]' | tr 'A-F' 'a-f')
	[ -n "$a" ] && [ "$a" = "$b" ] || return 1
	prefix64 "$a"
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

# sync_slot SLOT VALUE: リストのうち説明が SLOT のアイテムだけを VALUE に更新する
sync_slot() {
	slot=$1
	want=$2
	resolve_list_id || {
		log "error: could not find list $LIST_NAME"
		return 1
	}
	resp=$(api GET "/accounts/$CF_ACCOUNT_ID/gateway/lists/$list_id/items") || {
		log "error: could not get list items"
		return 1
	}
	plan=$(echo "$resp" | jq -c --arg want "$want" --arg slot "$slot" '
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
		log "unchanged: $want ($slot)"
		return 0
	fi
	resp=$(api PATCH "/accounts/$CF_ACCOUNT_ID/gateway/lists/$list_id" --data "$plan") || {
		log "error: list update request failed"
		return 1
	}
	if echo "$resp" | jq -e '.success == true' >/dev/null; then
		log "updated: $want ($slot)"
	else
		log "error: list update was rejected"
		return 1
	fi
}

sync_once() {
	ip=$(detect_ip) || {
		log "skip: could not detect a consistent public IPv4"
		return 1
	}
	sync_slot "$SLOT" "$ip/32"
}

sync_once6() {
	prefix=$(detect_ip6) || {
		log "skip: could not detect a consistent public IPv6 prefix"
		return 1
	}
	sync_slot "$SLOT6" "$prefix"
}

trap 'exit 0' TERM INT

while :; do
	sync_once || true
	if [ "${IPV6_ENABLED:-}" = 1 ]; then sync_once6 || true; fi
	[ "${ONCE:-}" = 1 ] && exit 0
	sleep "$INTERVAL_SECONDS" &
	wait $!
done
