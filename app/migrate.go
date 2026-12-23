package main

import (
	"context"
	"embed"
	"fmt"
	"io/fs"
	"log/slog"
	"sort"
	"strings"

	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed migrations/*.sql
var migrationsFS embed.FS

// migration is one forward-only SQL file, e.g. migrations/0001_init.sql.
type migration struct {
	version string
	sql     string
}

// loadMigrations returns migrations sorted by filename. Filenames must start
// with a zero-padded number so lexical order equals apply order.
func loadMigrations(fsys fs.FS) ([]migration, error) {
	entries, err := fs.Glob(fsys, "migrations/*.sql")
	if err != nil {
		return nil, err
	}
	sort.Strings(entries)
	out := make([]migration, 0, len(entries))
	seen := map[string]bool{}
	for _, path := range entries {
		name := strings.TrimSuffix(strings.TrimPrefix(path, "migrations/"), ".sql")
		prefix, _, ok := strings.Cut(name, "_")
		if !ok || prefix == "" || strings.Trim(prefix, "0123456789") != "" {
			return nil, fmt.Errorf("migration %q: name must look like 0001_description.sql", path)
		}
		if seen[prefix] {
			return nil, fmt.Errorf("migration %q: duplicate version %s", path, prefix)
		}
		seen[prefix] = true
		body, err := fs.ReadFile(fsys, path)
		if err != nil {
			return nil, err
		}
		out = append(out, migration{version: name, sql: string(body)})
	}
	return out, nil
}

// migrate applies pending migrations, each in its own transaction. A
// session-level advisory lock prevents two deploys migrating concurrently.
func migrate(ctx context.Context, pool *pgxpool.Pool, fsys fs.FS) (int, error) {
	migs, err := loadMigrations(fsys)
	if err != nil {
		return 0, err
	}

	conn, err := pool.Acquire(ctx)
	if err != nil {
		return 0, err
	}
	defer conn.Release()

	const lockID = 727274 // arbitrary, constant per application
	if _, err := conn.Exec(ctx, "SELECT pg_advisory_lock($1)", lockID); err != nil {
		return 0, fmt.Errorf("advisory lock: %w", err)
	}
	defer func() { _, _ = conn.Exec(context.Background(), "SELECT pg_advisory_unlock($1)", lockID) }()

	if _, err := conn.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version    text PRIMARY KEY,
		applied_at timestamptz NOT NULL DEFAULT now()
	)`); err != nil {
		return 0, err
	}

	applied := 0
	for _, m := range migs {
		var exists bool
		if err := conn.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM schema_migrations WHERE version = $1)", m.version).Scan(&exists); err != nil {
			return applied, err
		}
		if exists {
			continue
		}
		tx, err := conn.Begin(ctx)
		if err != nil {
			return applied, err
		}
		if _, err := tx.Exec(ctx, m.sql); err != nil {
			_ = tx.Rollback(ctx)
			return applied, fmt.Errorf("migration %s: %w", m.version, err)
		}
		if _, err := tx.Exec(ctx, "INSERT INTO schema_migrations (version) VALUES ($1)", m.version); err != nil {
			_ = tx.Rollback(ctx)
			return applied, err
		}
		if err := tx.Commit(ctx); err != nil {
			return applied, err
		}
		slog.Info("applied migration", "version", m.version)
		applied++
	}
	return applied, nil
}
