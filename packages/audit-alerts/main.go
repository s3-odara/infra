package main

import (
	"bufio"
	"cmp"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const (
	incusIDMapMinUID         = 100000
	incusIDMapBase           = 1000000
	incusIDMapSize           = 65536
	daemonAUID               = "4294967295"
	maxDistinctOut           = 20
	terraformProvidersPrefix = "/home/me/infra/tofu/.terraform/providers/"
)

type watchKind uint8

const (
	watchNone watchKind = iota
	watchSyscall
	watchPath
)

// Keys alerted on. Forensic-only audit.nix keys (perm_mod, delete,
// access_denied) are intentionally omitted here.
var watchKeys = map[string]watchKind{
	"proc_inject":            watchSyscall,
	"time_change":            watchSyscall,
	"fileless_exec":          watchSyscall,
	"kernel_exploit_attempt": watchSyscall,
	"packet_sniff":           watchSyscall,
	"container_escape":       watchSyscall,
	"priv_esc":               watchSyscall,
	"namespace_change":       watchSyscall,
	"hostname_change":        watchSyscall,

	"secrets_access": watchPath,
	"audit_tamper":   watchPath,
	"doas_exec":      watchPath,
	"doas_config":    watchPath,
	"identity":       watchPath,
	"persistence":    watchPath,
	"ssh_config":     watchPath,
	"pam_config":     watchPath,
	"sysctl_mod":     watchPath,
	"network_config": watchPath,
}

var suspiciousComms = map[string]bool{
	"bash": true, "dash": true, "zsh": true, "ash": true,
	"nc": true, "ncat": true, "socat": true, "wget": true,
	"ssh": true, "scp": true, "sftp": true,
	"python": true, "python3": true, "perl": true, "ruby": true,
}

var (
	// userborn writes <name>.tmp0 and increments the suffix on collision.
	reUserbornIdentityPath = regexp.MustCompile(`^/etc(/(passwd|shadow|group|subuid|subgid)(\.tmp[0-9]+)?)?$`)
	reAuditHeader          = regexp.MustCompile(`msg=audit\(([0-9]+)\.[0-9]+:([0-9]+)\)`)
	reStorePath            = regexp.MustCompile(`^/nix/store/[0-9a-z]{32}-([^/]+)(?:/(.*))?$`)
	reWrapperExe           = regexp.MustCompile(`^/run/wrappers/wrappers\.[^/]+/(doas|unix_chkpwd|newuidmap|newgidmap)$`)
	reBeamRel              = regexp.MustCompile(`^lib/erlang/erts-[^/]+/bin/beam\.smp$`)
	rePythonRel            = regexp.MustCompile(`^bin/python3(\.[0-9]+)?$`)
)

type storePath struct {
	pkg string
	rel string
}

func parseStorePath(p string) (storePath, bool) {
	m := reStorePath.FindStringSubmatch(p)
	if m == nil {
		return storePath{}, false
	}
	return storePath{pkg: m[1], rel: m[2]}, true
}

func (s storePath) isPkg(name string) bool   { return strings.HasPrefix(s.pkg, name+"-") }
func (s storePath) is(name, rel string) bool { return s.isPkg(name) && s.rel == rel }
func (s storePath) under(name, pref string) bool {
	return s.isPkg(name) && strings.HasPrefix(s.rel, pref)
}
func (s storePath) isExact(pkg, rel string) bool { return s.pkg == pkg && s.rel == rel }

func (s storePath) isBeam() bool {
	return s.isPkg("erlang") && reBeamRel.MatchString(s.rel)
}

func (s storePath) isPython3() bool {
	return (s.isPkg("python") || s.isPkg("python3")) && rePythonRel.MatchString(s.rel)
}

type subject struct {
	uid      int
	hasUID   bool
	isDaemon bool
}

func parseSubject(f fieldMap) subject {
	uidStr := f.get("uid")
	uid, err := strconv.Atoi(uidStr)
	return subject{
		uid:      uid,
		hasUID:   uidStr != "" && err == nil && uid >= 0,
		isDaemon: f.get("auid") == daemonAUID,
	}
}

func (s subject) isRoot() bool  { return s.hasUID && s.uid == 0 }
func (s subject) isGuest() bool { return s.hasUID && s.uid >= incusIDMapMinUID }
func (s subject) isGuestRoot() bool {
	return s.hasUID && s.uid >= incusIDMapBase && (s.uid-incusIDMapBase)%incusIDMapSize == 0
}

type matchState uint8

const (
	stateUnset matchState = iota
	stateMatched
	stateFailed
)

func (s *matchState) observe(ok bool) {
	if !ok {
		*s = stateFailed
	} else if *s == stateUnset {
		*s = stateMatched
	}
}

type fieldVal struct {
	val    string
	quoted bool
}

type fieldMap map[string]fieldVal

func (m fieldMap) get(key string) string {
	return m[key].val
}

// getDecoded decodes unquoted auditd hex-encoded string fields (audit_log_untrustedstring:
// name, comm, exe, profile, a1..a3) when they contain spaces, quotes, or non-ASCII bytes.
func (m fieldMap) getDecoded(key string) string {
	fv, ok := m[key]
	if !ok || fv.quoted || fv.val == "" || fv.val == "(null)" || len(fv.val)%2 != 0 {
		return fv.val
	}
	b, err := hex.DecodeString(fv.val)
	if err != nil {
		return fv.val
	}
	return string(b)
}

type pendingEvent struct {
	entry       string
	matchRule   func(string) bool
	otherSubvol matchState
	ruleOK      matchState
}

type bootCandidate struct {
	pid   string
	match func(fieldMap) bool
}

type landlockAccess struct {
	blockers string
	domain   string
}

type analyzer struct {
	cutoff           int64
	until            int64
	lookback         int64
	counts           map[string]int
	pending          map[string]*pendingEvent
	bootPIDs         map[string]bool
	execBootCand     map[string]bootCandidate
	landlockDomains  map[string]string
	landlockAccesses map[landlockAccess]int
}

func newAnalyzer(cutoff, until, lookback int64) *analyzer {
	return &analyzer{
		cutoff:           cutoff,
		until:            until,
		lookback:         lookback,
		counts:           map[string]int{},
		pending:          map[string]*pendingEvent{},
		bootPIDs:         map[string]bool{},
		execBootCand:     map[string]bootCandidate{},
		landlockDomains:  map[string]string{},
		landlockAccesses: map[landlockAccess]int{},
	}
}

func parseAuditHeader(line string) (ts int64, eventID string, ok bool) {
	m := reAuditHeader.FindStringSubmatch(line)
	if m == nil {
		return 0, "", false
	}
	sec, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil {
		return 0, "", false
	}
	return sec, m[1] + ":" + m[2], true
}

func isFieldSep(b byte) bool {
	return b == ' ' || b == '\x1d' || b == '\t'
}

// Hand-scanned instead of regexp to avoid per-line submatch allocations and to
// preserve quote state for safely decoding unquoted hex-encoded values.
func parseFields(line string) fieldMap {
	fields := make(fieldMap, 24)
	for i := 0; i < len(line); {
		for i < len(line) && isFieldSep(line[i]) {
			i++
		}
		start := i
		for i < len(line) && line[i] != '=' && !isFieldSep(line[i]) {
			i++
		}
		if i >= len(line) || line[i] != '=' {
			for i < len(line) && !isFieldSep(line[i]) {
				i++
			}
			continue
		}
		key := line[start:i]
		i++
		var fv fieldVal
		if i < len(line) && line[i] == '"' {
			fv.quoted = true
			i++
			vstart := i
			for i < len(line) && line[i] != '"' {
				i++
			}
			fv.val = line[vstart:i]
			if i < len(line) {
				i++
			}
		} else {
			vstart := i
			for i < len(line) && !isFieldSep(line[i]) && line[i] != '\r' && line[i] != '\n' {
				i++
			}
			fv.val = line[vstart:i]
		}
		if _, exists := fields[key]; !exists {
			fields[key] = fv
		}
	}
	return fields
}

func hasDotDot(p string) bool {
	return slices.Contains(strings.Split(p, "/"), "..")
}

func isOtherSubvolPath(p string) bool {
	return !hasDotDot(p) && (strings.HasPrefix(p, "/nix/") ||
		strings.HasPrefix(p, "/var/lib/incus/") ||
		strings.HasPrefix(p, "/var/lib/incus-storage/"))
}

func isBootPath(p string) bool {
	return !hasDotDot(p) && (p == "/boot" || strings.HasPrefix(p, "/boot/"))
}

func orQ(s string) string {
	if s == "" {
		return "?"
	}
	return s
}

func syscallEntry(kind string, f fieldMap) string {
	return fmt.Sprintf("%s syscall=%s comm=%s exe=%s",
		kind, orQ(f.get("SYSCALL")), orQ(f.getDecoded("comm")), orQ(f.getDecoded("exe")))
}

func isExpectedAVC(op, profile string) bool {
	// Unprivileged Incus container systemd units probe restricted mounts under
	// their container AppArmor profile during startup and oneshot sandboxing.
	return op == "mount" && strings.HasPrefix(profile, "incus-") && strings.HasSuffix(profile, "_</var/lib/incus>")
}

func isExpectedContainerEscape(sys string, f fieldMap, sub subject, sp storePath) bool {
	if sp.under("systemd", "lib/systemd/") {
		return true
	}
	if sys == "chroot" && sp.is("openssh", "libexec/sshd-auth") {
		return true
	}
	if !sub.isDaemon {
		return false
	}
	if sp.is("nix", "bin/nix") || sp.is("sops-install-secrets", "bin/sops-install-secrets") {
		return true
	}
	if sp.is("incus", "bin/incusd") {
		return !sub.isGuest() || (sub.isGuestRoot() && f.get("subj") == "unconfined")
	}
	if !sub.isGuest() {
		return sp.is("util-linux", "bin/mount") ||
			sp.is("util-linux", "bin/umount")
	}
	return sp.is("systemd", "bin/systemd-machine-id-setup") ||
		(sys == "umount2" && sub.isGuestRoot() && sp.is("util-linux", "bin/umount"))
}

func isExpected(key string, kind watchKind, f fieldMap, sub subject, sp storePath, inStore bool) bool {
	if kind == watchPath {
		// Unprivileged Incus guests have an isolated mount namespace, so path-watch
		// hits from uid >= 100000 are Btrfs cross-subvolume inode collisions.
		return sub.isGuest()
	}
	if !inStore {
		return false
	}

	sys := f.get("SYSCALL")
	switch key {
	case "fileless_exec":
		return sys != "execveat" && (sp.isPkg("systemd") && sp.rel != "" ||
			sp.is("dbus-broker", "bin/dbus-broker") ||
			sp.is("dbus-broker", "bin/dbus-broker-launch") ||
			(sub.isDaemon && (sp.is("incus", "bin/incusd") || (sub.isGuest() && sp.isBeam()))))
	case "kernel_exploit_attempt":
		return sys == "bpf" && f.get("success") == "no" &&
			(sp.is("systemd", "lib/systemd/systemd") || (sub.isDaemon && sp.is("incus", "bin/incusd")))
	case "packet_sniff":
		return sub.isDaemon && (sp.is("systemd", "lib/systemd/systemd-networkd") ||
			(sub.isGuest() && sp.is("dhcpcd", "bin/dhcpcd")))
	case "container_escape":
		return isExpectedContainerEscape(sys, f, sub, sp)
	case "priv_esc":
		// Suppress redundant setres*id from doas so each elevation alerts once on setuid.
		return sp.is("openssh", "libexec/sshd-session") ||
			sp.is("systemd", "lib/systemd/systemd-executor") ||
			((sys == "setresuid" || sys == "setresgid") && sp.is("doas", "bin/doas"))
	case "namespace_change":
		return sp.is("systemd", "lib/systemd/systemd-executor") ||
			(sub.isDaemon && sub.isGuest() && (sp.is("nix", "bin/nix") ||
				sp.is("systemd", "bin/systemd-machine-id-setup") ||
				(sys == "setns" && sp.is("systemd", "lib/systemd/systemd"))))
	case "hostname_change":
		return sys == "sethostname" && sub.isDaemon && sub.isGuest() &&
			(sp.is("incus", "bin/incusd") || sp.is("systemd", "lib/systemd/systemd"))
	}
	return false
}

func (a *analyzer) expectedPathRule(key string, f fieldMap, sub subject, sp storePath, inStore bool) func(string) bool {
	if !sub.isDaemon || !sub.isRoot() {
		return nil
	}
	sys := f.get("SYSCALL")
	if key == "secrets_access" && inStore {
		// Host boot/activation decrypts /var/lib/sops-nix/key.txt via sops-install-secrets.
		if sys == "openat" && sp.is("sops-install-secrets", "bin/sops-install-secrets") {
			return func(p string) bool { return p == "/var/lib/sops-nix/key.txt" }
		}
		// InaccessiblePaths=/etc/nixos-secrets stats and opens the bind-mounted
		// host directory itself inside mount-rootfs to overmount it.
		if (sys == "newfstatat" || sys == "openat") && sp.is("systemd", "lib/systemd/systemd-executor") {
			return func(p string) bool { return p == "/run/systemd/mount-rootfs/etc/nixos-secrets" }
		}
	}
	if key == "identity" && inStore && sp.is("userborn", "bin/userborn") {
		return reUserbornIdentityPath.MatchString
	}
	if key == "persistence" && a.bootPIDs[f.get("pid")] {
		return isBootPath
	}
	return nil
}

func (a *analyzer) checkExec(f fieldMap, sub subject, exe string) {
	if f.get("success") != "yes" {
		return
	}

	// Fail closed if exe is missing on a successful execve.
	if !strings.HasPrefix(exe, "/nix/store/") {
		if reWrapperExe.MatchString(exe) {
			return
		}
		if !sub.isDaemon && !sub.isGuest() && strings.HasPrefix(exe, terraformProvidersPrefix) {
			return
		}
		a.counts[syscallEntry("untrusted_exec", f)]++
		return
	}

	// Match comm rather than exe so NixOS shebang wrappers (whose comm is the
	// script basename) do not trigger. sh (eturnal/Erlang startup) and curl
	// (tuwunel) are excluded to avoid routine service noise.
	if sub.hasUID {
		isNonrootService := (sub.isGuest() && !sub.isGuestRoot()) || (!sub.isGuest() && sub.uid > 0 && sub.isDaemon)
		if isNonrootService && suspiciousComms[f.getDecoded("comm")] {
			a.counts[syscallEntry("suspicious_exec", f)]++
		}
	}
}

func matchGrubExecve(f fieldMap) bool {
	if f.get("argc") != "4" {
		return false
	}
	a1, ok1 := parseStorePath(f.getDecoded("a1"))
	a2, ok2 := parseStorePath(f.getDecoded("a2"))
	a3, ok3 := parseStorePath(f.getDecoded("a3"))
	return ok1 && ok2 && ok3 &&
		a1.isExact("install-grub.pl", "") &&
		a2.isExact("grub-config.xml", "") &&
		a3.isPkg("nixos-system") && a3.rel == ""
}

func matchSystemdBootExecve(f fieldMap) bool {
	if f.get("argc") != "4" || f.getDecoded("a1") != "-B" {
		return false
	}
	a2, ok2 := parseStorePath(f.getDecoded("a2"))
	a3, ok3 := parseStorePath(f.getDecoded("a3"))
	return ok2 && ok3 &&
		a2.isExact("systemd-boot", "bin/systemd-boot") &&
		a3.isPkg("nixos-system") && a3.rel == ""
}

func (a *analyzer) processLine(line string) {
	// Filter record type before parsing the audit header so high-volume
	// PROCTITLE/CWD/EOE lines are skipped with a cheap prefix check.
	var recType string
	switch {
	case strings.HasPrefix(line, "type=SYSCALL "):
		recType = "SYSCALL"
	case strings.HasPrefix(line, "type=PATH "):
		recType = "PATH"
	case strings.HasPrefix(line, "type=EXECVE "):
		recType = "EXECVE"
	case strings.HasPrefix(line, "type=AVC "):
		recType = "AVC"
	case strings.HasPrefix(line, "type=SECCOMP "):
		recType = "SECCOMP"
	// auditd versions predating Landlock audit support emit numeric AUDIT_LANDLOCK_{ACCESS,DOMAIN}.
	case strings.HasPrefix(line, "type=LANDLOCK_ACCESS "), strings.HasPrefix(line, "type=UNKNOWN[1423] "):
		recType = "LANDLOCK_ACCESS"
	case strings.HasPrefix(line, "type=LANDLOCK_DOMAIN "), strings.HasPrefix(line, "type=UNKNOWN[1424] "):
		recType = "LANDLOCK_DOMAIN"
	default:
		return
	}

	ts, eventID, ok := parseAuditHeader(line)
	if !ok || (a.until > 0 && ts >= a.until) {
		return
	}
	if recType == "LANDLOCK_DOMAIN" {
		f := parseFields(line)
		if f.get("status") == "allocated" {
			if domain := f.get("domain"); domain != "" {
				exe := f.getDecoded("exe")
				comm := f.getDecoded("comm")
				if comm != "" || exe != "" {
					a.landlockDomains[domain] = fmt.Sprintf("comm=%s exe=%s", orQ(comm), orQ(exe))
				}
			}
		}
		return
	}
	if ts < a.cutoff-a.lookback {
		return
	}
	inWindow := ts >= a.cutoff

	switch recType {
	case "EXECVE":
		cand, ok := a.execBootCand[eventID]
		if !ok {
			return
		}
		delete(a.execBootCand, eventID)
		if cand.match(parseFields(line)) {
			a.bootPIDs[cand.pid] = true
		}
	case "SECCOMP":
		if inWindow {
			a.counts[syscallEntry("SECCOMP", parseFields(line))]++
		}
	case "LANDLOCK_ACCESS":
		if inWindow {
			f := parseFields(line)
			// Defer domain->subject resolution to finalize(): the kernel emits
			// LANDLOCK_DOMAIN lazily right after the first LANDLOCK_ACCESS.
			a.landlockAccesses[landlockAccess{
				blockers: f.get("blockers"),
				domain:   f.get("domain"),
			}]++
		}
	case "AVC":
		if !inWindow {
			return
		}
		f := parseFields(line)
		if f.get("apparmor") == "DENIED" {
			op, prof := f.get("operation"), f.getDecoded("profile")
			if !isExpectedAVC(op, prof) {
				a.counts[fmt.Sprintf("APPARMOR_DENIED op=%s comm=%s profile=%s",
					orQ(op), orQ(f.getDecoded("comm")), orQ(prof))]++
			}
		}
	case "SYSCALL":
		f := parseFields(line)
		key := f.get("key")
		sub := parseSubject(f)
		exe := f.getDecoded("exe")
		sp, inStore := parseStorePath(exe)

		if key == "exec" {
			if f.get("success") == "yes" {
				if pid := f.get("pid"); pid != "" {
					delete(a.bootPIDs, pid)
					if sub.isDaemon && sub.isRoot() && inStore {
						switch {
						case sp.is("perl", "bin/perl"):
							a.execBootCand[eventID] = bootCandidate{pid: pid, match: matchGrubExecve}
						case sp.isPython3():
							a.execBootCand[eventID] = bootCandidate{pid: pid, match: matchSystemdBootExecve}
						}
					}
				}
			}
			if inWindow {
				a.checkExec(f, sub, exe)
			}
			return
		}

		kind := watchKeys[key]
		if !inWindow || kind == watchNone || isExpected(key, kind, f, sub, sp, inStore) {
			return
		}
		if kind == watchPath {
			a.pending[eventID] = &pendingEvent{
				entry:     syscallEntry(key, f),
				matchRule: a.expectedPathRule(key, f, sub, sp, inStore),
			}
		} else {
			a.counts[syscallEntry(key, f)]++
		}
	case "PATH":
		// Btrfs path watches match by (superblock, inode) and collide across
		// subvolumes. Suppress only when every PATH stays within non-root subvolumes
		// so symlinks or ".." traversal on the host root cannot bypass detection.
		ev, ok := a.pending[eventID]
		if !ok {
			return
		}
		p := parseFields(line).getDecoded("name")
		if p != "" && p != "(null)" {
			ev.otherSubvol.observe(isOtherSubvolPath(p))
			if ev.matchRule != nil {
				ev.ruleOK.observe(ev.matchRule(p))
			}
		}
	}
}

func (a *analyzer) scanReader(r io.Reader) error {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		a.processLine(sc.Text())
	}
	return sc.Err()
}

