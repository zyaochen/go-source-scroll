#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

var sink [][]byte

func main() {
	for i := 0; i < 6000; i++ {
		b := make([]byte, 4096)
		b[0] = byte(i)
		if i%64 == 0 {
			sink = append(sink, b)
		}
	}
}
EOF
(cd "$d" && go build -o "$d/bin" main.go)
echo "--- GOGC=100 ---"
GODEBUG=gctrace=1 GOGC=100 "$d/bin" 2>&1 | head -n 6
echo "--- GOGC=400 ---"
GODEBUG=gctrace=1 GOGC=400 "$d/bin" 2>&1 | head -n 6
