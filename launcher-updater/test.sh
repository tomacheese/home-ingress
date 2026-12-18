#!/bin/sh
# update.sh の動作確認。偽の Cloudflare API と偽の Traefik API を python の http.server 1 つで立てる。
set -eu

dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap '[ -n "${srv:-}" ] && kill "$srv" 2>/dev/null; rm -rf "$work"' EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
token=dummy-0123

cat >"$work/fake.py" <<'EOP'
import http.server, json, os, sys, urllib.parse

W = sys.argv[2]


def rd(name, default=""):
    try:
        return open(os.path.join(W, name)).read().strip()
    except FileNotFoundError:
        return default


def jrd(name, default):
    s = rd(name)
    return json.loads(s) if s else default


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, headers=None):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def record(self, path):
        auth = self.headers.get("Authorization", "")
        mark = "-"
        if path.startswith("/cf/"):
            mark = "ok" if auth == "Bearer " + rd("token") else "bad"
        with open(os.path.join(W, "requests.log"), "a") as f:
            f.write("%s %s auth=%s\n" % (self.command, path, mark))

    def page(self, items, query, size_file):
        size = min(int(query.get("per_page", ["100"])[0]), int(rd(size_file, "100")))
        page = int(query.get("page", ["1"])[0])
        total = max(1, -(-len(items) // size))
        return items[(page - 1) * size:page * size], page, total

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        self.record(u.path)
        p = u.path
        if p == "/cf/accounts/acc/access/apps":
            if os.path.exists(os.path.join(W, "apps_fail")):
                return self.send(500, "{}")
            items, _, total = self.page(jrd("apps.json", []), q, "cf_page_size")
            self.send(200, json.dumps({"success": True, "result": items, "result_info": {"total_pages": total}}))
        elif p == "/cf/accounts/acc/cfd_tunnel":
            if os.path.exists(os.path.join(W, "tunnels_fail")):
                return self.send(500, "{}")
            items, _, total = self.page(jrd("tunnels.json", []), q, "cf_page_size")
            self.send(200, json.dumps({"success": True, "result": items, "result_info": {"total_pages": total}}))
        elif p.startswith("/cf/accounts/acc/cfd_tunnel/") and p.endswith("/configurations"):
            tid = p.split("/")[-2]
            if not os.path.exists(os.path.join(W, "cfg_%s.json" % tid)):
                return self.send(404, "{}")
            ingress = [{"hostname": h} for h in jrd("cfg_%s.json" % tid, [])] + [{"service": "http_status:404"}]
            self.send(200, json.dumps({"success": True, "result": {"config": {"ingress": ingress}}}))
        elif p == "/ping":
            self.send(200, "{}")
        elif p.startswith("/tr/") and p.endswith("/api/http/routers"):
            m = p.split("/")[2]
            if os.path.exists(os.path.join(W, "down_%s" % m)):
                return self.send(500, "{}")
            if rd("routers_%s.raw" % m):
                return self.send(200, rd("routers_%s.raw" % m))
            items, page, total = self.page(jrd("routers_%s.json" % m, []), q, "tr_page_size")
            nxt = page + 1 if page < total else page
            self.send(200, json.dumps(items), {"X-Next-Page": str(nxt)})
        else:
            self.send(404, "{}")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        self.record(self.path)
        if self.path == "/cf/accounts/acc/access/apps":
            open(os.path.join(W, "posts.log"), "a").write(body + "\n")
            domain = json.loads(body).get("domain")
            ok = domain != rd("post_reject")
            self.send(200, json.dumps({"success": ok, "result": {}, "errors": [] if ok else [{"message": "rejected"}]}))
        else:
            self.send(404, "{}")

    def do_DELETE(self):
        self.record(self.path)
        if self.path.startswith("/cf/accounts/acc/access/apps/"):
            open(os.path.join(W, "deletes.log"), "a").write(self.path.rsplit("/", 1)[1] + "\n")
            self.send(200, json.dumps({"success": True, "result": {}}))
        else:
            self.send(404, "{}")


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOP

python3 "$work/fake.py" "$port" "$work" &
srv=$!
i=0
until wget -q -T 1 -O /dev/null "http://127.0.0.1:$port/ping"; do
    i=$((i + 1))
    [ "$i" -gt 50 ] && { echo "FAIL: fake server did not start" >&2; exit 1; }
    sleep 0.1
done

fail() {
    echo "FAIL: $*" >&2
    [ -f "$work/out.log" ] && cat "$work/out.log" >&2
    exit 1
}

# reset_state: 既定の状態を書く
reset_state() {
    rm -f "$work"/*.json "$work"/*.raw "$work"/down_* "$work"/*_fail "$work"/cf_page_size "$work"/tr_page_size \
        "$work"/post_reject "$work"/posts.log "$work"/deletes.log
    echo "$token" >"$work/token"
    echo '[]' >"$work/apps.json"
    echo '[{"id":"t1","name":"tun1"}]' >"$work/tunnels.json"
    echo '["legacy.example.com","svc-machine1.example.com","*.example.com","*.sub.example.com"]' >"$work/cfg_t1.json"
    cat >"$work/routers_machine1.json" <<'EOJ'
[
 {"name":"a@docker","rule":"Host(`svc.machine1.example.com`)"},
 {"name":"b@docker","rule":"Host(`a-b.machine1.example.com`) && PathPrefix(`/x`)"},
 {"name":"c@docker","rule":"Host(`machine1.example.com`)"},
 {"name":"d@file","rule":"HostRegexp(`^[^.]{26,}\\.machine1\\.example\\.com$`)"},
 {"name":"e@docker","rule":"Host(`svc.machine2.example.com`)"},
 {"name":"f@docker","rule":"Host(`bad_name.machine1.example.com`)"},
 {"name":"g@docker","rule":"Host(`x.machine1.evil.com`)"},
 {"name":"h@docker","rule":"Host(`a.b.machine1.example.com`)"},
 {"name":"i@docker","rule":"Host(`one.machine1.example.com`, `two.machine1.example.com`)"},
 {"name":"j@internal","rule":"HostRegexp(`^.+$`)"},
 {"name":"k@docker","rule":"Host(`svc.machine1.example.com`)"}
]
EOJ
    cat >"$work/routers_machine2.json" <<'EOJ'
[{"name":"m@docker","rule":"Host(`svc.machine2.example.com`)"}]
EOJ
}

# run_case NAME: update.sh を 1 回動かす（終了コードは rc に残す）
run_case() {
    : >"$work/requests.log"
    rm -f "$work/posts.log" "$work/deletes.log"
    rc=0
    ONCE=1 CF_API_TOKEN="$token" CF_ACCOUNT_ID=acc INGRESS_DOMAIN=example.com \
        LAUNCHER_MACHINES="machine1 machine2" \
        CF_API_BASE="http://127.0.0.1:$port/cf" TRAEFIK_BASE="http://127.0.0.1:$port/tr" \
        sh "$dir/update.sh" >"$work/out.log" 2>&1 || rc=$?
    [ "$rc" = 0 ] || fail "update.sh exited with $rc ($1): $(cat "$work/out.log")"
    if grep -q "$token" "$work/out.log"; then fail "token leaked in output ($1)"; fi
    if grep -q 'auth=bad' "$work/requests.log"; then fail "bad auth header ($1)"; fi
}
posts() { [ -f "$work/posts.log" ] && jq -cS . "$work/posts.log" | sort || true; }
posts_count() { [ -f "$work/posts.log" ] && wc -l <"$work/posts.log" | tr -d ' ' || echo 0; }
deletes() { [ -f "$work/deletes.log" ] && sort "$work/deletes.log" | tr '\n' ' ' || true; }

want_all='{"domain":"a-b-machine1.example.com","name":"a-b-machine1","type":"bookmark"}
{"domain":"legacy.example.com","name":"tun1","type":"bookmark"}
{"domain":"one-machine1.example.com","name":"one-machine1","type":"bookmark"}
{"domain":"svc-machine1.example.com","name":"tun1","type":"bookmark"}
{"domain":"svc-machine2.example.com","name":"svc-machine2","type":"bookmark"}
{"domain":"two-machine1.example.com","name":"two-machine1","type":"bookmark"}'

# (1)(2)(3)(4) 変換、対象外、トンネル由来、重複（名前はトンネルのもの）
reset_state
run_case 1
[ "$(posts)" = "$want_all" ] || fail "(1) unexpected posts: $(posts)"
[ -z "$(deletes)" ] || fail "(1) must not delete: $(deletes)"

# (5) 削除は、トンネルにも Traefik にも無いものだけ。Traefik にだけあるものは消えない
reset_state
cat >"$work/apps.json" <<'EOJ'
[
 {"id":"b1","type":"bookmark","domain":"legacy.example.com","name":"tun1"},
 {"id":"b2","type":"bookmark","domain":"svc-machine2.example.com","name":"svc-machine2"},
 {"id":"b3","type":"bookmark","domain":"stale.example.com","name":"x"},
 {"id":"b4","type":"bookmark","domain":"OLD-machine1.example.com","name":"y"},
 {"id":"b5","type":"self_hosted","domain":"other.example.com","name":"z"},
 {"id":"b6","type":"bookmark","domain":"*.example.com","name":"home-ingress"},
 {"id":"b7","type":"self_hosted","domain":"*.other.example.com","name":"w"}
]
EOJ
run_case 5
# ワイルドカードのブックマーク（b6）も消える。bookmark 以外（b7）は対象外
[ "$(deletes)" = "b3 b4 b6 " ] || fail "(5) unexpected deletes: '$(deletes)'"
[ "$(posts_count)" = 4 ] || fail "(5) want 4 posts, got $(posts_count)"
grep -q '"legacy.example.com"\|"svc-machine2.example.com"' "$work/posts.log" && fail "(5) existing bookmark was created again"

# (6) Traefik の 1 台が落ちている回は削除しない。作成は取得できた分だけ行う
reset_state
cat >"$work/apps.json" <<'EOJ'
[{"id":"b3","type":"bookmark","domain":"stale.example.com","name":"x"}]
EOJ
touch "$work/down_machine2"
run_case 6a
[ -z "$(deletes)" ] || fail "(6a) must not delete when a Traefik is down"
[ "$(posts_count)" = 5 ] || fail "(6a) want 5 posts, got $(posts_count)"
grep -q 'error:' "$work/out.log" || fail "(6a) failure must be logged"
# トンネル一覧の失敗
rm -f "$work/down_machine2"
touch "$work/tunnels_fail"
run_case 6b
[ -z "$(deletes)" ] || fail "(6b) must not delete when the tunnel list fails"
# トンネルの設定の取得の失敗
rm -f "$work/tunnels_fail" "$work/cfg_t1.json"
run_case 6c
[ -z "$(deletes)" ] || fail "(6c) must not delete when a tunnel config fails"
# ホスト名を持たないトンネルは失敗ではない：ほかが取得できていれば削除する
echo '[]' >"$work/cfg_t1.json"
cat >"$work/apps.json" <<'EOJ'
[{"id":"b3","type":"bookmark","domain":"stale.example.com","name":"x"}]
EOJ
run_case 6f
[ "$(deletes)" = "b3 " ] || fail "(6f) a tunnel without hostnames must not block deletion: '$(deletes)'"
if grep -q 'error:' "$work/out.log"; then fail "(6f) must not log an error"; fi
# Traefik の応答が配列でない
echo '["legacy.example.com","svc-machine1.example.com"]' >"$work/cfg_t1.json"
echo '{"error":"x"}' >"$work/routers_machine2.raw"
run_case 6d
[ -z "$(deletes)" ] || fail "(6d) must not delete when a Traefik response is not an array"
rm -f "$work/routers_machine2.raw"
# 既存ブックマーク一覧の失敗：作成も削除もしない
touch "$work/apps_fail"
run_case 6e
[ -z "$(deletes)" ] || fail "(6e) must not delete"
[ "$(posts_count)" = 0 ] || fail "(6e) must not create when the bookmark list fails"

# (7) ページ送り：どの一覧も 1 件ずつ返しても、全ページを読む
reset_state
cat >"$work/apps.json" <<'EOJ'
[
 {"id":"b1","type":"bookmark","domain":"legacy.example.com","name":"tun1"},
 {"id":"b2","type":"bookmark","domain":"svc-machine2.example.com","name":"svc-machine2"},
 {"id":"b3","type":"bookmark","domain":"stale.example.com","name":"x"}
]
EOJ
echo '[{"id":"t1","name":"tun1"},{"id":"t2","name":"tun2"}]' >"$work/tunnels.json"
echo '["tun2-host.example.com"]' >"$work/cfg_t2.json"
echo 1 >"$work/cf_page_size"
echo 1 >"$work/tr_page_size"
run_case 7
[ "$(deletes)" = "b3 " ] || fail "(7) unexpected deletes: '$(deletes)'"
grep -q '"tun2-host.example.com"' "$work/posts.log" || fail "(7) tunnel on page 2 was not read"
grep -q '"two-machine1.example.com"' "$work/posts.log" || fail "(7) router on a later page was not read"

# (9) POST が拒否されても終了コードは 0 で、ほかの作成は続き、失敗がログに残る
reset_state
echo legacy.example.com >"$work/post_reject"
run_case 9
[ "$(posts_count)" = 6 ] || fail "(9) other creations must continue, got $(posts_count)"
grep -q 'error:.*legacy.example.com' "$work/out.log" || fail "(9) failure must be logged"

# (10) 必須の環境変数、不正なマシン名
for v in CF_API_TOKEN CF_ACCOUNT_ID INGRESS_DOMAIN; do
    if env -u "$v" ONCE=1 CF_API_TOKEN=t CF_ACCOUNT_ID=acc INGRESS_DOMAIN=example.com sh -c "unset $v; exec sh '$dir/update.sh'" >"$work/out.log" 2>&1; then
        fail "missing $v must fail"
    fi
    grep -q "error: $v is required" "$work/out.log" || fail "missing $v: unexpected message: $(cat "$work/out.log")"
done
if ONCE=1 CF_API_TOKEN=t CF_ACCOUNT_ID=acc INGRESS_DOMAIN=example.com LAUNCHER_MACHINES='ok bad/name' \
    sh "$dir/update.sh" >"$work/out.log" 2>&1; then
    fail "invalid machine name must fail"
fi
grep -q 'error: invalid machine name' "$work/out.log" || fail "invalid machine: unexpected message: $(cat "$work/out.log")"

echo OK
