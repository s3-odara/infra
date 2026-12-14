//go:build linux

package main

import "github.com/landlock-lsm/go-landlock/landlock"

// Fail closed rather than best-effort so kernel ABI regressions surface immediately.
func confineLandlockDenyAll() error {
	return landlock.V11.Restrict()
}
