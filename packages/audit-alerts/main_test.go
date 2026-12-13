package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"maps"
	"strings"
	"testing"
)

const (
	testStoreHash = "0123456789abcdefghijklmnopqrstuv"
	testPerlExe   = "/nix/store/" + testStoreHash + "-perl-5.42.3/bin/perl"
	testPythonExe = "/nix/store/" + testStoreHash + "-python3-3.14.10/bin/python3.14"
	testSopsExe   = "/nix/store/" + testStoreHash + "-sops-install-secrets-0.0.1/bin/sops-install-secrets"
	testExecExe   = "/nix/store/" + testStoreHash + "-systemd-262.2/lib/systemd/systemd-executor"
	testIncusdExe = "/nix/store/" + testStoreHash + "-incus-7.7.0/bin/incusd"
	testBashExe   = "/nix/store/" + testStoreHash + "-bash-5.3/bin/bash"
	testGrubPl    = "/nix/store/" + testStoreHash + "-install-grub.pl"
	testGrubXML   = "/nix/store/" + testStoreHash + "-grub-config.xml"
	testSDBoot    = "/nix/store/" + testStoreHash + "-systemd-boot/bin/systemd-boot"
	testNixosSys  = "/nix/store/" + testStoreHash + "-nixos-system-aracha-ovh-27.05"
)

func assertAlerts(t *testing.T, cutoff, until, lookback int64, lines []string, want map[string]int) {
	t.Helper()
	a := newAnalyzer(cutoff, until, lookback)
	if err := a.scanReader(strings.NewReader(strings.Join(lines, "\n") + "\n")); err != nil {
		t.Fatalf("scanReader: %v", err)
	}
	got := a.finalize()
	if want == nil {
		want = map[string]int{}
	}
	if !maps.Equal(got, want) {
		t.Fatalf("alerts mismatch\n got: %v\nwant: %v", got, want)
	}
}

func TestSopsInstallSecretsPathRule(t *testing.T) {
	const openAlert = "secrets_access syscall=openat comm=sops-install-se exe=" + testSopsExe
	const statAlert = "secrets_access syscall=newfstatat comm=sops-install-se exe=" + testSopsExe

	cases := []struct {
		name  string
		lines []string
		want  map[string]int
	}{
		{
			name: "daemon root opening key.txt is suppressed",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:1): success=yes pid=10 auid=4294967295 uid=0 comm="sops-install-se" exe="` + testSopsExe + `" subj=unconfined key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:1): item=0 name="/var/lib/sops-nix/key.txt"`,
			},
		},
		{
			name: "accessing /etc/nixos-secrets alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:2): success=yes pid=10 auid=4294967295 uid=0 comm="sops-install-se" exe="` + testSopsExe + `" subj=unconfined key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:2): item=0 name="/etc/nixos-secrets/other"`,
			},
			want: map[string]int{openAlert: 1},
		},
		{
			name: "non-daemon login session alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:3): success=yes pid=10 auid=1000 uid=0 comm="sops-install-se" exe="` + testSopsExe + `" subj=unconfined key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:3): item=0 name="/var/lib/sops-nix/key.txt"`,
			},
			want: map[string]int{openAlert: 1},
		},
		{
			name: "unexpected syscall alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:4): success=yes pid=10 auid=4294967295 uid=0 comm="sops-install-se" exe="` + testSopsExe + `" subj=unconfined key="secrets_access"` + "\x1d" + `SYSCALL=newfstatat`,
				`type=PATH msg=audit(1500.100:4): item=0 name="/var/lib/sops-nix/key.txt"`,
			},
			want: map[string]int{statAlert: 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, tc.lines, tc.want)
		})
	}
}

