package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"sync/atomic"
	"time"
)

// Pinger is satisfied by *pgxpool.Pool and the Redis wrapper, and by fakes in tests.
type Pinger interface {
	Ping(ctx context.Context) error
}

// Counter is a minimal key/value increment, backed by Redis in production.
type Counter interface {
	Incr(ctx context.Context, key string) (int64, error)
}

type serverDeps struct {
	version string
	db      Pinger
	cache   Pinger
	counter Counter
}

type metrics struct {
	requests    atomic.Uint64
	readyFailed atomic.Uint64
}

func newServer(d serverDeps) http.Handler {
	m := &metrics{}
	mux := http.NewServeMux()

	// Liveness: the process is up and serving. Never touches dependencies,
	// so a database outage does not cause Docker to restart-loop the app.
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})

	// Readiness: dependencies reachable. deploy.sh gates traffic on this.
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		checks := map[string]string{"postgres": "ok", "redis": "ok"}
		status := http.StatusOK
		if err := d.db.Ping(ctx); err != nil {
			checks["postgres"] = err.Error()
			status = http.StatusServiceUnavailable
		}
		if err := d.cache.Ping(ctx); err != nil {
			checks["redis"] = err.Error()
			status = http.StatusServiceUnavailable
		}
		if status != http.StatusOK {
			m.readyFailed.Add(1)
		}
		writeJSON(w, status, checks)
	})

	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		n, err := d.counter.Incr(r.Context(), "visits")
		if err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "cache unavailable"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"version": d.version, "visits": n})
	})

	// Hand-written Prometheus text exposition keeps the dependency list short.
	// Nginx denies /metrics from the public internet; Prometheus scrapes it
	// directly on the internal network.
	mux.HandleFunc("GET /metrics", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		_, _ = fmt.Fprintf(w, "# HELP app_http_requests_total Requests handled.\n# TYPE app_http_requests_total counter\napp_http_requests_total %d\n", m.requests.Load())
		_, _ = fmt.Fprintf(w, "# HELP app_readiness_failures_total Failed readiness checks.\n# TYPE app_readiness_failures_total counter\napp_readiness_failures_total %d\n", m.readyFailed.Load())
		_, _ = fmt.Fprintf(w, "# HELP app_build_info Build metadata.\n# TYPE app_build_info gauge\napp_build_info{version=%q} 1\n", d.version)
	})

	return countRequests(m, mux)
}

func countRequests(m *metrics, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		m.requests.Add(1)
		next.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
