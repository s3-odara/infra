//go:build linux

package main

import (
	"encoding/binary"
	"fmt"
	"syscall"
	"unsafe"
)

const (
	// Linux Landlock syscall numbers (common across architectures).
	sysLandlockCreateRuleset = 444
	sysLandlockAddRule       = 445
	sysLandlockRestrictSelf  = 446

	// prctl(2) option to prevent gaining privileges (include/uapi/linux/prctl.h).
	prSetNoNewPrivs = 38

	// Landlock flags and rule types (include/uapi/linux/landlock.h).
	landlockCreateRulesetVersion = 1 << 0
	landlockRulePathBeneath      = 1

	// Filesystem access rights: ABI v1 covers bits 0..12 (execute, write/read
	// file, read dir, remove, make_*).
	landlockAccessFSReadFile    uint64 = 1 << 2
	landlockAccessFSReadDir     uint64 = 1 << 3
	landlockAccessFSV1Mask      uint64 = (1 << 13) - 1
	landlockAccessFSRefer       uint64 = 1 << 13 // ABI v2
	landlockAccessFSTruncate    uint64 = 1 << 14 // ABI v3
	landlockAccessFSIoctlDev    uint64 = 1 << 15 // ABI v5
	landlockAccessFSResolveUnix uint64 = 1 << 16 // ABI v9

	// Network access rights (ABI v4 TCP, ABI v10 UDP).
	landlockAccessNetBindTCP        uint64 = 1 << 0
	landlockAccessNetConnectTCP     uint64 = 1 << 1
	landlockAccessNetBindUDP        uint64 = 1 << 2
	landlockAccessNetConnectSendUDP uint64 = 1 << 3

	// Scope flags (ABI v6).
	landlockScopeAbstractUnixSocket uint64 = 1 << 0
	landlockScopeSignal             uint64 = 1 << 1

	landlockAllowedReadOnlyDir = landlockAccessFSReadFile | landlockAccessFSReadDir
)

type landlockRulesetAttr struct {
	HandledAccessFS  uint64
	HandledAccessNet uint64
	Scoped           uint64
}

func landlockAttrForABI(abi int) landlockRulesetAttr {
	attr := landlockRulesetAttr{
		HandledAccessFS: landlockAccessFSV1Mask,
	}
	if abi >= 2 {
		attr.HandledAccessFS |= landlockAccessFSRefer
	}
	if abi >= 3 {
		attr.HandledAccessFS |= landlockAccessFSTruncate
	}
	if abi >= 4 {
		attr.HandledAccessNet = landlockAccessNetBindTCP | landlockAccessNetConnectTCP
	}
	if abi >= 5 {
		attr.HandledAccessFS |= landlockAccessFSIoctlDev
	}
	if abi >= 6 {
		attr.Scoped = landlockScopeAbstractUnixSocket | landlockScopeSignal
	}
	if abi >= 9 {
		attr.HandledAccessFS |= landlockAccessFSResolveUnix
	}
	if abi >= 10 {
		attr.HandledAccessNet |= landlockAccessNetBindUDP | landlockAccessNetConnectSendUDP
	}
	return attr
}

func encodePathBeneathRule(allowedAccess uint64, parentFD int) [12]byte {
	// struct landlock_path_beneath_attr is __attribute__((packed)):
	//   __u64 allowed_access;
	//   __s32 parent_fd;
	var buf [12]byte
	binary.NativeEndian.PutUint64(buf[0:8], allowedAccess)
	binary.NativeEndian.PutUint32(buf[8:12], uint32(int32(parentFD)))
	return buf
}

func landlockABIVersion() (int, error) {
	v, _, errno := syscall.Syscall(
		sysLandlockCreateRuleset,
		0,
		0,
		landlockCreateRulesetVersion,
	)
	if errno != 0 {
		return 0, errno
	}
	return int(v), nil
}

// confineLandlockFDs restricts all threads of the current process so they can
// only read files and directories beneath the already-opened directory FDs,
// while denying writes, execs, networking, and cross-domain IPC/signals as
// supported by the kernel ABI.
func confineLandlockFDs(readOnlyDirFDs []int) error {
	abi, err := landlockABIVersion()
	if err != nil {
		return fmt.Errorf("query landlock ABI: %w", err)
	}

	attr := landlockAttrForABI(abi)
	rulesetFD, _, errno := syscall.Syscall(
		sysLandlockCreateRuleset,
		uintptr(unsafe.Pointer(&attr)),
		unsafe.Sizeof(attr),
		0,
	)
	if errno != 0 {
		return fmt.Errorf("create landlock ruleset (abi=%d): %w", abi, errno)
	}
	defer syscall.Close(int(rulesetFD))

	for _, dirFD := range readOnlyDirFDs {
		rule := encodePathBeneathRule(landlockAllowedReadOnlyDir, dirFD)
		if _, _, addErr := syscall.Syscall6(
			sysLandlockAddRule,
			rulesetFD,
			landlockRulePathBeneath,
			uintptr(unsafe.Pointer(&rule[0])),
			0,
			0,
			0,
		); addErr != 0 {
			return fmt.Errorf("add landlock rule for fd %d: %w", dirFD, addErr)
		}
	}

	if _, _, errno := syscall.AllThreadsSyscall6(
		syscall.SYS_PRCTL,
		prSetNoNewPrivs,
		1,
		0,
		0,
		0,
		0,
	); errno != 0 {
		return fmt.Errorf("set PR_SET_NO_NEW_PRIVS: %w", errno)
	}

	if _, _, errno := syscall.AllThreadsSyscall(
		sysLandlockRestrictSelf,
		rulesetFD,
		0,
		0,
	); errno != 0 {
		return fmt.Errorf("landlock_restrict_self: %w", errno)
	}

	return nil
}
