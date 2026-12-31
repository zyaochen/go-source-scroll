#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

import "sync"

//go:noinline
func openCodedDefer(mu *sync.Mutex, x *int) {
	mu.Lock()
	defer mu.Unlock()
	*x++
}

func main() {
	var mu sync.Mutex
	x := 0
	openCodedDefer(&mu, &x)
}
EOF
(cd "$d" && go build -o "$d/bin" main.go && go tool objdump -s 'main\.openCodedDefer' "$d/bin" | head -n 35)
