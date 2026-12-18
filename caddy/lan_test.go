package ingress

import (
	"context"
	"errors"
	"net"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"github.com/caddyserver/caddy/v2/modules/caddyhttp"
)

func TestIsRFC1918(t *testing.T) {
	allow := []string{"10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.255", "192.168.0.1", "192.168.255.255"}
	deny := []string{"9.255.255.255", "11.0.0.1", "172.15.255.255", "172.32.0.1", "192.167.255.255", "192.169.0.1", "127.0.0.1", "169.254.0.1", "203.0.113.10", "::1", "fd00::1"}
	for _, s := range allow {
		if !isRFC1918(net.ParseIP(s)) {
			t.Errorf("%s must be allowed", s)
		}
	}
	for _, s := range deny {
		if isRFC1918(net.ParseIP(s)) {
			t.Errorf("%s must be denied", s)
		}
	}
	if !isRFC1918(net.ParseIP("::ffff:10.0.0.1")) {
		t.Error("IPv4-mapped IPv6 of a private address must be allowed")
	}
}

func newLAN(t *testing.T, lookup func(string) ([]net.IP, error)) *LAN {
	t.Helper()
	l := &LAN{Domain: "example.com"}
	if err := l.Provision(nopContext()); err != nil {
		t.Fatal(err)
	}
	l.lookupIP = func(_ context.Context, host string) ([]net.IP, error) { return lookup(host) }
	return l
}

func upstreams(t *testing.T, l *LAN, machine string) []string {
	t.Helper()
	req := httptest.NewRequest("GET", "http://x/", nil)
	req = caddyhttp.PrepareRequest(req, nopReplacer(), httptest.NewRecorder(), nil)
	if machine != "" {
		caddyhttp.SetVar(req.Context(), "ingress.machine", machine)
	}
	ups, err := l.GetUpstreams(req)
	if err != nil {
		t.Fatalf("GetUpstreams: %v", err)
	}
	var dials []string
	for _, u := range ups {
		dials = append(dials, u.Dial)
	}
	return dials
}

func TestLANFiltersToRFC1918(t *testing.T) {
	l := newLAN(t, func(host string) ([]net.IP, error) {
		if host != "machine1.example.com" {
			t.Errorf("unexpected lookup %q", host)
		}
		return []net.IP{net.ParseIP("192.168.1.5"), net.ParseIP("203.0.113.10"), net.ParseIP("2001:db8::1"), net.ParseIP("10.0.0.7")}, nil
	})
	got := upstreams(t, l, "machine1")
	want := []string{"192.168.1.5:443", "10.0.0.7:443"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestLANPublicOnlyAndNXDOMAINYieldNone(t *testing.T) {
	l := newLAN(t, func(host string) ([]net.IP, error) {
		if host == "gone.example.com" {
			return nil, &net.DNSError{IsNotFound: true}
		}
		return []net.IP{net.ParseIP("104.16.0.1")}, nil
	})
	if got := upstreams(t, l, "machine1"); len(got) != 0 {
		t.Fatalf("public IP must not be returned: %v", got)
	}
	if got := upstreams(t, l, "gone"); len(got) != 0 {
		t.Fatalf("NXDOMAIN must yield no upstreams: %v", got)
	}
}

func TestLANErrorsAndMissingMachine(t *testing.T) {
	l := newLAN(t, func(string) ([]net.IP, error) { return nil, errors.New("servfail") })
	req := httptest.NewRequest("GET", "http://x/", nil)
	req = caddyhttp.PrepareRequest(req, nopReplacer(), httptest.NewRecorder(), nil)
	if _, err := l.GetUpstreams(req); err == nil {
		t.Fatal("missing ingress.machine must fail")
	}
	caddyhttp.SetVar(req.Context(), "ingress.machine", "machine1")
	if _, err := l.GetUpstreams(req); err == nil {
		t.Fatal("lookup error must be returned")
	}
}

func TestLANCache(t *testing.T) {
	calls := 0
	l := newLAN(t, func(string) ([]net.IP, error) { calls++; return []net.IP{net.ParseIP("10.0.0.1")}, nil })
	now := time.Unix(1000, 0)
	l.now = func() time.Time { return now }
	upstreams(t, l, "machine1")
	upstreams(t, l, "machine1")
	if calls != 1 {
		t.Fatalf("lookups within TTL = %d, want 1", calls)
	}
	now = now.Add(31 * time.Second)
	upstreams(t, l, "machine1")
	if calls != 2 {
		t.Fatalf("lookups after TTL = %d, want 2", calls)
	}
}

func TestLANValidate(t *testing.T) {
	if (&LAN{}).Validate() == nil {
		t.Fatal("empty domain must be rejected")
	}
}
