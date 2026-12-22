#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/observe/log.go ] || { echo "Сначала ЛР12"; exit 1; }
command -v gcc >/dev/null || { echo "Нужен gcc"; exit 1; }
command -v git >/dev/null || { echo "Нужен git"; exit 1; }
mkdir -p internal/buildinfo tools/bin tools/downloads deployments/systemd evidence/lab13 docs

cat > internal/buildinfo/buildinfo.go <<'EOF'
package buildinfo

// Version и Revision задаются через -ldflags при выпуске.
// Значения по умолчанию используются только для локальной разработки.
var (
	Version  = "dev"
	Revision = "unknown"
)
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/cli/run.go")
s = p.read_text()

old = '\t"example.org/auguard/internal/authn"\n'
assert s.count(old) == 1
s = s.replace(old, '\t"example.org/auguard/internal/authn"\n\t"example.org/auguard/internal/buildinfo"\n', 1)
old = '\t"os"\n'
assert s.count(old) == 1
s = s.replace(old, '\t"os"\n\t"runtime"\n', 1)

old = '''	case "token":
		return runToken(args[1:], out, errOut)'''
assert s.count(old) == 1
s = s.replace(old, '''	case "token":
		return runToken(args[1:], out, errOut)
	case "version":
		return runVersion(out)''', 1)

old = '''	fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
}'''
assert s.count(old) == 1
s = s.replace(old, '''	fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
	fmt.Fprintln(errOut, "usage: au-guard version")
}

func runVersion(out io.Writer) int {
	enc := json.NewEncoder(out)
	if err := enc.Encode(map[string]string{
		"version":  buildinfo.Version,
		"revision": buildinfo.Revision,
		"go":       runtime.Version(),
		"platform": runtime.GOOS + "/" + runtime.GOARCH,
	}); err != nil {
		return 4
	}
	return 0
}''', 1)
p.write_text(s)
print("cli version command added")
PY

cat > internal/cli/version_test.go <<'EOF'
package cli_test

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestVersionCommandIsPureJSON(t *testing.T) {
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), []string{"version"}, strings.NewReader(""), &out, &errOut)
	if code != 0 {
		t.Fatalf("code=%d", code)
	}
	if errOut.Len() != 0 {
		t.Fatalf("stderr must be empty, got %q", errOut.String())
	}
	var v map[string]string
	if err := json.Unmarshal(out.Bytes(), &v); err != nil {
		t.Fatalf("version output is not JSON: %v", err)
	}
	for _, key := range []string{"version", "revision", "go", "platform"} {
		if v[key] == "" {
			t.Fatalf("missing %s", key)
		}
	}
}
EOF

cat > .golangci.yml <<'EOF'
version: "2"

linters:
  default: none
  enable:
    - govet
    - ineffassign
    - staticcheck
    - unused
  exclusions:
    generated: lax
    paths:
      - vendor
      - dist
      - tools
      - evidence

formatters:
  enable:
    - gofmt
  exclusions:
    paths:
      - vendor
      - dist
      - tools
EOF

cat > scripts/tools.sh <<'EOF'
#!/bin/bash
# Установка анализаторов с закреплёнными версиями.
# Отклонение фиксируется явно, а не подменяется молча.
set -eu
cd "$(dirname "$0")/.."
mkdir -p tools/bin tools/downloads evidence/lab13
export GOBIN="$PWD/tools/bin"
export GOFLAGS=
export GOPROXY=https://proxy.golang.org,direct

{
  echo "== pinned targets =="
  echo "govulncheck v1.8.0"
  echo "golangci-lint v2.14.0"
} > evidence/lab13/tools-target.txt

if go install golang.org/x/vuln/cmd/govulncheck@v1.8.0 2>>evidence/lab13/tools-install.txt; then
  echo "govulncheck=v1.8.0" >> evidence/lab13/tools-target.txt
else
  echo "govulncheck v1.8.0 unavailable; falling back to latest" >> evidence/lab13/tools-install.txt
  go install golang.org/x/vuln/cmd/govulncheck@latest 2>>evidence/lab13/tools-install.txt
  echo "govulncheck=latest (deviation)" >> evidence/lab13/tools-target.txt
fi

