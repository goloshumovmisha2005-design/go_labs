#!/bin/bash
set -e
cd "$HOME/go-course/au_guard"
mkdir -p evidence/lab09
bash scripts/check.sh > evidence/lab09/check.txt 2>&1
CGO_ENABLED=1 GOMAXPROCS=2 go test -race -count=1 ./internal/authn ./internal/policy ./internal/tools ./internal/httpapi > evidence/lab09/race.txt 2>&1
go test ./internal/httpapi -run TestServerLiveCodes -v -count=1 > evidence/lab09/http-live.txt 2>&1
go test ./internal/authn ./internal/policy ./internal/tools -v -count=1 > evidence/lab09/security-tests.txt 2>&1
go build -o bin/au-guard ./cmd/au-guard
TOKEN_DIR="$HOME/.config/au_guard_lab09"
rm -rf "$TOKEN_DIR"
./bin/au-guard token init --out-dir "$TOKEN_DIR" > evidence/lab09/token-init.txt 2>&1
chmod 700 "$TOKEN_DIR"
chmod 600 "$TOKEN_DIR"/tokens.json "$TOKEN_DIR"/*.token
echo EVIDENCE09-DONE
