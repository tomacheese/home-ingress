#!/bin/sh
# update.sh の動作確認。偽の trace・ipify・Cloudflare API を python の http.server で立てる。
set -eu

dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
token=dummy-0123

cat >"$work/fake.py" <<'EOP'
import http.server, json, os, sys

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

http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOP

python3 "$work/fake.py" "$port" "$work" &
i=0
until wget -q -T 1 -O /dev/null "http://127.0.0.1:$port/trace"; do
	i=$((i + 1))
	[ "$i" -gt 50 ] && { echo "FAIL: fake server did not start" >&2; exit 1; }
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
		CF_API_BASE="http://127.0.0.1:$port/client/v4" \
		TRACE_URL="http://127.0.0.1:$port/trace" IPIFY_URL="http://127.0.0.1:$port/ipify" \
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

# 必須の環境変数が無いと終了する
if EGRESS_ID=pppoe CF_ACCOUNT_ID=acc sh "$dir/update.sh" >/dev/null 2>&1; then fail "missing CF_API_TOKEN must fail"; fi

echo OK
