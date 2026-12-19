#!/bin/sh
# update.sh の動作確認。偽の trace・ipify・Cloudflare API を python の http.server で立てる。
set -eu

dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
pids=
trap 'kill $pids 2>/dev/null || true; rm -rf "$work"' EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
token=dummy-0123

cat >"$work/fake.py" <<'EOP'
import http.server, json, os, socket, sys

W = sys.argv[2]

def rd(name, default=""):
    try:
        return open(os.path.join(W, name)).read().strip()
    except FileNotFoundError:
        return default

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def record(self, body=""):
        auth = self.headers.get("Authorization", "")
        with open(os.path.join(W, "requests.log"), "a") as f:
            f.write("%s %s auth=%s\n" % (self.command, self.path, ("ok" if auth == "Bearer " + rd("token") else "bad") if self.path.startswith("/client/") else "-"))
        if self.command == "PATCH":
            open(os.path.join(W, "patch_body"), "w").write(body)

    def do_GET(self):
        self.record()
        if self.path == "/trace":
            self.send(200, "fl=x\nip=%s\nts=1\n" % rd("trace_ip"), "text/plain")
        elif self.path == "/ipify":
            code = int(rd("ipify_status", "200"))
            self.send(code, rd("ipify_ip"), "text/plain")
        elif self.path == "/trace6":
            self.send(200, "fl=x\nip=%s\nts=1\n" % rd("trace6_ip"), "text/plain")
        elif self.path == "/ipify6":
            code = int(rd("ipify6_status", "200"))
            self.send(code, rd("ipify6_ip"), "text/plain")
        elif self.path.startswith("/client/v4/accounts/acc/gateway/lists?"):
            self.send(200, json.dumps({"success": True, "result": [
                {"id": "other", "name": "other"}, {"id": "list1", "name": "home_ip"}]}))
        elif self.path == "/client/v4/accounts/acc/gateway/lists/list1/items":
            self.send(200, json.dumps({"success": True, "result": json.loads(rd("items", "[]"))}))
        else:
            self.send(404, "{}")

    def do_PATCH(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        self.record(body)
        if self.path == "/client/v4/accounts/acc/gateway/lists/list1":
            self.send(200, json.dumps({"success": rd("patch_ok", "true") == "true", "result": {}}))
        else:
            self.send(404, "{}")

class S6(http.server.HTTPServer):
    address_family = socket.AF_INET6

host = sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1"
(S6 if ":" in host else http.server.HTTPServer)((host, int(sys.argv[1])), H).serve_forever()
EOP

python3 "$work/fake.py" "$port" "$work" &
pids="$!"
python3 "$work/fake.py" "$port" "$work" ::1 &
pids="$pids $!"
i=0
until wget -q -T 1 -O /dev/null "http://127.0.0.1:$port/trace"; do
	i=$((i + 1))
	[ "$i" -gt 50 ] && { echo "FAIL: fake server did not start" >&2; exit 1; }
	sleep 0.1
done
i=0
until wget -q -T 1 -O /dev/null "http://[::1]:$port/trace6"; do
	i=$((i + 1))
	[ "$i" -gt 50 ] && { echo "FAIL: fake server did not start on ::1 (IPv6 loopback is required)" >&2; exit 1; }
	sleep 0.1
done
: >"$work/requests.log"

fail() { echo "FAIL: $*" >&2; exit 1; }

# run_case: 設定ファイルを書いて update.sh を 1 回動かす
run_case() {
	: >"$work/requests.log"
	rm -f "$work/patch_body"
	echo "$token" >"$work/token"
	ONCE=1 CF_API_TOKEN="$token" CF_ACCOUNT_ID=acc EGRESS_ID="${EGRESS_ID:-pppoe}" \
		IPV6_ENABLED="${IPV6_ENABLED:-}" \
		CF_API_BASE="http://127.0.0.1:$port/client/v4" \
		TRACE_URL="http://127.0.0.1:$port/trace" IPIFY_URL="http://127.0.0.1:$port/ipify" \
		TRACE6_URL="http://[::1]:$port/trace6" IPIFY6_URL="http://[::1]:$port/ipify6" \
		sh "$dir/update.sh" >"$work/out.log" 2>&1
	rc=$?
	[ "$rc" = 0 ] || fail "update.sh exited with $rc ($1)"
	if grep -q "$token" "$work/out.log"; then fail "token leaked in output ($1)"; fi
}
patches() { grep -c '^PATCH ' "$work/requests.log" || true; }

set_state() {
	echo "$1" >"$work/trace_ip"
	echo "$2" >"$work/ipify_ip"
	echo "${3:-200}" >"$work/ipify_status"
	echo "${4:-[]}" >"$work/items"
	echo "${5:-true}" >"$work/patch_ok"
}

P=egress:pppoe
I=egress:ipoe
body_is() { [ "$(jq -cS . "$work/patch_body")" = "$1" ] || fail "$2: unexpected body: $(cat "$work/patch_body")"; }

# (a) trace と ipify が不一致 → 書き換えない
set_state 192.0.2.1 192.0.2.2
run_case a
[ "$(patches)" = 0 ] || fail "(a) must not patch"

# (b) ipify が 5xx → 書き換えない
set_state 192.0.2.1 192.0.2.1 503
run_case b
[ "$(patches)" = 0 ] || fail "(b) must not patch"

# (c) 自分の枠が一致 → 書き換えない（相手の枠があっても同じ）
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"192.0.2.1/32","description":"'$P'"},{"value":"198.51.100.9/32","description":"'$I'"}]'
run_case c
[ "$(patches)" = 0 ] || fail "(c) must not patch"
grep -q 'unchanged: 192.0.2.1/32 (egress:pppoe)' "$work/out.log" || fail "(c) must log unchanged"
grep -q 'auth=bad' "$work/requests.log" && fail "(c) bad auth header"

