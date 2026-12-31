#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

import "sync"

func main() {
	var counter int
	var wg sync.WaitGroup
	wg.Add(2)
	for i := 0; i < 2; i++ {
		go func() {
			defer wg.Done()
			for j := 0; j < 1000; j++ {
				counter++
			}
		}()
	}
	wg.Wait()
}
EOF
echo "--- Expect WARNING: DATA RACE ---"
(cd "$d" && go run -race main.go 2>&1 | head -n 20) || true