func TestSystemdExecutorInaccessiblePaths(t *testing.T) {
	const openAlert = "secrets_access syscall=openat comm=(ct-monitor) exe=" + testExecExe

	cases := []struct {
		name  string
		lines []string
		want  map[string]int
	}{
		{
			name: "newfstatat and openat on exact mount-rootfs dir are suppressed",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:10): success=yes pid=20 auid=4294967295 uid=0 comm="(ct-monitor)" exe="` + testExecExe + `" key="secrets_access"` + "\x1d" + `SYSCALL=newfstatat`,
				`type=PATH msg=audit(1500.100:10): item=0 name="/run/systemd/mount-rootfs/etc/nixos-secrets"`,
				`type=SYSCALL msg=audit(1500.101:11): success=yes pid=20 auid=4294967295 uid=0 comm="(ct-monitor)" exe="` + testExecExe + `" key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.101:11): item=0 name="/run/systemd/mount-rootfs/etc/nixos-secrets"`,
			},
		},
		{
			name: "child path inside mount-rootfs/etc/nixos-secrets alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:12): success=yes pid=20 auid=4294967295 uid=0 comm="(ct-monitor)" exe="` + testExecExe + `" key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:12): item=0 name="/run/systemd/mount-rootfs/etc/nixos-secrets/secret"`,
			},
			want: map[string]int{openAlert: 1},
		},
		{
			name: "missing PATH fails closed and alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:13): success=yes pid=20 auid=4294967295 uid=0 comm="(ct-monitor)" exe="` + testExecExe + `" key="secrets_access"` + "\x1d" + `SYSCALL=openat`,
			},
			want: map[string]int{openAlert: 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, tc.lines, tc.want)
		})
	}
}

func TestBootInstaller(t *testing.T) {
	const perlOpen = "persistence syscall=openat comm=perl exe=" + testPerlExe
	const perlRename = "persistence syscall=rename comm=perl exe=" + testPerlExe
	const bashOpen = "persistence syscall=openat comm=bash exe=" + testBashExe
	evilHex := hex.EncodeToString([]byte("/boot/../etc/systemd/system/evil.service"))

	cases := []struct {
		name  string
		lines []string
		want  map[string]int
	}{
		{
			name: "GRUB exec at exact lookback boundary suppresses /boot rename",
			lines: []string{
				`type=SYSCALL msg=audit(940.100:100): success=yes pid=500 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=EXECVE msg=audit(940.100:100): argc=4 a0="` + testPerlExe + `" a1="` + testGrubPl + `" a2="` + testGrubXML + `" a3="` + testNixosSys + `"`,
				`type=SYSCALL msg=audit(1005.200:101): success=yes pid=500 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="persistence"` + "\x1d" + `SYSCALL=rename`,
				`type=PATH msg=audit(1005.200:101): item=0 name="/boot/grub/grub.cfg.tmp"`,
				`type=PATH msg=audit(1005.200:101): item=1 name="/boot/grub/grub.cfg"`,
			},
		},
		{
			name: "GRUB exec just before lookback boundary is ignored and alerts",
			lines: []string{
				`type=SYSCALL msg=audit(939.999:102): success=yes pid=501 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=EXECVE msg=audit(939.999:102): argc=4 a0="` + testPerlExe + `" a1="` + testGrubPl + `" a2="` + testGrubXML + `" a3="` + testNixosSys + `"`,
				`type=SYSCALL msg=audit(1005.200:103): success=yes pid=501 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="persistence"` + "\x1d" + `SYSCALL=rename`,
				`type=PATH msg=audit(1005.200:103): item=0 name="/boot/grub/grub.cfg"`,
			},
			want: map[string]int{perlRename: 1},
		},
		{
			name: "systemd-boot with python3 -B (argc=4) suppresses /boot write",
			lines: []string{
				`type=SYSCALL msg=audit(1010.100:110): success=yes pid=600 auid=4294967295 uid=0 comm="systemd-boot" exe="` + testPythonExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=EXECVE msg=audit(1010.100:110): argc=4 a0="` + testPythonExe + `" a1="-B" a2="` + testSDBoot + `" a3="` + testNixosSys + `"`,
				`type=SYSCALL msg=audit(1010.200:111): success=yes pid=600 auid=4294967295 uid=0 comm="systemd-boot" exe="` + testPythonExe + `" key="persistence"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1010.200:111): item=0 name="/boot/loader/entries/nixos-generation-1.conf"`,
			},
		},
		{
			name: "hex-encoded dotdot traversal out of /boot alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1010.100:120): success=yes pid=601 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=EXECVE msg=audit(1010.100:120): argc=4 a0="` + testPerlExe + `" a1="` + testGrubPl + `" a2="` + testGrubXML + `" a3="` + testNixosSys + `"`,
				`type=SYSCALL msg=audit(1010.200:121): success=yes pid=601 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="persistence"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1010.200:121): item=0 name=` + evilHex,
			},
			want: map[string]int{perlOpen: 1},
		},
		{
			name: "PID re-exec clears boot installer status and alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1010.100:130): success=yes pid=602 auid=4294967295 uid=0 comm="perl" exe="` + testPerlExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=EXECVE msg=audit(1010.100:130): argc=4 a0="` + testPerlExe + `" a1="` + testGrubPl + `" a2="` + testGrubXML + `" a3="` + testNixosSys + `"`,
				`type=SYSCALL msg=audit(1011.100:131): success=yes pid=602 auid=4294967295 uid=0 comm="bash" exe="` + testBashExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
				`type=SYSCALL msg=audit(1012.200:132): success=yes pid=602 auid=4294967295 uid=0 comm="bash" exe="` + testBashExe + `" key="persistence"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1012.200:132): item=0 name="/boot/grub/grub.cfg"`,
			},
			want: map[string]int{bashOpen: 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, tc.lines, tc.want)
		})
	}
}

