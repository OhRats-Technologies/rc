package server

import (
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// enforceCookieCSRF rejects cross-origin and sibling-subdomain mutating browser
// requests that rely on session or step-up cookies.
const defaultCSP = "default-src 'self'; " +
	"script-src 'self' https://assets.ohrats.party https://challenges.cloudflare.com; " +
	"style-src 'self' 'unsafe-inline' https://assets.ohrats.party https://fonts.googleapis.com; " +
	"font-src 'self' https://fonts.gstatic.com https://assets.ohrats.party data:; " +
	"img-src 'self' https://assets.ohrats.party data: blob:; " +
	"connect-src 'self' ws: wss: https://challenges.cloudflare.com; " +
	"frame-src https://challenges.cloudflare.com; " +
	"frame-ancestors 'none'; base-uri 'self'; object-src 'none'"

func (s *Server) setSecurityHeaders(w http.ResponseWriter, req *http.Request) {
	h := w.Header()
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Permissions-Policy", "camera=(), microphone=(), geolocation=(), payment=(), usb=()")
	h.Set("Content-Security-Policy", defaultCSP)
	if s.requestScheme(req) == "https" {
		h.Set("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
	}
}

func (s *Server) enforceCookieCSRF(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		s.setSecurityHeaders(w, req)
		if isMutatingMethod(req.Method) && usesCookieAuth(req) && !s.sameOriginRequest(req) {
			writeError(w, http.StatusForbidden, "cross-origin request rejected")
			return
		}
		next.ServeHTTP(w, req)
	})
}

func (s *Server) sameOriginWebSocket(req *http.Request) bool {
	origin := strings.TrimSpace(req.Header.Get("Origin"))
	if origin == "" || origin == "null" {
		return false
	}
	return s.sameOriginRequest(req)
}

func isMutatingMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodOptions:
		return false
	default:
		return true
	}
}

func usesCookieAuth(req *http.Request) bool {
	if strings.TrimSpace(req.Header.Get("X-RC-Key-ID")) != "" ||
		strings.TrimSpace(req.Header.Get("X-RC-Node-ID")) != "" ||
		strings.TrimSpace(req.Header.Get("Authorization")) != "" {
		return false
	}
	for _, name := range []string{sessionCookieName, stepUpCookieName} {
		if cookie, err := req.Cookie(name); err == nil && strings.TrimSpace(cookie.Value) != "" {
			return true
		}
	}
	return false
}

func (s *Server) sameOriginRequest(req *http.Request) bool {
	fetchSite := strings.ToLower(strings.TrimSpace(req.Header.Get("Sec-Fetch-Site")))
	origin := strings.TrimSpace(req.Header.Get("Origin"))
	if fetchSite != "" {
		if fetchSite != "same-origin" {
			return false
		}
		if origin == "" || origin == "null" {
			return true
		}
		return s.originAllowed(req, origin)
	}
	if origin == "" {
		return true
	}
	return s.originAllowed(req, origin)
}

func (s *Server) originAllowed(req *http.Request, origin string) bool {
	parsed, err := url.Parse(origin)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return false
	}
	if strings.EqualFold(parsed.Host, req.Host) && strings.EqualFold(parsed.Scheme, s.requestScheme(req)) {
		return true
	}
	if public := strings.TrimSpace(s.cfg.PublicURL); public != "" {
		if pubURL, err := url.Parse(public); err == nil &&
			strings.EqualFold(parsed.Host, pubURL.Host) &&
			strings.EqualFold(parsed.Scheme, pubURL.Scheme) {
			return true
		}
	}
	return false
}

func (s *Server) requestScheme(req *http.Request) string {
	if s.cfg.TrustProxy {
		if forwarded := headerFirst(req.Header.Get("X-Forwarded-Proto")); forwarded == "http" || forwarded == "https" {
			return forwarded
		}
	}
	if req.TLS != nil {
		return "https"
	}
	return "http"
}

type ipRateLimiter struct {
	mu     sync.Mutex
	window time.Duration
	limit  int
	hits   map[string][]time.Time
}

func newIPRateLimiter(limit int, window time.Duration) *ipRateLimiter {
	return &ipRateLimiter{
		limit:  limit,
		window: window,
		hits:   make(map[string][]time.Time),
	}
}

func (l *ipRateLimiter) Allow(req *http.Request, trustProxy bool) bool {
	if l == nil || l.limit <= 0 {
		return true
	}
	key := clientIP(req, trustProxy)
	now := time.Now()
	cutoff := now.Add(-l.window)

	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.hits) > 4096 {
		for k, times := range l.hits {
			if len(times) == 0 || times[len(times)-1].Before(cutoff) {
				delete(l.hits, k)
			}
		}
	}
	existing := l.hits[key]
	kept := existing[:0]
	for _, ts := range existing {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	if len(kept) >= l.limit {
		l.hits[key] = kept
		return false
	}
	l.hits[key] = append(kept, now)
	return true
}

func clientIP(req *http.Request, trustProxy bool) string {
	if trustProxy {
		if forwarded := headerFirst(req.Header.Get("X-Forwarded-For")); forwarded != "" {
			return forwarded
		}
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(req.RemoteAddr))
	if err == nil && host != "" {
		return host
	}
	return strings.TrimSpace(req.RemoteAddr)
}