func (a *analyzer) finalize() map[string]int {
	for _, ev := range a.pending {
		if ev.otherSubvol != stateMatched && ev.ruleOK != stateMatched {
			a.counts[ev.entry]++
		}
	}
	for ev, n := range a.landlockAccesses {
		subject := a.landlockDomains[ev.domain]
		if subject == "" {
			subject = "domain=" + orQ(ev.domain)
		}
		a.counts[fmt.Sprintf("LANDLOCK_DENIED blockers=%s %s", orQ(ev.blockers), subject)] += n
	}
	return a.counts
}

func formatCounts(w io.Writer, counts map[string]int) {
	type kv struct {
		entry string
		n     int
	}
	items := make([]kv, 0, len(counts))
	for e, n := range counts {
		items = append(items, kv{entry: e, n: n})
	}
	slices.SortFunc(items, func(a, b kv) int {
		return cmp.Or(cmp.Compare(b.n, a.n), cmp.Compare(a.entry, b.entry))
	})

	for i, it := range items {
		if i >= maxDistinctOut {
			fmt.Fprintf(w, "... and %d more distinct event(s)\n", len(items)-maxDistinctOut)
			break
		}
		fmt.Fprintf(w, "%dx %s\n", it.n, it.entry)
	}
}

func run(cutoff, until, lookback int64, files []string, out io.Writer) error {
	var opened []*os.File
	defer func() {
		for _, f := range opened {
			f.Close()
		}
	}()
	for _, path := range files {
		fh, err := os.Open(path)
		if err != nil {
			return err
		}
		opened = append(opened, fh)
	}

	if err := confineLandlockDenyAll(); err != nil {
		return fmt.Errorf("landlock: %w", err)
	}

	a := newAnalyzer(cutoff, until, lookback)
	if len(opened) == 0 {
		if err := a.scanReader(os.Stdin); err != nil {
			return err
		}
	} else {
		for i, fh := range opened {
			if err := a.scanReader(fh); err != nil {
				return fmt.Errorf("%s: %w", files[i], err)
			}
		}
	}

	formatCounts(out, a.finalize())
	return nil
}

func main() {
	cutoff := flag.Int64("cutoff", 0, "window start epoch (inclusive)")
	until := flag.Int64("until", 0, "window end epoch (exclusive; 0 disables upper bound)")
	lookback := flag.Int64("lookback", 60, "boot installer exec lookback seconds before cutoff")
	flag.Parse()

	if *lookback < 0 {
		fmt.Fprintln(os.Stderr, "audit-alerts: --lookback must be non-negative")
		os.Exit(2)
	}

	if err := run(*cutoff, *until, *lookback, flag.Args(), os.Stdout); err != nil {
		fmt.Fprintf(os.Stderr, "audit-alerts: %v\n", err)
		os.Exit(1)
	}
}