func TestOtherSubvolSuppression(t *testing.T) {
	const idAlert = "identity syscall=openat comm=bash exe=" + testBashExe

	cases := []struct {
		name  string
		lines []string
		want  map[string]int
	}{
		{
			name: "all PATHs under non-root subvolumes are suppressed",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:150): success=yes pid=30 auid=4294967295 uid=0 comm="bash" exe="` + testBashExe + `" key="identity"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:150): item=0 name="/nix/store/abc/etc/passwd"`,
				`type=PATH msg=audit(1500.100:150): item=1 name="/var/lib/incus-storage/containers/c1/rootfs/etc/passwd"`,
			},
		},
		{
			name: "mixing a host root PATH with a subvolume PATH alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:151): success=yes pid=30 auid=4294967295 uid=0 comm="bash" exe="` + testBashExe + `" key="identity"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:151): item=0 name="/nix/store/abc/etc/passwd"`,
				`type=PATH msg=audit(1500.100:151): item=1 name="/etc/shadow"`,
			},
			want: map[string]int{idAlert: 1},
		},
		{
			name: "dotdot traversal under /nix alerts",
			lines: []string{
				`type=SYSCALL msg=audit(1500.100:152): success=yes pid=30 auid=4294967295 uid=0 comm="bash" exe="` + testBashExe + `" key="identity"` + "\x1d" + `SYSCALL=openat`,
				`type=PATH msg=audit(1500.100:152): item=0 name="/nix/../etc/shadow"`,
			},
			want: map[string]int{idAlert: 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, tc.lines, tc.want)
		})
	}
}

