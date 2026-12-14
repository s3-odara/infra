//go:build linux

package main

import (
	"encoding/binary"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"unsafe"
)

func TestLandlockABILayout(t *testing.T) {
	if got := unsafe.Sizeof(landlockRulesetAttr{}); got != 24 {
		t.Errorf("sizeof(landlockRulesetAttr) = %d, want 24", got)
	}
	if got := unsafe.Offsetof(landlockRulesetAttr{}.HandledAccessNet); got != 8 {
		t.Errorf("offsetof(HandledAccessNet) = %d, want 8", got)
	}
	if got := unsafe.Offsetof(landlockRulesetAttr{}.Scoped); got != 16 {
		t.Errorf("offsetof(Scoped) = %d, want 16", got)
	}

	buf := encodePathBeneathRule(landlockAllowedReadOnlyDir, 42)
	if len(buf) != 12 {
		t.Fatalf("len(encodePathBeneathRule) = %d, want 12", len(buf))
	}
	if got := binary.NativeEndian.Uint64(buf[0:8]); got != 0x000c {
		t.Errorf("allowed_access = %#x, want 0x000c", got)
	}
	if got := int32(binary.NativeEndian.Uint32(buf[8:12])); got != 42 {
		t.Errorf("parent_fd = %d, want 42", got)
	}
}

func TestLandlockAttrForABI(t *testing.T) {
	// Concrete UAPI bitmasks from include/uapi/linux/landlock.h.
	cases := []struct {
		abi     int
		wantFS  uint64
		wantNet uint64
		wantScp uint64
	}{
		{abi: 1, wantFS: 0x01fff},
		{abi: 2, wantFS: 0x03fff},
		{abi: 3, wantFS: 0x07fff},
		{abi: 4, wantFS: 0x07fff, wantNet: 0x3},
		{abi: 5, wantFS: 0x0ffff, wantNet: 0x3},
		{abi: 6, wantFS: 0x0ffff, wantNet: 0x3, wantScp: 0x3},
		{abi: 9, wantFS: 0x1ffff, wantNet: 0x3, wantScp: 0x3},
		{abi: 10, wantFS: 0x1ffff, wantNet: 0xf, wantScp: 0x3},
	}

	for _, tc := range cases {
		attr := landlockAttrForABI(tc.abi)
		if attr.HandledAccessFS != tc.wantFS {
			t.Errorf("abi %d: HandledAccessFS = %#x, want %#x", tc.abi, attr.HandledAccessFS, tc.wantFS)
		}
		if attr.HandledAccessNet != tc.wantNet {
			t.Errorf("abi %d: HandledAccessNet = %#x, want %#x", tc.abi, attr.HandledAccessNet, tc.wantNet)
		}
		if attr.Scoped != tc.wantScp {
			t.Errorf("abi %d: Scoped = %#x, want %#x", tc.abi, attr.Scoped, tc.wantScp)
		}
	}
}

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

		// Reading inside the host store must succeed.
		if _, err := os.ReadFile(filepath.Join(hostStore, validHashA+"-pkg", "file")); err != nil {
			t.Fatalf("read inside host store failed: %v", err)
		}

		// Writing inside the host store must be denied.
		if err := os.WriteFile(filepath.Join(hostStore, "new.txt"), []byte("x"), 0o600); !errors.Is(err, syscall.EACCES) {
			t.Fatalf("write inside host store = %v, want EACCES", err)
		}

		// Reading a guest file outside rootfs/nix/store must be denied.
		if _, err := os.ReadFile(guestSecret); !errors.Is(err, syscall.EACCES) {
			t.Fatalf("read guest secret outside nix/store = %v, want EACCES", err)
		}
		return
	}

	if _, err := landlockABIVersion(); err != nil {
		if errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EOPNOTSUPP) {
			t.Skipf("Landlock unavailable on test kernel: %v", err)
		}
		t.Fatalf("landlockABIVersion failed: %v", err)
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

	cmd := exec.Command(os.Args[0], "-test.run=^TestConfineLandlockEnforcement$")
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