# (d) 自分の枠が古い値 → 自分の枠だけ差し替える。相手の枠は remove に入らない
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"203.0.113.5/32","description":"'$P'"},{"value":"198.51.100.9/32","description":"'$I'"}]'
run_case d
[ "$(patches)" = 1 ] || fail "(d) must patch once"
body_is '{"append":[{"description":"egress:pppoe","value":"192.0.2.1/32"}],"remove":["203.0.113.5/32"]}' d
grep -q 'auth=bad' "$work/requests.log" && fail "(d) bad auth header"

# (e) PATCH が拒否されても update.sh は終了コード 0 のまま、失敗がログに残る
set_state 192.0.2.1 192.0.2.1 200 '[]' false
run_case e
grep -q 'error: list update was rejected' "$work/out.log" || fail "(e) failure must be logged"

# (f) 自分の枠が無く、同値の無コメントがある → コメントを付けて引き継ぐ
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"192.0.2.1/32","description":""},{"value":"198.51.100.9/32","description":"'$I'"}]'
run_case f
body_is '{"append":[{"description":"egress:pppoe","value":"192.0.2.1/32"}],"remove":["192.0.2.1/32"]}' f

# (g) 自分の枠も一致する無コメントも無い → 追加だけ。ほかのアイテムは残る
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"198.51.100.7/32"},{"value":"198.51.100.9/32","description":"'$I'"}]'
run_case g
body_is '{"append":[{"description":"egress:pppoe","value":"192.0.2.1/32"}],"remove":[]}' g

# (h) 相手の枠が同じ値を持つ → 書き換えず、エラーをログに残す
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"192.0.2.1/32","description":"'$I'"}]'
run_case h
[ "$(patches)" = 0 ] || fail "(h) must not patch"
grep -q 'error: 192.0.2.1/32 is already held by another entry (egress:ipoe)' "$work/out.log" || fail "(h) clash must be logged"

# (i) 自分の枠が複数 → 検出値と違うものだけ remove に入る
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"192.0.2.1/32","description":"'$P'"},{"value":"203.0.113.5/32","description":"'$P'"}]'
run_case i
body_is '{"append":[],"remove":["203.0.113.5/32"]}' i

# (j) EGRESS_ID=ipoe → 枠名が egress:ipoe になり、pppoe の枠には触らない
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"198.51.100.9/32","description":"'$P'"}]'
EGRESS_ID=ipoe run_case j
body_is '{"append":[{"description":"egress:ipoe","value":"192.0.2.1/32"}],"remove":[]}' j

# (k) EGRESS_ID が未設定または不正だと、リクエストを送らずに終了コード 1 で終わる
for bad in "" foo; do
	: >"$work/requests.log"
	if ONCE=1 CF_API_TOKEN="$token" CF_ACCOUNT_ID=acc EGRESS_ID="$bad" \
		CF_API_BASE="http://127.0.0.1:$port/client/v4" \
		TRACE_URL="http://127.0.0.1:$port/trace" IPIFY_URL="http://127.0.0.1:$port/ipify" \
		sh "$dir/update.sh" >"$work/out.log" 2>&1; then fail "(k) EGRESS_ID='$bad' must fail"; fi
	grep -q 'error: EGRESS_ID must be pppoe or ipoe' "$work/out.log" || fail "(k) EGRESS_ID='$bad' must explain"
	[ ! -s "$work/requests.log" ] || fail "(k) EGRESS_ID='$bad' must not send requests"
done

# --- IPv6 ---
# items は IPv4 と共有で、偽サーバーは PATCH を反映しない。IPv6 のケースでは IPv4 を unchanged にするため、
# 検出値と一致する egress:pppoe の枠を入れておく
set_state6() {
	echo "$1" >"$work/trace6_ip"
	echo "$2" >"$work/ipify6_ip"
	echo "${3:-200}" >"$work/ipify6_status"
}
run6() {
	IPV6_ENABLED=1
	run_case "$@"
	IPV6_ENABLED=
}
V4='{"value":"192.0.2.1/32","description":"'$P'"}'
V6=egress:ipv6
tracked() { grep -q "$1" "$work/requests.log" || fail "$2: $1 was not requested"; }
skipped6() {
	[ "$(patches)" = 0 ] || fail "$1 must not patch"
	tracked /trace6 "$1"
	grep -q 'skip: could not detect a consistent public IPv6 prefix' "$work/out.log" || fail "$1 must log skip"
}

