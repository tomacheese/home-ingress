FROM alpine:latest
RUN apk add --no-cache curl jq ca-certificates
COPY --chmod=755 update.sh /update.sh
USER 65532
ENTRYPOINT ["/update.sh"]
