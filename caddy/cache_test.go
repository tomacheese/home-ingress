package ingress

import (
	"fmt"
	"testing"
	"time"
)

func TestTTLCacheExpiry(t *testing.T) {
	var c ttlCache[string]
	now := time.Unix(1000, 0)
	c.set("k", "v", time.Minute, now)
	if v, ok := c.get("k", now.Add(59*time.Second)); !ok || v != "v" {
		t.Fatalf("expected hit, got %q %v", v, ok)
	}
	if _, ok := c.get("k", now.Add(time.Minute)); ok {
		t.Fatal("expected miss after expiry")
	}
}

func TestTTLCacheLimit(t *testing.T) {
	var c ttlCache[int]
	now := time.Unix(1000, 0)
	for i := 0; i < cacheLimit+10; i++ {
		c.set(fmt.Sprint(i), i, time.Hour, now)
	}
	if len(c.m) > cacheLimit {
		t.Fatalf("cache grew to %d entries, limit %d", len(c.m), cacheLimit)
	}
	if _, ok := c.get(fmt.Sprint(cacheLimit+9), now); !ok {
		t.Fatal("newest entry must be kept")
	}
}