ver=2.14.0
tarball="golangci-lint-${ver}-linux-amd64.tar.gz"
base="https://github.com/golangci/golangci-lint/releases/download/v${ver}"
if curl -fsSL "$base/$tarball" -o "tools/downloads/$tarball" \
  && curl -fsSL "$base/golangci-lint-${ver}-checksums.txt" -o "tools/downloads/checksums.txt"; then
  (
    cd tools/downloads
    grep " $tarball\$" checksums.txt > expected.txt
    sha256sum -c expected.txt
    tar -xzf "$tarball"
    find . -name golangci-lint -type f -exec cp {} ../bin/golangci-lint \;
  ) >> evidence/lab13/tools-install.txt 2>&1
  echo "golangci-lint=v${ver} (checksum verified)" >> evidence/lab13/tools-target.txt
else
  echo "golangci-lint v${ver} tarball unavailable; falling back to go install" >> evidence/lab13/tools-install.txt
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest 2>>evidence/lab13/tools-install.txt
  echo "golangci-lint=latest (deviation)" >> evidence/lab13/tools-target.txt
fi

tools/bin/govulncheck -version >> evidence/lab13/tools-target.txt 2>&1 || true
tools/bin/golangci-lint version >> evidence/lab13/tools-target.txt 2>&1 || true
cat evidence/lab13/tools-target.txt
EOF
chmod +x scripts/tools.sh

cat > scripts/gate.sh <<'EOF'
#!/bin/bash
# Gate не должен проходить при недоступной базе уязвимостей.
set -eu
cd "$(dirname "$0")/.."

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-mod=vendor
export CGO_ENABLED=1
export GOPROXY=off
export GOTELEMETRY=off
unset GOROOT GOEXPERIMENT

expected=$(cat toolchain.txt)
actual=$(go version)
if [ "$actual" != "$expected" ]; then
  printf 'Toolchain mismatch: expected [%s], got [%s]\n' "$expected" "$actual" >&2
  exit 1
fi

[ -d vendor ] || { echo "vendor/ отсутствует: выполните go mod vendor" >&2; exit 1; }
[ -x tools/bin/golangci-lint ] || { echo "golangci-lint не установлен" >&2; exit 1; }
[ -x tools/bin/govulncheck ] || { echo "govulncheck не установлен" >&2; exit 1; }

cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
export GOCACHE="$cache"

unformatted=$(gofmt -l cmd internal)
if [ -n "$unformatted" ]; then
  printf 'Run gofmt for:\n%s\n' "$unformatted" >&2
  exit 1
fi

go vet ./...
go test -count=1 ./...
go test -race -count=1 ./...
tools/bin/golangci-lint run
tools/bin/govulncheck ./...
printf 'GATE OK\n'
EOF
chmod +x scripts/gate.sh

cat > scripts/release.sh <<'EOF'
#!/bin/bash
# usage: bash scripts/release.sh 0.13.0
set -eu
cd "$(dirname "$0")/.."
VERSION=${1:?usage: bash scripts/release.sh VERSION}

if [ -n "$(git status --porcelain)" ]; then
  echo "release: рабочее дерево не чистое" >&2
  exit 1
fi
REV=$(git rev-parse HEAD)
[ -d vendor ] || { echo "release: vendor/ отсутствует" >&2; exit 1; }

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-mod=vendor
export CGO_ENABLED=1
export GOPROXY=off
export GOOS=linux
export GOARCH=amd64
export GOAMD64=v1
unset GOROOT GOEXPERIMENT

LDFLAGS="-X example.org/auguard/internal/buildinfo.Version=$VERSION -X example.org/auguard/internal/buildinfo.Revision=$REV"
OUT="dist/au-guard-$VERSION"
mkdir -p "$OUT"

cache1=$(mktemp -d)
cache2=$(mktemp -d)
trap 'rm -rf -- "$cache1" "$cache2"' EXIT

GOCACHE="$cache1" go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$OUT/au-guard" ./cmd/au-guard
GOCACHE="$cache2" go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$cache2/au-guard" ./cmd/au-guard
cmp "$OUT/au-guard" "$cache2/au-guard"

"$OUT/au-guard" version > "$OUT/version.json"
{
  go version
  echo "GOFLAGS=$GOFLAGS"
  echo "CGO_ENABLED=$CGO_ENABLED"
  echo "revision=$REV"
} > "$OUT/build.txt"
rpm -q golang gcc glibc-devel git-core > "$OUT/packages.txt" 2>&1 || echo "rpm query unavailable" >> "$OUT/packages.txt"
(
  cd "$OUT"
  sha256sum au-guard version.json build.txt packages.txt > SHA256SUMS
)
printf 'RELEASE OK %s\n' "$OUT"
EOF
chmod +x scripts/release.sh

