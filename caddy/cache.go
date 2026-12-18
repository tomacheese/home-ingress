package ingress

import (
	"sync"
	"time"
)

const cacheLimit = 1024

type cacheEntry[V any] struct {
	value   V
	expires time.Time
}

// ttlCache は有効期限付きの小さなキャッシュ。外から来る名前でメモリが増え続けないよう、件数に上限を設ける。
type ttlCache[V any] struct {
	mu sync.Mutex
	m  map[string]cacheEntry[V]
}

func (c *ttlCache[V]) get(key string, now time.Time) (v V, ok bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, found := c.m[key]
	if !found || !now.Before(e.expires) {
		return v, false
	}
	return e.value, true
}

func (c *ttlCache[V]) set(key string, v V, ttl time.Duration, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.m == nil {
		c.m = make(map[string]cacheEntry[V])
	}
	if len(c.m) >= cacheLimit {
		for k, e := range c.m {
			if !now.Before(e.expires) {
				delete(c.m, k)
			}
		}
		if len(c.m) >= cacheLimit {
			clear(c.m)
		}
	}
	c.m[key] = cacheEntry[V]{value: v, expires: now.Add(ttl)}
}
