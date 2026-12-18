package ingress

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/caddyserver/caddy/v2/caddyconfig/caddyfile"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp"
)

func newAlias(t *testing.T, records map[string]string) (*Alias, *int) {
	t.Helper()
	calls := 0
	a := &Alias{Domain: "example.com"}
	if err := a.Provision(nopContext()); err != nil {
		t.Fatal(err)
	}
	a.lookupCNAME = func(_ context.Context, host string) (string, error) {
		calls++
		if v, ok := records[host]; ok {
			return v + ".", nil
		}
		if host == "broken.example.com" {
			return "", errors.New("servfail")
		}
		return host + ".", nil // CNAME が無いと Go は名前そのものを返す
	}
	return a, &calls
}

// serve は ingress_alias を通し、next に渡った変数かエラーのステータスを返す。
func serve(a *Alias, host string) (machine, service, inner string, status int) {
	req := httptest.NewRequest("GET", "http://"+host+"/", nil)
	req = caddyhttp.PrepareRequest(req, nopReplacer(), httptest.NewRecorder(), nil)
	next := caddyhttp.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) error {
		machine, _ = caddyhttp.GetVar(r.Context(), "ingress.machine").(string)
		service, _ = caddyhttp.GetVar(r.Context(), "ingress.service").(string)
		inner, _ = caddyhttp.GetVar(r.Context(), "ingress.inner").(string)
		status = 200
		return nil
	})
	if err := a.ServeHTTP(httptest.NewRecorder(), req, next); err != nil {
		var he caddyhttp.HandlerError
		if errors.As(err, &he) {
			status = he.StatusCode
		} else {
			status = 500
		}
	}
	return
}

func TestAliasResolution(t *testing.T) {
	a, _ := newAlias(t, map[string]string{
		"old.example.com":                  "svc-machine1.example.com",
		"twitter-bookmark-hub.example.com": "bookmark-machine1.example.com",
		"offsite.example.com":              "svc-machine1.evil.com",
		"badtarget.example.com":            "nohyphen.example.com",
	})
	cases := []struct {
		host                    string
		machine, service, inner string
		status                  int
	}{
		{"foo-machine1.example.com", "machine1", "foo", "foo.machine1.example.com", 200},
		{"old.example.com", "machine1", "svc", "svc.machine1.example.com", 200},
		{"twitter-bookmark-hub.example.com", "machine1", "bookmark", "bookmark.machine1.example.com", 200},
		{"offsite.example.com", "", "", "", 404},
		{"badtarget.example.com", "", "", "", 404},
		{"nohyphen.example.com", "", "", "", 404},
		{"a.b.example.com", "", "", "", 404},
		{"evil.com", "", "", "", 404},
		{"broken.example.com", "", "", "", 502},
	}
	for _, c := range cases {
		m, s, i, st := serve(a, c.host)
		if m != c.machine || s != c.service || i != c.inner || st != c.status {
			t.Errorf("%s: got %q %q %q %d; want %q %q %q %d", c.host, m, s, i, st, c.machine, c.service, c.inner, c.status)
		}
	}
}

func TestAliasCache(t *testing.T) {
	a, calls := newAlias(t, nil)
	now := time.Unix(1000, 0)
	a.now = func() time.Time { return now }
	serve(a, "foo-machine1.example.com")
	serve(a, "foo-machine1.example.com")
	if *calls != 1 {
		t.Fatalf("lookups within TTL = %d, want 1", *calls)
	}
	now = now.Add(61 * time.Second)
	serve(a, "foo-machine1.example.com")
	if *calls != 2 {
		t.Fatalf("lookups after TTL = %d, want 2", *calls)
	}
}

func TestAliasNotFoundIsNoAlias(t *testing.T) {
	a, _ := newAlias(t, nil)
	a.lookupCNAME = func(context.Context, string) (string, error) {
		return "", &net.DNSError{IsNotFound: true}
	}
	if m, _, _, st := serve(a, "foo-machine1.example.com"); st != 200 || m != "machine1" {
		t.Fatalf("got machine %q status %d", m, st)
	}
}

func TestAliasValidate(t *testing.T) {
	if (&Alias{}).Validate() == nil {
		t.Fatal("empty domain must be rejected")
	}
	for _, ov := range []map[string]string{
		{"a.b.example.com": "machine1.example.com"},        // 外側が 1 ラベルでない
		{"legacy.evil.com": "machine1.example.com"},        // 外側がドメインの外
		{"legacy.example.com": "machine1.evil.com"},        // 内側がドメインの外
		{"legacy.example.com": "a.b.machine1.example.com"}, // 内側が 3 階層以上
		{"legacy.example.com": "example.com"},              // 内側がマシン名を持たない
		{"legacy.example.com": "-x.example.com"},           // 不正なラベル
	} {
		if (&Alias{Domain: "example.com", Overrides: ov}).Validate() == nil {
			t.Errorf("overrides %v must be rejected", ov)
		}
	}
}

func TestAliasOverrides(t *testing.T) {
	a, calls := newAlias(t, map[string]string{"legacy.example.com": "svc-machine2.example.com"})
	a.Overrides = map[string]string{
		"legacy.example.com":   "machine1.example.com",     // サービス名の無い形
		"odd-name.example.com": "app.machine2.example.com", // 通常の規則なら別の解釈になる名前
	}
	if err := a.Validate(); err != nil {
		t.Fatal(err)
	}
	cases := []struct{ host, machine, inner string }{
		{"Legacy.example.com:80", "machine1", "machine1.example.com"},
		{"odd-name.example.com", "machine2", "app.machine2.example.com"},
	}
	for _, c := range cases {
		m, s, i, st := serve(a, c.host)
		if m != c.machine || s != "" || i != c.inner || st != 200 {
			t.Errorf("%s: got %q %q %q %d", c.host, m, s, i, st)
		}
	}
	if *calls != 0 {
		t.Fatalf("CNAME lookups for an override = %d, want 0", *calls)
	}
	// 対応付けが無い名前は従来どおり
	if m, s, _, st := serve(a, "foo-machine1.example.com"); m != "machine1" || s != "foo" || st != 200 {
		t.Fatalf("not overridden: got %q %q %d", m, s, st)
	}
}

func TestAliasOverridesCaddyfile(t *testing.T) {
	parse := func(src string) (*Alias, error) {
		a := &Alias{}
		return a, a.UnmarshalCaddyfile(caddyfile.NewTestDispenser(src))
	}
	a, err := parse("ingress_alias {\n domain example.com\n overrides Legacy.example.com=machine1.example.com,odd-name.example.com=app.machine2.example.com,\n}")
	if err != nil || len(a.Overrides) != 2 || a.Overrides["legacy.example.com"] != "machine1.example.com" {
		t.Fatalf("got %v, %v", a.Overrides, err)
	}
	// 環境変数が空のとき、引数は無い
	if a, err = parse("ingress_alias {\n domain example.com\n overrides\n}"); err != nil || len(a.Overrides) != 0 {
		t.Fatalf("empty: got %v, %v", a.Overrides, err)
	}
	for _, src := range []string{
		"ingress_alias {\n overrides a.example.com\n}",
		"ingress_alias {\n overrides a.example.com=\n}",
		"ingress_alias {\n overrides =b.example.com\n}",
		"ingress_alias {\n overrides a.example.com=b.example.com c.example.com=d.example.com\n}",
		"ingress_alias {\n overrides a.example.com=b.example.com,A.example.com=c.example.com\n}",
	} {
		if _, err := parse(src); err == nil {
			t.Errorf("%q must be rejected", src)
		}
	}
}
