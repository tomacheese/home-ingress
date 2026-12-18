#!/bin/sh
# cloudflared 起動ラッパー。
# Caddy へ届かなくなったら cloudflared を止めてコネクタをトンネルから外し、届くようになったら起動し直す。
# トンネルのトークンは環境変数 TUNNEL_TOKEN で cloudflared に渡す（引数に載せない）。
set -u

URL=${CADDY_HEALTH_URL:-http://caddy:8081/}
INTERVAL=${CHECK_INTERVAL:-5}
THRESHOLD=${FAIL_THRESHOLD:-3}
BIN=${CLOUDFLARED_BIN:-cloudflared}
pid=

log() { echo "[wrapper] $*"; }

healthy() { wget -q -T 2 -O /dev/null "$URL"; }

# シグナルにすぐ反応できるよう、sleep はバックグラウンドで待つ
nap() {
	sleep "$INTERVAL" &
	wait $!
}

wait_healthy() {
	until healthy; do nap; done
}

stop_child() {
	if [ -n "$pid" ]; then
		kill "$pid" 2>/dev/null
		wait "$pid" 2>/dev/null
		pid=
	fi
}

trap 'log "signal received, stopping"; stop_child; exit 0' TERM INT

log "waiting for caddy at $URL"
wait_healthy

while :; do
	"$BIN" tunnel --no-autoupdate run &
	pid=$!
	log "cloudflared started"
	fails=0
	while :; do
		nap
		if ! kill -0 "$pid" 2>/dev/null; then
			wait "$pid"
			rc=$?
			log "cloudflared exited with status $rc"
			exit "$rc"
		fi
		if healthy; then
			fails=0
			continue
		fi
		fails=$((fails + 1))
		[ "$fails" -ge "$THRESHOLD" ] && break
	done
	log "caddy unreachable $fails times, stopping cloudflared"
	stop_child
	wait_healthy
	log "caddy reachable again"
done
