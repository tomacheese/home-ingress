package ingress

import "testing"

func TestSplitHost(t *testing.T) {
	cases := []struct {
		host, label string
		ok          bool
	}{
		{"foo-machine1.example.com", "foo-machine1", true},
		{"FOO-Machine1.Example.COM:80", "foo-machine1", true},
		{"foo-machine1.example.com.", "foo-machine1", true},
		{"a.b.example.com", "", false},
		{"example.com", "", false},
		{"foo-machine1.evil.com", "", false},
		{"foo-machine1.example.com.evil.com", "", false},
		{"-foo.example.com", "", false},
		{"foo_bar.example.com", "", false},
		{"", "", false},
	}
	for _, c := range cases {
		label, ok := splitHost(c.host, "example.com")
		if label != c.label || ok != c.ok {
			t.Errorf("splitHost(%q) = %q, %v; want %q, %v", c.host, label, ok, c.label, c.ok)
		}
	}
}

func TestParseLabel(t *testing.T) {
	cases := []struct {
		label, service, machine string
		ok                      bool
	}{
		{"foo-machine1", "foo", "machine1", true},
		{"foo-bar-machine1", "foo-bar", "machine1", true},
		{"twitter-bookmark-hub-machine1", "twitter-bookmark-hub", "machine1", true},
		{"nohyphen", "", "", false},
		{"-machine1", "", "", false},
		{"foo-", "", "", false},
		{"", "", "", false},
	}
	for _, c := range cases {
		s, m, ok := parseLabel(c.label)
		if s != c.service || m != c.machine || ok != c.ok {
			t.Errorf("parseLabel(%q) = %q, %q, %v; want %q, %q, %v", c.label, s, m, ok, c.service, c.machine, c.ok)
		}
	}
}
