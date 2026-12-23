package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
)

type fakePinger struct{ err error }

func (f fakePinger) Ping(context.Context) error { return f.err }

type fakeCounter struct {
	n   int64
	err error
}

func (f *fakeCounter) Incr(context.Context, string) (int64, error) {
	if f.err != nil {
		return 0, f.err
	}
	f.n++
	return f.n, nil
}

func newTestServer(db, cache error) http.Handler {
	return newServer(serverDeps{
		version: "test",
		db:      fakePinger{db},
		cache:   fakePinger{cache},
		counter: &fakeCounter{},
	})
}

func do(t *testing.T, h http.Handler, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(method, path, nil))
	return rec
}

func TestHealthzIgnoresDependencies(t *testing.T) {
	// Liveness must stay green even when the DB is down, otherwise Docker
	// would restart a healthy process during a database outage.
	h := newTestServer(errors.New("db down"), errors.New("redis down"))
	rec := do(t, h, http.MethodGet, "/healthz")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("content-type = %q", ct)
	}
}

func TestReadyz(t *testing.T) {
	cases := []struct {
		name      string
		db, cache error
		want      int
		failKey   string
	}{
		{"all ok", nil, nil, http.StatusOK, ""},
		{"db down", errors.New("conn refused"), nil, http.StatusServiceUnavailable, "postgres"},
		{"redis down", nil, errors.New("conn refused"), http.StatusServiceUnavailable, "redis"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rec := do(t, newTestServer(tc.db, tc.cache), http.MethodGet, "/readyz")
			if rec.Code != tc.want {
				t.Fatalf("status = %d, want %d", rec.Code, tc.want)
			}
			var body map[string]string
			if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
				t.Fatal(err)
			}
			if tc.failKey != "" && body[tc.failKey] == "ok" {
				t.Fatalf("expected %s to report failure, body=%v", tc.failKey, body)
			}
		})
	}
}

func TestIndexCountsVisits(t *testing.T) {
	h := newTestServer(nil, nil)
	for want := int64(1); want <= 2; want++ {
		rec := do(t, h, http.MethodGet, "/")
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d", rec.Code)
		}
		var body struct {
			Version string `json:"version"`
			Visits  int64  `json:"visits"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatal(err)
		}
		if body.Visits != want || body.Version != "test" {
			t.Fatalf("got %+v, want visits=%d version=test", body, want)
		}
	}
}

func TestIndexCacheDown(t *testing.T) {
	h := newServer(serverDeps{db: fakePinger{}, cache: fakePinger{}, counter: &fakeCounter{err: errors.New("x")}})
	if rec := do(t, h, http.MethodGet, "/"); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", rec.Code)
	}
}

func TestUnknownPathAndMethod(t *testing.T) {
	h := newTestServer(nil, nil)
	if rec := do(t, h, http.MethodGet, "/nope"); rec.Code != http.StatusNotFound {
		t.Fatalf("GET /nope = %d, want 404", rec.Code)
	}
	if rec := do(t, h, http.MethodPost, "/healthz"); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /healthz = %d, want 405", rec.Code)
	}
}

func TestMetrics(t *testing.T) {
	h := newTestServer(nil, nil)
	do(t, h, http.MethodGet, "/healthz")
	rec := do(t, h, http.MethodGet, "/metrics")
	body := rec.Body.String()
	for _, want := range []string{"app_http_requests_total 2", `app_build_info{version="test"} 1`} {
		if !strings.Contains(body, want) {
			t.Errorf("metrics missing %q:\n%s", want, body)
		}
	}
}

func TestLoadMigrations(t *testing.T) {
	t.Run("embedded files are valid", func(t *testing.T) {
		migs, err := loadMigrations(migrationsFS)
		if err != nil {
			t.Fatal(err)
		}
		if len(migs) == 0 || migs[0].version != "0001_init" {
			t.Fatalf("unexpected migrations: %+v", migs)
		}
	})
	t.Run("sorted by filename", func(t *testing.T) {
		fsys := fstest.MapFS{
			"migrations/0002_b.sql": {Data: []byte("b")},
			"migrations/0001_a.sql": {Data: []byte("a")},
		}
		migs, err := loadMigrations(fsys)
		if err != nil {
			t.Fatal(err)
		}
		if migs[0].version != "0001_a" || migs[1].version != "0002_b" {
			t.Fatalf("wrong order: %+v", migs)
		}
	})
	t.Run("rejects bad names and duplicates", func(t *testing.T) {
		for name, fsys := range map[string]fstest.MapFS{
			"no prefix": {"migrations/init.sql": {}},
			"non-digit": {"migrations/v1_init.sql": {}},
			"duplicate": {"migrations/0001_a.sql": {}, "migrations/0001_b.sql": {}},
		} {
			if _, err := loadMigrations(fsys); err == nil {
				t.Errorf("%s: expected error", name)
			}
		}
	})
}
