#!/bin/sh
# shellcheck disable=SC2016 # wait_for に渡す条件は eval で遅延評価するため、単一引用符で渡す
# entrypoint.sh の動作確認。偽の cloudflared と偽の Caddy（python の http.server）を使う。
set -eu

dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')

cat >"$work/fake-cloudflared" <<EOS
#!/bin/sh
echo started >>"$work/started"
echo \$\$ >"$work/child.pid"
exec sleep 300
EOS
chmod +x "$work/fake-cloudflared"

fail() { echo "FAIL: $*" >&2; exit 1; }

# 条件が成り立つまで最大 10 秒待つ
wait_for() {
	i=0
	while ! eval "$1"; do
		i=$((i + 1))
		[ "$i" -gt 100 ] && fail "timeout: $2"
		sleep 0.1
	done
}

started() { [ -f "$work/started" ] && wc -l <"$work/started" | tr -d ' ' || echo 0; }
alive() { kill -0 "$1" 2>/dev/null; }

start_caddy() {
	mkdir -p "$work/www"
	python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" >/dev/null 2>&1 &
	caddy_pid=$!
	wait_for "wget -q -T 1 -O /dev/null http://127.0.0.1:$port/" "fake caddy up"
}
stop_caddy() { kill "$caddy_pid"; wait "$caddy_pid" 2>/dev/null || true; }

# (0) Caddy が落ちている間は cloudflared を起動しない
CADDY_HEALTH_URL="http://127.0.0.1:$port/" CHECK_INTERVAL=1 FAIL_THRESHOLD=3 CLOUDFLARED_BIN="$work/fake-cloudflared" \
	sh "$dir/entrypoint.sh" >"$work/wrapper.log" 2>&1 &
wrapper=$!
sleep 2
[ "$(started)" = 0 ] || fail "cloudflared started while caddy was down"

# (1) Caddy が上がると cloudflared が起動する
start_caddy
wait_for '[ "$(started)" = 1 ]' "cloudflared start"
child=$(cat "$work/child.pid")
alive "$child" || fail "cloudflared not running"

# (2) Caddy を止めると、連続 3 回の失敗の後に cloudflared だけが止まる
stop_caddy
wait_for '! alive "$child"' "cloudflared stop after caddy down"
alive "$wrapper" || fail "wrapper must keep running"

# (3) Caddy が戻ると cloudflared が起動し直される
start_caddy
wait_for '[ "$(started)" = 2 ]' "cloudflared restart"
child=$(cat "$work/child.pid")

# (4) SIGTERM で cloudflared も含めて終了する
kill -TERM "$wrapper"
wait_for '! alive "$wrapper"' "wrapper exit on SIGTERM"
wait_for '! alive "$child"' "cloudflared exit on SIGTERM"

# 既定値
grep -q 'CHECK_INTERVAL:-5' "$dir/entrypoint.sh" || fail "default interval must be 5"
grep -q 'FAIL_THRESHOLD:-3' "$dir/entrypoint.sh" || fail "default threshold must be 3"

echo OK