cat > deployments/systemd/au-guard.service.in <<'EOF'
[Unit]
Description=au_guard local ingestion API
After=network.target

[Service]
Type=simple
ExecStart=@HOME@/go-course/au_guard/bin/au-guard serve --addr 127.0.0.1:8080 --tokens-file @HOME@/.config/au_guard/tokens.json --artifact-root @HOME@/go-course/au_guard/var/artifacts --db @HOME@/go-course/au_guard/var/state.db
WorkingDirectory=@HOME@/go-course/au_guard
Restart=on-failure
TimeoutStopSec=10
NoNewPrivileges=yes
UMask=0077
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=@HOME@/go-course/au_guard/var

[Install]
WantedBy=default.target
EOF

cat > scripts/install-unit.sh <<'EOF'
#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
dir="$HOME/.config/systemd/user"
mkdir -p "$dir"
sed "s|@HOME@|$HOME|g" deployments/systemd/au-guard.service.in > "$dir/au-guard.service"
chmod 0644 "$dir/au-guard.service"
systemd-analyze --user verify "$dir/au-guard.service" || true
echo "unit installed: $dir/au-guard.service"
EOF
chmod +x scripts/install-unit.sh

cat > .gitlab-ci.yml <<'EOF'
stages:
  - gate
  - release

variables:
  GOFLAGS: "-mod=vendor"
  CGO_ENABLED: "1"

gate:
  stage: gate
  tags: [alt-p11]
  script:
    - bash scripts/gate.sh

release:
  stage: release
  tags: [alt-p11]
  script:
    - bash scripts/release.sh 0.13.0
  artifacts:
    paths:
      - dist/
EOF

cat > scripts/lab13-experiments.sh <<'EOF'
#!/bin/bash
# Негативные эксперименты выполняются без изменения исправленного варианта.
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab13"
mkdir -p "$ev"

# 1. Грязное дерево блокирует выпуск.
touch .release-dirty-marker
set +e
bash scripts/release.sh 0.13.0 > "$ev/dirty-tree.txt" 2>&1
echo "dirty exit=$?" >> "$ev/dirty-tree.txt"
set -e
rm -f .release-dirty-marker

# 2. Сборка без -trimpath даёт другой бинарник.
cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
REV=$(git rev-parse HEAD)
LDFLAGS="-X example.org/auguard/internal/buildinfo.Version=0.13.0 -X example.org/auguard/internal/buildinfo.Revision=$REV"
GOFLAGS=-mod=vendor CGO_ENABLED=1 GOPROXY=off GOCACHE="$cache/a" \
  go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$cache/trim" ./cmd/au-guard
GOFLAGS=-mod=vendor CGO_ENABLED=1 GOPROXY=off GOCACHE="$cache/b" \
  go build -buildvcs=false -ldflags "$LDFLAGS" -o "$cache/notrim" ./cmd/au-guard
set +e
cmp "$cache/trim" "$cache/notrim" > "$ev/trimpath-diff.txt" 2>&1
echo "cmp exit=$?" >> "$ev/trimpath-diff.txt"
set -e

# 3. Недоступная база уязвимостей валит gate, а не даёт «чисто».
set +e
HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 \
  tools/bin/govulncheck ./... > "$ev/vuln-db-unavailable.txt" 2>&1
echo "govulncheck exit=$?" >> "$ev/vuln-db-unavailable.txt"
set -e
echo "EXPERIMENTS OK"
EOF
chmod +x scripts/lab13-experiments.sh

gofmt -w internal cmd
go mod vendor
bash scripts/tools.sh
git add -A
git commit -m "lab13: add supply chain gates and ALT release"

mkdir -p evidence/lab13
bash scripts/gate.sh > evidence/lab13/gate.txt 2>&1
bash scripts/release.sh 0.13.0 > evidence/lab13/release.txt 2>&1
cp dist/au-guard-0.13.0/version.json evidence/lab13/version.json
cp dist/au-guard-0.13.0/SHA256SUMS evidence/lab13/SHA256SUMS
cp dist/au-guard-0.13.0/packages.txt evidence/lab13/packages.txt
go list -m all > evidence/lab13/modules.txt
cat evidence/lab13/version.json

bash scripts/lab13-experiments.sh
bash scripts/install-unit.sh

git add -A
git commit -m "lab13: record execution evidence and report facts"
git tag lab13
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab13
fi
echo "ЛР13 готова: тег lab13"