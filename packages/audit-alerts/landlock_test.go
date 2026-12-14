//go:build linux

package main

import (
	"bytes"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"syscall"
	"testing"

	ll "github.com/landlock-lsm/go-landlock/landlock/syscall"
)

const requiredLandlockABI = 11

func TestRunConfinesProcessWithLandlock(t *testing.T) {
	const helperEnv = "AUDIT_ALERTS_LANDLOCK_HELPER"
	if os.Getenv(helperEnv) == "1" {
		allowedPath := os.Getenv("AUDIT_ALERTS_ALLOWED_FILE")
		deniedPath := os.Getenv("AUDIT_ALERTS_DENIED_FILE")
		tcpAddr := os.Getenv("AUDIT_ALERTS_TCP_ADDR")

		var out bytes.Buffer
		if err := run(1000, 2000, 60, []string{allowedPath}, &out); err != nil {
			t.Fatalf("run under Landlock failed: %v", err)
		}
		want := "1x LANDLOCK_DENIED blockers=fs.read_file domain=deadbeef\n"
		if got := out.String(); got != want {
			t.Fatalf("run output = %q, want %q", got, want)
		}

		if f, err := os.Open(deniedPath); err == nil {
			f.Close()
			t.Fatal("open of new file unexpectedly succeeded under Landlock")
		} else if !errors.Is(err, syscall.EACCES) {
			t.Fatalf("open error = %v, want EACCES", err)
		}

		if conn, err := net.Dial("tcp", tcpAddr); err == nil {
			conn.Close()
			t.Fatal("TCP connect unexpectedly succeeded under Landlock")
		} else if !errors.Is(err, syscall.EACCES) {
			t.Fatalf("tcp dial error = %v, want EACCES", err)
		}
		return
	}

	abi, err := ll.LandlockGetABIVersion()
	if err != nil {
		if errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EOPNOTSUPP) {
			t.Skipf("Landlock unavailable in test kernel: %v", err)
		}
		t.Fatalf("LandlockGetABIVersion failed: %v", err)
	}
	if abi < requiredLandlockABI {
		t.Skipf("test kernel Landlock ABI v%d < required v%d", abi, requiredLandlockABI)
	}

	tmp := t.TempDir()
	allowed := filepath.Join(tmp, "allowed.log")
	denied := filepath.Join(tmp, "denied.log")
	logLine := "type=LANDLOCK_ACCESS msg=audit(1500.100:1): domain=deadbeef blockers=fs.read_file\n"
	if err := os.WriteFile(allowed, []byte(logLine), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(denied, []byte("secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	cmd := exec.Command(os.Args[0], "-test.run=^"+regexp.QuoteMeta(t.Name())+"$")
	cmd.Env = append(os.Environ(),
		helperEnv+"=1",
		"AUDIT_ALERTS_ALLOWED_FILE="+allowed,
		"AUDIT_ALERTS_DENIED_FILE="+denied,
		"AUDIT_ALERTS_TCP_ADDR="+ln.Addr().String(),
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("landlock helper failed: %v\n%s", err, out)
	}
}