# (l) IPV6_ENABLED が未設定なら、IPv6 の検出先に触れない
set_state 192.0.2.1 192.0.2.1 200 "[$V4]"
set_state6 2001:db8:1:2::1 2001:db8:1:2::1
run_case l
[ "$(patches)" = 0 ] || fail "(l) must not patch"
grep -q '/trace6\|/ipify6' "$work/requests.log" && fail "(l) must not request IPv6 endpoints"

# (m) 枠が無い → /64 を追加する。IPv4 の枠には触れない
set_state 192.0.2.1 192.0.2.1 200 "[$V4]"
set_state6 2001:db8:1:2::1 2001:db8:1:2::1
run6 m
[ "$(patches)" = 1 ] || fail "(m) must patch once"
body_is '{"append":[{"description":"egress:ipv6","value":"2001:db8:1:2::/64"}],"remove":[]}' m
grep -q 'auth=bad' "$work/requests.log" && fail "(m) bad auth header"

# (n) 枠が一致 → 書き換えない
set_state 192.0.2.1 192.0.2.1 200 "[$V4,{\"value\":\"2001:db8:1:2::/64\",\"description\":\"$V6\"}]"
run6 n
[ "$(patches)" = 0 ] || fail "(n) must not patch"
grep -q 'unchanged: 2001:db8:1:2::/64 (egress:ipv6)' "$work/out.log" || fail "(n) must log unchanged"

# (o) 枠が古い値 → egress:ipv6 の枠だけ差し替える。IPv4 の枠は remove に入らない
set_state 192.0.2.1 192.0.2.1 200 "[$V4,{\"value\":\"2001:db8:9:9::/64\",\"description\":\"$V6\"}]"
run6 o
[ "$(patches)" = 1 ] || fail "(o) must patch once"
body_is '{"append":[{"description":"egress:ipv6","value":"2001:db8:1:2::/64"}],"remove":["2001:db8:9:9::/64"]}' o

# (p) 2 か所が不一致、または片方が 5xx → 書き換えない
set_state 192.0.2.1 192.0.2.1 200 "[$V4]"
set_state6 2001:db8:1:2::1 2001:db8:1:2::2
run6 p1
skipped6 p1
set_state6 2001:db8:1:2::1 2001:db8:1:2::1 503
run6 p2
skipped6 p2

# (q) ULA とリンクローカルは対象にしない
for a in fd00::1 fe80::1; do
	set_state6 "$a" "$a"
	run6 "q $a"
	skipped6 "q $a"
done

# (r) 省略形・先頭の 0・大文字は同じ正規形になる
while read -r in want; do
	set_state6 "$in" "$in"
	run6 "r $in"
	body_is '{"append":[{"description":"egress:ipv6","value":"'"$want"'"}],"remove":[]}' "r $in"
done <<'EOL'
2001:DB8:0:0:1::5 2001:db8::/64
2001:db8:0:1::1 2001:db8:0:1::/64
2001:0db8:0001:0002:0003:0004:0005:0006 2001:db8:1:2::/64
EOL

# (s) ゾーン ID・埋め込み IPv4・グループが多すぎる値・: が 3 つ続く値は対象にしない
for a in 2001:db8::1%eth0 ::ffff:192.0.2.1 2001:db8:1:2:3:4:5:6:7 2001:db8:::1; do
	set_state6 "$a" "$a"
	run6 "s $a"
	skipped6 "s $a"
done

# (t) 片方の失敗がもう片方を止めない
set_state 192.0.2.1 192.0.2.2 200 '[]'
set_state6 2001:db8:1:2::1 2001:db8:1:2::1
run6 t1
[ "$(patches)" = 1 ] || fail "(t1) must patch once"
body_is '{"append":[{"description":"egress:ipv6","value":"2001:db8:1:2::/64"}],"remove":[]}' t1
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"203.0.113.5/32","description":"'$P'"}]'
set_state6 2001:db8:1:2::1 2001:db8:1:2::2
run6 t2
[ "$(patches)" = 1 ] || fail "(t2) must patch once"
body_is '{"append":[{"description":"egress:pppoe","value":"192.0.2.1/32"}],"remove":["203.0.113.5/32"]}' t2

# (u) EGRESS_ID=ipoe でも IPv6 の枠は egress:ipv6
set_state 192.0.2.1 192.0.2.1 200 '[{"value":"192.0.2.1/32","description":"'$I'"}]'
set_state6 2001:db8:1:2::1 2001:db8:1:2::1
EGRESS_ID=ipoe run6 u
body_is '{"append":[{"description":"egress:ipv6","value":"2001:db8:1:2::/64"}],"remove":[]}' u

# 必須の環境変数が無いと終了する
if EGRESS_ID=pppoe CF_ACCOUNT_ID=acc sh "$dir/update.sh" >/dev/null 2>&1; then fail "missing CF_API_TOKEN must fail"; fi

echo OK
