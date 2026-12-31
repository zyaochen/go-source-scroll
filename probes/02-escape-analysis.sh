#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

type Point struct{ X, Y int64 }

//go:noinline
func stayOnStack() int64 {
	p := Point{X: 1, Y: 2}
	return p.X + p.Y
}

//go:noinline
func escapeToHeap() *Point {
	p := Point{X: 3, Y: 4}
	return &p
}

func main() {
	_ = stayOnStack()
	_ = escapeToHeap()
}
EOF
(cd "$d" && go build -gcflags='-m=2' -o "$d/bin" main.go 2>&1)
