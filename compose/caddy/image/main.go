// Caddy as its authors publish it, with every standard module and no other, built here so that a fix
// of Go or of a dependency does not wait for their next image. The versions are those of go.mod.
package main

import (
	caddycmd "github.com/caddyserver/caddy/v2/cmd"

	_ "github.com/caddyserver/caddy/v2/modules/standard"
)

func main() {
	caddycmd.Main()
}
