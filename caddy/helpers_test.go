package ingress

import (
	"context"

	"github.com/caddyserver/caddy/v2"
)

func nopContext() caddy.Context { return caddy.Context{Context: context.Background()} }

func nopReplacer() *caddy.Replacer { return caddy.NewReplacer() }