func TestIncusdContainerEscape(t *testing.T) {
	const mountAlert = "container_escape syscall=mount comm=incusd exe=" + testIncusdExe

	cases := []struct {
		name string
		line string
		want map[string]int
	}{
		{
			name: "host root is suppressed",
			line: `type=SYSCALL msg=audit(1500.100:200): success=yes auid=4294967295 uid=0 comm="incusd" exe="` + testIncusdExe + `" subj=unconfined key="container_escape"` + "\x1d" + `SYSCALL=mount`,
		},
		{
			name: "unconfined guest root is suppressed",
			line: `type=SYSCALL msg=audit(1500.101:201): success=yes auid=4294967295 uid=1196608 comm="incusd" exe="` + testIncusdExe + `" subj=unconfined key="container_escape"` + "\x1d" + `SYSCALL=mount`,
		},
		{
			name: "confined guest root alerts",
			line: `type=SYSCALL msg=audit(1500.102:202): success=yes auid=4294967295 uid=1196608 comm="incusd" exe="` + testIncusdExe + `" subj="incus-nginx_</var/lib/incus>" key="container_escape"` + "\x1d" + `SYSCALL=mount`,
			want: map[string]int{mountAlert: 1},
		},
		{
			name: "unconfined non-root guest UID alerts",
			line: `type=SYSCALL msg=audit(1500.103:203): success=yes auid=4294967295 uid=1196609 comm="incusd" exe="` + testIncusdExe + `" subj=unconfined key="container_escape"` + "\x1d" + `SYSCALL=mount`,
			want: map[string]int{mountAlert: 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, []string{tc.line}, tc.want)
		})
	}
}

func TestExecChecks(t *testing.T) {
	cases := []struct {
		name string
		line string
		want map[string]int
	}{
		{
			name: "missing exe fails closed as untrusted_exec",
			line: `type=SYSCALL msg=audit(1500.100:300): success=yes auid=4294967295 uid=0 comm="x" key="exec"` + "\x1d" + `SYSCALL=execve`,
			want: map[string]int{"untrusted_exec syscall=execve comm=x exe=?": 1},
		},
		{
			name: "NixOS wrapper doas is allowed",
			line: `type=SYSCALL msg=audit(1500.100:301): success=yes auid=1000 uid=1000 comm="doas" exe="/run/wrappers/wrappers.abc123/doas" key="exec"` + "\x1d" + `SYSCALL=execve`,
		},
		{
			name: "tofu provider is allowed for logged-in host user",
			line: `type=SYSCALL msg=audit(1500.100:302): success=yes auid=1000 uid=1000 comm="terraform-provi" exe="/home/me/infra/tofu/.terraform/providers/p" key="exec"` + "\x1d" + `SYSCALL=execve`,
		},
		{
			name: "tofu provider alerts when run as daemon",
			line: `type=SYSCALL msg=audit(1500.100:303): success=yes auid=4294967295 uid=0 comm="terraform-provi" exe="/home/me/infra/tofu/.terraform/providers/p" key="exec"` + "\x1d" + `SYSCALL=execve`,
			want: map[string]int{"untrusted_exec syscall=execve comm=terraform-provi exe=/home/me/infra/tofu/.terraform/providers/p": 1},
		},
		{
			name: "non-root guest running bash alerts as suspicious_exec",
			line: `type=SYSCALL msg=audit(1500.100:304): success=yes auid=4294967295 uid=1065537 comm="bash" exe="` + testBashExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
			want: map[string]int{"suspicious_exec syscall=execve comm=bash exe=" + testBashExe: 1},
		},
		{
			name: "guest root running bash is not flagged as suspicious_exec",
			line: `type=SYSCALL msg=audit(1500.100:305): success=yes auid=4294967295 uid=1065536 comm="bash" exe="` + testBashExe + `" key="exec"` + "\x1d" + `SYSCALL=execve`,
		},
		{
			name: "hex-encoded untrusted exe and comm are decoded in alert output",
			line: `type=SYSCALL msg=audit(1500.100:306): success=yes auid=4294967295 uid=0 comm=` + hex.EncodeToString([]byte("evil 1")) + ` exe=` + hex.EncodeToString([]byte("/tmp/evil 1")) + ` key="exec"` + "\x1d" + `SYSCALL=execve`,
			want: map[string]int{"untrusted_exec syscall=execve comm=evil 1 exe=/tmp/evil 1": 1},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, []string{tc.line}, tc.want)
		})
	}
}

