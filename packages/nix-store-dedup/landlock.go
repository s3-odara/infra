//go:build linux

package main

import (
	"fmt"
	"syscall"

	"github.com/landlock-lsm/go-landlock/landlock"
	ll "github.com/landlock-lsm/go-landlock/landlock/syscall"
)

// Fail closed rather than best-effort so kernel ABI regressions surface immediately.
func confineLandlockFDs(readOnlyDirFDs []int) error {
	rulesetFD, flags, err := landlock.V11.NewRulesetFD()
	if err != nil {
		return fmt.Errorf("create landlock ruleset: %w", err)
	}
	defer syscall.Close(rulesetFD)

	for _, dirFD := range readOnlyDirFDs {
		attr := ll.PathBeneathAttr{
			AllowedAccess: ll.AccessFSReadFile | ll.AccessFSReadDir,
			ParentFd:      dirFD,
		}
		if err := ll.LandlockAddPathBeneathRule(rulesetFD, &attr, 0); err != nil {
			return fmt.Errorf("add landlock rule for fd %d: %w", dirFD, err)
		}
	}

	if err := ll.LandlockRestrictSelf(rulesetFD, flags|ll.FlagRestrictSelfTSync|ll.FlagRestrictSelfNoNewPrivs); err != nil {
		return fmt.Errorf("landlock_restrict_self: %w", err)
	}
	return nil
}
