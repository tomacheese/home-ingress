// Package ingress は、外側の名前 {サービス}-{マシン}.{ドメイン} を解釈して中継先を決める Caddy モジュールを提供する。
package ingress

import (
	"net"
	"strings"
)

// validLabel は DNS ラベルとして使える小文字英数字とハイフンだけの文字列かを返す。
func validLabel(s string) bool {
	if len(s) == 0 || len(s) > 63 || s[0] == '-' || s[len(s)-1] == '-' {
		return false
	}
	for _, c := range s {
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' {
			return false
		}
	}
	return true
}

// splitHost は host から <ラベル>.<domain> のラベルを取り出す。
// 小文字化し、ポートと末尾のドットを除く。ラベルが 1 つでない、または不正な文字を含むときは ok=false。
func splitHost(host, domain string) (label string, ok bool) {
	host = strings.ToLower(host)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	host = strings.TrimSuffix(host, ".")
	domain = strings.ToLower(strings.TrimSuffix(domain, "."))
	label, found := strings.CutSuffix(host, "."+domain)
	if !found || !validLabel(label) {
		return "", false
	}
	return label, true
}

// parseLabel はラベルを最後のハイフンでサービスとマシンに分ける。
func parseLabel(label string) (service, machine string, ok bool) {
	if !validLabel(label) {
		return "", "", false
	}
	i := strings.LastIndexByte(label, '-')
	if i <= 0 || i == len(label)-1 {
		return "", "", false
	}
	return label[:i], label[i+1:], true
}

// innerMachine は内側の名前 {マシン}.{ドメイン} または {サービス}.{マシン}.{ドメイン} からマシン名を取り出す。
func innerMachine(inner, domain string) (machine string, ok bool) {
	rest, found := strings.CutSuffix(strings.ToLower(inner), "."+strings.ToLower(domain))
	if !found {
		return "", false
	}
	labels := strings.Split(rest, ".")
	if len(labels) > 2 {
		return "", false
	}
	for _, l := range labels {
		if !validLabel(l) {
			return "", false
		}
	}
	return labels[len(labels)-1], true
}
