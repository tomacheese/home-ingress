# 公式イメージにはシェルが無くラッパーを動かせないため、バイナリだけをコピーして使う
FROM cloudflare/cloudflared:latest AS cf

FROM alpine:latest
RUN apk add --no-cache ca-certificates
COPY --from=cf /usr/local/bin/cloudflared /usr/local/bin/cloudflared
COPY --chmod=755 entrypoint.sh /entrypoint.sh
USER 65532
ENTRYPOINT ["/entrypoint.sh"]