func TestAVCAndWindowBounds(t *testing.T) {
	cases := []struct {
		name string
		line string
		want map[string]int
	}{
		{
			name: "pre-cutoff SECCOMP inside lookback does not alert",
			line: `type=SECCOMP msg=audit(980.100:400): comm="evil" exe="/tmp/evil"` + "\x1d" + `SYSCALL=ptrace`,
		},
		{
			name: "SECCOMP at exact cutoff alerts",
			line: `type=SECCOMP msg=audit(1000.000:401): comm="evil" exe="/tmp/evil"` + "\x1d" + `SYSCALL=ptrace`,
			want: map[string]int{"SECCOMP syscall=ptrace comm=evil exe=/tmp/evil": 1},
		},
		{
			name: "SECCOMP at exact until is excluded",
			line: `type=SECCOMP msg=audit(2000.000:402): comm="evil" exe="/tmp/evil"` + "\x1d" + `SYSCALL=ptrace`,
		},
		{
			name: "container mount AVC is suppressed",
			line: `type=AVC msg=audit(1500.100:403): apparmor="DENIED" operation="mount" profile="incus-nginx_</var/lib/incus>" comm="(systemd)"`,
		},
		{
			name: "container non-mount AVC alerts",
			line: `type=AVC msg=audit(1500.100:404): apparmor="DENIED" operation="open" profile="incus-nginx_</var/lib/incus>" comm="nginx"`,
			want: map[string]int{"APPARMOR_DENIED op=open comm=nginx profile=incus-nginx_</var/lib/incus>": 1},
		},
		{
			name: "hex-encoded container mount AVC profile is decoded and suppressed",
			line: `type=AVC msg=audit(1500.100:405): apparmor="DENIED" operation="mount" profile=` + hex.EncodeToString([]byte("incus-my ct_</var/lib/incus>")) + ` comm="(systemd)"`,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertAlerts(t, 1000, 2000, 60, []string{tc.line}, tc.want)
		})
	}
}

func TestFormatCounts(t *testing.T) {
	t.Run("sorts descending by count then ascending by entry and caps at 20", func(t *testing.T) {
		counts := map[string]int{"tie-b": 1, "tie-a": 1}
		for i := 2; i <= 21; i++ {
			counts[fmt.Sprintf("ev-%02d", i)] = i
		}
		var buf bytes.Buffer
		formatCounts(&buf, counts)
		lines := strings.Split(strings.TrimSuffix(buf.String(), "\n"), "\n")
		if len(lines) != 21 {
			t.Fatalf("expected 21 lines (20 + summary), got %d", len(lines))
		}
		if lines[0] != "21x ev-21" {
			t.Fatalf("unexpected first line: %q", lines[0])
		}
		if lines[19] != "2x ev-02" {
			t.Fatalf("unexpected 20th line: %q", lines[19])
		}
		if lines[20] != "... and 2 more distinct event(s)" {
			t.Fatalf("unexpected summary line: %q", lines[20])
		}
	})

	t.Run("breaks ties deterministically", func(t *testing.T) {
		var buf bytes.Buffer
		formatCounts(&buf, map[string]int{"b": 1, "a": 1})
		if got, want := buf.String(), "1x a\n1x b\n"; got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	})
}

func FuzzProcessLineAndPathUnder(f *testing.F) {
	f.Add(`type=SYSCALL msg=audit(1500.100:1): success=yes uid=0 auid=4294967295 key="persistence"` + "\x1d" + `SYSCALL=openat`)
	f.Add(`type=PATH msg=audit(1500.100:1): item=0 name=2F626F6F742F2E2E2F657463`)
	f.Add("/boot/../etc/shadow")
	f.Add("/nix/store/foo/..")

	f.Fuzz(func(t *testing.T, s string) {
		a := newAnalyzer(0, 0, 60)
		a.processLine(s)
		_ = a.finalize()

		for _, seg := range strings.Split(s, "/") {
			if seg == ".." {
				if isBootPath(s) || isOtherSubvolPath(s) {
					t.Fatalf("path helper accepted dotdot path %q", s)
				}
				break
			}
		}
	})
}
