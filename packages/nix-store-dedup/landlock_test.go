//go:build linux

package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"syscall"
	"testing"

	ll "github.com/landlock-lsm/go-landlock/landlock/syscall"
)

const requiredLandlockABI = 11

func TestConfineLandlockEnforcement(t *testing.T) {
	const helperEnv = "NIX_STORE_DEDUP_TEST_LANDLOCK_HELPER"
	if os.Getenv(helperEnv) == "1" {
		hostStore := os.Getenv("TEST_HOST_STORE")
		containersDir := os.Getenv("TEST_CONTAINERS_DIR")
		guestSecret := os.Getenv("TEST_GUEST_SECRET")

		cfg := config{
			hostStore:          hostStore,
			incusContainersDir: containersDir,
			minSize:            4096,
			dryRun:             true,
		}
		st, err := run(cfg, ops{
			readExtents: readExtents,
			confine:     confineLandlockFDs,
		}, os.Stderr)
		if err != nil {
			t.Fatalf("run with Landlock failed: %v", err)
		}
		if st.stores != 2 || st.filesDeduped != 1 {
			t.Fatalf("unexpected stats under Landlock: %+v", st)
		}

		if _, err := os.ReadFile(filepath.Join(hostStore, validHashA+"-pkg", "file")); err != nil {
			t.Fatalf("read inside host store failed: %v", err)
		}

		if err := os.WriteFile(filepath.Join(hostStore, "new.txt"), []byte("x"), 0o600); !errors.Is(err, syscall.EACCES) {
			t.Fatalf("write inside host store = %v, want EACCES", err)
		}

		if _, err := os.ReadFile(guestSecret); !errors.Is(err, syscall.EACCES) {
			t.Fatalf("read guest secret outside nix/store = %v, want EACCES", err)
		}
		return
	}

	abi, err := ll.LandlockGetABIVersion()
	if err != nil {
		if errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EOPNOTSUPP) {
			t.Skipf("Landlock unavailable on test kernel: %v", err)
		}
		t.Fatalf("LandlockGetABIVersion failed: %v", err)
	}
	if abi < requiredLandlockABI {
		t.Skipf("test kernel Landlock ABI v%d < required v%d", abi, requiredLandlockABI)
	}

	tmp := t.TempDir()
	hostStore := filepath.Join(tmp, "host-store")
	containersDir := filepath.Join(tmp, "containers")
	guestRoot := filepath.Join(containersDir, "user-1000_alpha", "rootfs")
	guestStore := filepath.Join(guestRoot, "nix", "store")

	writeFileSized(t, filepath.Join(hostStore, validHashA+"-pkg", "file"), 'a', 4096)
	writeFileSized(t, filepath.Join(guestStore, validHashA+"-pkg", "file"), 'a', 4096)
	guestSecret := filepath.Join(guestRoot, "etc", "secret")
	writeFileSized(t, guestSecret, 's', 64)

	cmd := exec.Command(os.Args[0], "-test.run=^"+regexp.QuoteMeta(t.Name())+"$")
	cmd.Env = append(os.Environ(),
		helperEnv+"=1",
		"TEST_HOST_STORE="+hostStore,
		"TEST_CONTAINERS_DIR="+containersDir,
		"TEST_GUEST_SECRET="+guestSecret,
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("landlock helper failed: %v\n%s", err, out)
	}
}
