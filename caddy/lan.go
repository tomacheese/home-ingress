package ingress

import (
	"context"
	"errors"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/caddyserver/caddy/v2"
	"github.com/caddyserver/caddy/v2/caddyconfig/caddyfile"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp/reverseproxy"
)

const defaultLANTTL = 30 * time.Second

var rfc1918 = func() []*net.IPNet {
	var nets []*net.IPNet
	for _, c := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"} {
		_, n, _ := net.ParseCIDR(c)
		nets = append(nets, n)
	}
	return nets
}()

// isRFC1918 は ip が IPv4 のプライベートアドレス（RFC1918）の範囲にあるかを返す。
func isRFC1918(ip net.IP) bool {
	ip4 := ip.To4()
	if ip4 == nil {
		return false
	}
	for _, n := range rfc1918 {
		if n.Contains(ip4) {
			return true
		}
	}
	return false
}

func init() {
	caddy.RegisterModule(&LAN{})
}

// lanResult は A/AAAA の正引き結果（RFC1918 に絞った後のダイヤル先）。
type lanResult struct {
	dials []string
	err   error
}

// LAN は変数 ingress.machine のマシンの {マシン}.{ドメイン} を正引きし、
// 解決した IP が RFC1918 の範囲にあるものだけを upstream として返す。
type LAN struct {
	// Domain は管理するドメイン（例: example.com）。
	Domain string `json:"domain,omitempty"`
	// Port は中継先のポート。既定は 443。
	Port string `json:"port,omitempty"`
	// CacheTTL は正引き結果を保持する時間。既定は 30 秒。
	CacheTTL caddy.Duration `json:"cache_ttl,omitempty"`

	lookupIP func(ctx context.Context, host string) ([]net.IP, error)
	now      func() time.Time
	cache    ttlCache[lanResult]
}

// CaddyModule は Caddy のモジュール情報を返す。
func (*LAN) CaddyModule() caddy.ModuleInfo {
	return caddy.ModuleInfo{
		ID:  "http.reverse_proxy.upstreams.ingress_lan",
		New: func() caddy.Module { return new(LAN) },
	}
}

// Provision は既定値と正引き・時刻の既定の実装を設定する。
func (l *LAN) Provision(caddy.Context) error {
	l.Domain = strings.ToLower(strings.TrimSuffix(l.Domain, "."))
	if l.Port == "" {
		l.Port = "443"
	}
	if l.CacheTTL == 0 {
		l.CacheTTL = caddy.Duration(defaultLANTTL)
	}
	if l.lookupIP == nil {
		l.lookupIP = func(ctx context.Context, host string) ([]net.IP, error) {
			addrs, err := (&net.Resolver{}).LookupIPAddr(ctx, host)
			ips := make([]net.IP, len(addrs))
			for i, a := range addrs {
				ips[i] = a.IP
			}
			return ips, err
		}
	}
	if l.now == nil {
		l.now = time.Now
	}
	return nil
}

// Validate は設定を検証する。
func (l *LAN) Validate() error {
	if l.Domain == "" {
		return errors.New("ingress_lan: domain is required")
	}
	return nil
}

// GetUpstreams はリクエストのマシンの、RFC1918 の範囲にある IP を返す。0 件なら空を返す。
func (l *LAN) GetUpstreams(r *http.Request) ([]*reverseproxy.Upstream, error) {
	machine, _ := caddyhttp.GetVar(r.Context(), "ingress.machine").(string)
	if !validLabel(machine) {
		return nil, errors.New("ingress_lan: ingress.machine is not set")
	}
	host := machine + "." + l.Domain
	now := l.now()
	res, ok := l.cache.get(host, now)
	if !ok {
		// クライアントの切断で中断した結果を、他のリクエストのためにキャッシュしない
		ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), lookupTimeout)
		defer cancel()
		ips, err := l.lookupIP(ctx, host)
		ttl := time.Duration(l.CacheTTL)
		var dnsErr *net.DNSError
		switch {
		case errors.As(err, &dnsErr) && dnsErr.IsNotFound:
			// 存在しないマシン名は 0 件として扱う。
		case err != nil:
			res.err = err
			ttl = errorTTL
		default:
			for _, ip := range ips {
				if isRFC1918(ip) {
					res.dials = append(res.dials, net.JoinHostPort(ip.String(), l.Port))
				}
			}
		}
		l.cache.set(host, res, ttl, now)
	}
	if res.err != nil {
		return nil, res.err
	}
	ups := make([]*reverseproxy.Upstream, len(res.dials))
	for i, d := range res.dials {
		ups[i] = &reverseproxy.Upstream{Dial: d}
	}
	return ups, nil
}

// UnmarshalCaddyfile は `ingress_lan { domain <ドメイン>; port <ポート>; cache_ttl <期間> }` を読む。
func (l *LAN) UnmarshalCaddyfile(d *caddyfile.Dispenser) error {
	d.Next()
	if d.NextArg() {
		return d.ArgErr()
	}
	for d.NextBlock(0) {
		switch d.Val() {
		case "domain":
			if !d.AllArgs(&l.Domain) {
				return d.ArgErr()
			}
		case "port":
			if !d.AllArgs(&l.Port) {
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
			l.CacheTTL = caddy.Duration(v)
		default:
			return d.Errf("unknown subdirective %q", d.Val())
		}
	}
	return nil
}

var (
	_ caddy.Provisioner           = (*LAN)(nil)
	_ caddy.Validator             = (*LAN)(nil)
	_ reverseproxy.UpstreamSource = (*LAN)(nil)
	_ caddyfile.Unmarshaler       = (*LAN)(nil)
)
