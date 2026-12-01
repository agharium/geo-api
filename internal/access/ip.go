package access

import (
	"net"
	"net/http"
	"strings"
)

// RealClientIP returns the best-effort client IP for rate limiting.
//
// When proxy trust is enabled, CF-Connecting-IP is used only when the immediate
// peer is loopback. X-Forwarded-For is never trusted.
func RealClientIP(r *http.Request, trustProxyHeaders bool) string {
	peerIP := normalizeIP(stripHostPort(r.RemoteAddr))
	if trustProxyHeaders && isLoopbackIP(peerIP) {
		if ip := normalizeIP(r.Header.Get("CF-Connecting-IP")); ip != "" {
			return ip
		}
	}
	return peerIP
}

func stripHostPort(addr string) string {
	addr = strings.TrimSpace(addr)
	if addr == "" {
		return ""
	}
	host, _, err := net.SplitHostPort(addr)
	if err == nil {
		return host
	}
	// Bare IPv6 without brackets may fail SplitHostPort; return as-is for ParseIP.
	return addr
}

func normalizeIP(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	// Some proxies wrap IPv6 in brackets.
	raw = strings.Trim(raw, "[]")
	ip := net.ParseIP(raw)
	if ip == nil {
		return ""
	}
	return ip.String()
}

func isLoopbackIP(raw string) bool {
	ip := net.ParseIP(raw)
	return ip != nil && ip.IsLoopback()
}
