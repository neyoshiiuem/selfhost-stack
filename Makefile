# Common tasks. Run `make help` for the list.
# Targets that talk to Docker are meant for the server (or any Docker host);
# lint/test targets work on a laptop with the tools installed.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

COMPOSE := docker compose
MON     := $(COMPOSE) --profile monitoring

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

## ---- local checks
.PHONY: test lint shellcheck hadolint actionlint config check
test: ## Run app tests
	cd app && go vet ./... && go test -race -count=1 ./...

shellcheck: ## Lint shell scripts
	shellcheck -x -S style scripts/*.sh

hadolint: ## Lint the Dockerfile
	hadolint app/Dockerfile

actionlint: ## Lint GitHub Actions workflows
	actionlint

lint: shellcheck hadolint actionlint ## All linters

config: .env ## Validate compose config (needs Docker)
	$(COMPOSE) config --quiet
	$(MON) config --quiet

check: lint test ## Lint + test

## ---- running the stack (server)
.PHONY: up up-monitoring down ps logs tls tls-reload
.env:
	@echo ".env missing: cp .env.example .env and edit it" >&2; exit 1

up: .env ## Start core services
	$(COMPOSE) up -d --wait

up-monitoring: .env ## Start core + monitoring services
	$(MON) up -d --wait

down: ## Stop all services (volumes are kept)
	$(MON) down

ps: ## Service status
	$(MON) ps

logs: ## Follow logs (SERVICE=app to filter)
	$(MON) logs -f --tail=100 $(SERVICE)

tls: .env ## One-time Let's Encrypt bootstrap
	scripts/init-tls.sh

tls-reload: ## Reload nginx (e.g. after a manual cert renewal)
	$(COMPOSE) exec nginx nginx -s reload

## ---- operations (server)
.PHONY: deploy backup restore migrate
deploy: .env ## Roll out an image tag: make deploy TAG=sha-abc123
	@test -n "$(TAG)" || { echo "usage: make deploy TAG=<image-tag>" >&2; exit 2; }
	scripts/deploy.sh "$(TAG)"

backup: .env ## Dump PostgreSQL now
	scripts/backup-postgres.sh

restore: .env ## Restore a dump: make restore FILE=/var/backups/selfhost/postgres-...sql.gz
	@test -n "$(FILE)" || { echo "usage: make restore FILE=<dump.sql.gz>" >&2; exit 2; }
	scripts/restore-postgres.sh "$(FILE)"

migrate: .env ## Apply pending migrations with the current image
	$(COMPOSE) run --rm --no-deps app migrate
