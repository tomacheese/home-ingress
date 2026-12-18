package ingress

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/caddyserver/caddy/v2"
	"github.com/caddyserver/caddy/v2/caddyconfig/caddyfile"
	"github.com/caddyserver/caddy/v2/caddyconfig/httpcaddyfile"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp"
)

const (
	defaultAliasTTL = 60 * time.Second
	errorTTL        = 10 * time.Second
	lookupTimeout   = 3 * time.Second
)

func init() {
	caddy.RegisterModule(&Alias{})
	httpcaddyfile.RegisterHandlerDirective("ingress_alias", func(h httpcaddyfile.Helper) (caddyhttp.MiddlewareHandler, error) {
		a := &Alias{}
		err := a.UnmarshalCaddyfile(h.Dispenser)
		return a, err
	})
}

// aliasResult は CNAME の正引き結果。target が空ならエイリアスではない。
type aliasResult struct {
	target string
	err    error
}

// Alias は受けた名前の CNAME を正引きして旧名のエイリアスを解決し、
// マシン名とサービス名を変数 ingress.machine / ingress.service / ingress.inner に設定する。
type Alias struct {
	// Domain は管理するドメイン（例: example.com）。
	Domain string `json:"domain,omitempty"`
	// CacheTTL は正引き結果を保持する時間。既定は 60 秒。
	CacheTTL caddy.Duration `json:"cache_ttl,omitempty"`
	// Special は通常の規則に従わない外側の名前のラベルと、その中継先のマシン名の対応。
	// CNAME の正引きより先に評価し、内側の名前はマシン自体の名前 {マシン}.{ドメイン} にする。
	Special map[string]string `json:"special,omitempty"`

	lookupCNAME func(ctx context.Context, host string) (string, error)
	now         func() time.Time
	cache       ttlCache[aliasResult]
}

// CaddyModule は Caddy のモジュール情報を返す。
func (*Alias) CaddyModule() caddy.ModuleInfo {
	return caddy.ModuleInfo{
		ID:  "http.handlers.ingress_alias",
		New: func() caddy.Module { return new(Alias) },
	}
}

// Provision は正引きと時刻の既定の実装を設定する。
func (a *Alias) Provision(caddy.Context) error {
	a.Domain = strings.ToLower(strings.TrimSuffix(a.Domain, "."))
	if a.CacheTTL == 0 {
		a.CacheTTL = caddy.Duration(defaultAliasTTL)
	}
	if a.lookupCNAME == nil {
		a.lookupCNAME = (&net.Resolver{}).LookupCNAME
	}
	if a.now == nil {
		a.now = time.Now
	}
	return nil
}

// Validate は設定を検証する。
func (a *Alias) Validate() error {
	if a.Domain == "" {
		return errors.New("ingress_alias: domain is required")
	}
	for label, machine := range a.Special {
		if !validLabel(label) || !validLabel(machine) {
			return fmt.Errorf("ingress_alias: invalid special %q -> %q", label, machine)
		}
	}
	return nil
}

// resolve は name の CNAME の行き先を返す。CNAME が無ければ空文字列を返す。
func (a *Alias) resolve(ctx context.Context, name string) (string, error) {
	now := a.now()
	if r, ok := a.cache.get(name, now); ok {
		return r.target, r.err
	}
	// クライアントの切断で中断した結果を、他のリクエストのためにキャッシュしない
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), lookupTimeout)
	defer cancel()
	cname, err := a.lookupCNAME(ctx, name)
	var res aliasResult
	ttl := time.Duration(a.CacheTTL)
	var dnsErr *net.DNSError
	switch {
	case errors.As(err, &dnsErr) && dnsErr.IsNotFound:
		// CNAME が無い名前。エイリアスではない。
	case err != nil:
		res.err = err
		ttl = errorTTL
	default:
		if t := strings.TrimSuffix(strings.ToLower(cname), "."); t != name {
			res.target = t
		}
	}
	a.cache.set(name, res, ttl, now)
	return res.target, res.err
}

// ServeHTTP は名前を解釈して変数を設定し、次のハンドラへ渡す。
func (a *Alias) ServeHTTP(w http.ResponseWriter, r *http.Request, next caddyhttp.Handler) error {
	label, ok := splitHost(r.Host, a.Domain)
	if !ok {
		return caddyhttp.Error(http.StatusNotFound, errors.New("host is not a single label under the domain"))
	}
	if machine, ok := a.Special[label]; ok {
		ctx := r.Context()
		caddyhttp.SetVar(ctx, "ingress.machine", machine)
		caddyhttp.SetVar(ctx, "ingress.inner", machine+"."+a.Domain)
		return next.ServeHTTP(w, r)
	}
	target, err := a.resolve(r.Context(), label+"."+a.Domain)
	if err != nil {
		return caddyhttp.Error(http.StatusBadGateway, err)
	}
	if target != "" {
		if label, ok = splitHost(target, a.Domain); !ok {
			return caddyhttp.Error(http.StatusNotFound, errors.New("alias target is not a single label under the domain"))
		}
	}
	service, machine, ok := parseLabel(label)
	if !ok {
		return caddyhttp.Error(http.StatusNotFound, errors.New("label is not in {service}-{machine} form"))
	}
	ctx := r.Context()
	caddyhttp.SetVar(ctx, "ingress.machine", machine)
	caddyhttp.SetVar(ctx, "ingress.service", service)
	caddyhttp.SetVar(ctx, "ingress.inner", service+"."+machine+"."+a.Domain)
	return next.ServeHTTP(w, r)
}

// UnmarshalCaddyfile は `ingress_alias { domain <ドメイン>; cache_ttl <期間>; special <ラベル> <マシン> }` を読む。
func (a *Alias) UnmarshalCaddyfile(d *caddyfile.Dispenser) error {
	d.Next()
	if d.NextArg() {
		return d.ArgErr()
	}
	for d.NextBlock(0) {
		switch d.Val() {
		case "domain":
			if !d.AllArgs(&a.Domain) {
				return d.ArgErr()
			}
		case "cache_ttl":
			var s string
			if !d.AllArgs(&s) {
				return d.ArgErr()
			}
			v, err := caddy.ParseDuration(s)
			if err != nil {
				return d.Errf("invalid cache_ttl: %v", err)
			}
			a.CacheTTL = caddy.Duration(v)
		case "special":
			var label, machine string
			if !d.AllArgs(&label, &machine) {
				return d.ArgErr()
			}
			if _, dup := a.Special[label]; dup {
				return d.Errf("duplicate special %q", label)
			}
			if a.Special == nil {
				a.Special = map[string]string{}
			}
			a.Special[label] = machine
		default:
			return d.Errf("unknown subdirective %q", d.Val())
		}
	}
	return nil
}

var (
	_ caddy.Provisioner           = (*Alias)(nil)
	_ caddy.Validator             = (*Alias)(nil)
	_ caddyhttp.MiddlewareHandler = (*Alias)(nil)
	_ caddyfile.Unmarshaler       = (*Alias)(nil)
)
