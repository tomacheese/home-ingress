#!/bin/sh
# 本番の Caddyfile（他マシン役の自己署名の証明書だけ検証を外したもの）を、ダミー DNS と組み合わせて試す。
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
e2e="$root/test/e2e"
work="$e2e/.work"
compose="docker compose -f $e2e/compose.yaml"

cleanup() {
	rc=$?
	if [ "$rc" != 0 ]; then
		$compose logs caddy peer 2>&1 | tail -n 60 >&2 || true
	fi
	$compose down -v --remove-orphans >/dev/null 2>&1 || true
	rm -rf "$work"
	exit "$rc"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

rm -rf "$work"
mkdir -p "$work"
docker build -q -t home-ingress-caddy:test "$root/caddy" >/dev/null

openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=peer -days 1 -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
chmod 644 "$work/key.pem"
# 本番の Caddyfile に、検証を外す 1 行だけを足す
sed 's/^\(\t*\)keepalive off$/&\n\1tls_insecure_skip_verify/' "$root/Caddyfile" >"$work/Caddyfile"
[ "$(grep -c tls_insecure_skip_verify "$work/Caddyfile")" = 1 ] || fail "could not derive the test Caddyfile"

$compose up -d >/dev/null

# req HOST: 状態コードと本文を「<本文> <code>」の 1 行で出す
req() {
	$compose exec -T client curl -s -w ' %{http_code}' -H "Host: $1" http://10.99.0.5:80/ | tr '\r\n' '  '
}

# Caddy とダミー DNS（起動時に dnsmasq を入れる）が応答するまで待つ
i=0
until req svc-machine1.example.com | grep -q ' 200$'; do
	i=$((i + 1))
	[ "$i" -gt 90 ] && fail "stack did not become ready"
	sleep 1
done

expect() { # expect HOST PATTERN
	out=$(req "$1")
	echo "$out" | grep -Eq "$2" || fail "$1: got '$out', want /$2/"
	echo "ok: $1 -> $out"
}

# (1) 自機宛ても、他機宛てと同じ HTTPS 中継（SNI と Host が内側の名前）
expect svc-machine1.example.com 'sni=svc\.machine1\.example\.com host=svc\.machine1\.example\.com .* 200$'
# (2) 他マシン宛て: SNI と Host の両方が内側の名前
expect svc-machine2.example.com 'sni=svc\.machine2\.example\.com host=svc\.machine2\.example\.com .* 200$'
# (3) 公開 IP に解決されるマシンへは中継しない
expect svc-public.example.com ' 503$'
# (4) 旧名（CNAME）
expect old.example.com 'sni=svc\.machine2\.example\.com host=svc\.machine2\.example\.com .* 200$'
# (5) CNAME が無く、最後のハイフンで分割した先のマシンが存在しない
expect my-old-name.example.com ' 503$'
# (6) 対応付け（HOST_OVERRIDES）: サービス名の無い内側の名前へ。SNI と Host は内側の名前
expect legacy.example.com 'sni=machine1\.example\.com host=machine1\.example\.com .* 200$'
# (7) 対応付け: 通常の規則なら 503 になる名前が、内側の名前（サービス付き）へ中継される
expect odd-name.example.com 'sni=app\.machine2\.example\.com host=app\.machine2\.example\.com .* 200$'
# (8) 解釈できない名前
expect nohyphen.example.com ' 404$'
expect a.b.example.com ' 404$'
expect evil.com ' 404$'

echo OK
