#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

//go:noinline
func sumNoHint(s []int) int {
	return s[0] + s[1] + s[2] + s[3]
}

//go:noinline
func sumWithHint(s []int) int {
	_ = s[3] // early bounds check proves s[0..2] in bounds
	return s[0] + s[1] + s[2] + s[3]
}

func main() {
	a := []int{1, 2, 3, 4}
	_ = sumNoHint(a) + sumWithHint(a)
}
EOF
(cd "$d" && go build -gcflags='-d=ssa/check_bce/debug=1' -o "$d/bin" main.go 2>&1)
