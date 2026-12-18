FROM caddy:builder AS builder
COPY . /src
RUN xcaddy build --with github.com/tomacheese/home-ingress/caddy=/src

FROM caddy:latest
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
