#!/usr/bin/env bash
set -Eeuo pipefail
command -v go >/dev/null 2>&1 || { echo "SKIP: go not found"; exit 0; }
go version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.go" <<'EOF'
package main

import (
	"fmt"
	"unsafe"
)

func main() {
	var s []byte
	var str string
	var anyVal any
	var m map[string]int
	var ch chan int
	fmt.Printf("slice     = %d B (ptr+len+cap)\n", unsafe.Sizeof(s))
	fmt.Printf("string    = %d B (ptr+len)\n", unsafe.Sizeof(str))
	fmt.Printf("interface = %d B (type+data)\n", unsafe.Sizeof(anyVal))
	fmt.Printf("map       = %d B (*hmap/Map)\n", unsafe.Sizeof(m))
	fmt.Printf("chan      = %d B (*hchan)\n", unsafe.Sizeof(ch))
}
EOF
(cd "$d" && go run main.go)
