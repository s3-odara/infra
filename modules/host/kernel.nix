{
  config,
  configurationName,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.infra.host.kernel;
  kernelBase = pkgs.linuxPackages_latest.kernel;

  manualKernel = pkgs.linuxManualConfig {
    inherit (kernelBase)
      version
      src
      modDirVersion
      kernelPatches
      ;

    inherit (cfg) configfile;
    features = kernelBase.features;
    stdenv = pkgs.llvmPackages_22.stdenv;
  };

  # linuxManualConfig infers only y/m values from configfile. Declare the
  # explicit n value so NixOS does not construct a loadable-module closure.
  hostKernel = manualKernel.override {
    config = pkgs.lib.filterAttrs (name: _: pkgs.lib.hasPrefix "CONFIG_" name) manualKernel.config // {
      CONFIG_MODULES = "n";
    };
  };

  # Kernel interfaces required by the NixOS/systemd userspace baseline.
  requiredSystemBuiltins = [
    "AUTOFS_FS"
    "CGROUPS"
    "CRYPTO_HMAC"
    "CRYPTO_SHA256"
    "DMIID"
    "EPOLL"
    "FHANDLE"
    "INOTIFY_USER"
    "NET"
    "PROC_FS"
    "SECCOMP"
    "SECCOMP_FILTER"
    "SIGNALFD"
    "SYSFS"
    "TIMERFD"
    "TMPFS_POSIX_ACL"
    "TMPFS_XATTR"
    "UNIX"
    "ZRAM"
    "ZRAM_BACKEND_ZSTD"
  ];

  # Incus containers, nftables networking, and WireGuard.
  requiredWorkloadBuiltins = [
    "AIO"
    "BRIDGE"
    "BRIDGE_NETFILTER"
    "CGROUP_DEVICE"
    "CGROUP_FREEZER"
    "CGROUP_PIDS"
    "CPUSETS"
    "FUSE_FS"
    "INET"
    "IPC_NS"
    "MEMCG"
    "NAMESPACES"
    "NETFILTER"
    "NETFILTER_FAMILY_BRIDGE"
    "NETFILTER_NETLINK"
    "NET_NS"
    "NF_CONNTRACK"
    "NF_CONNTRACK_BRIDGE"
    "NF_CT_NETLINK"
    "NF_NAT"
    "NF_NAT_MASQUERADE"
    "NF_TABLES"
    "NF_TABLES_BRIDGE"
    "NF_TABLES_INET"
    "NF_TABLES_NETDEV"
    "NFT_BRIDGE_META"
    "NFT_CT"
    "NFT_FIB"
    "NFT_FIB_INET"
    "NFT_MASQ"
    "NFT_NAT"
    "PACKET"
    "PID_NS"
    "POSIX_MQUEUE"
    "TIME_NS"
    "USER_NS"
    "UTS_NS"
    "VETH"
    "WIREGUARD"
  ];

  # Intentional compile-time hardening policy.
  requiredSecurityBuiltins = [
    "AUDIT"
    "AUDITSYSCALL"
    "BUG_ON_DATA_CORRUPTION"
    "CFI"
    "DEBUG_WX"
    "DEFAULT_SECURITY_APPARMOR"
    "DEVTMPFS_SAFE"
    "FORTIFY_SOURCE"
    "HARDENED_USERCOPY"
    "HARDENED_USERCOPY_DEFAULT_ON"
    "INIT_ON_ALLOC_DEFAULT_ON"
    "INIT_ON_FREE_DEFAULT_ON"
    "INIT_STACK_ALL_ZERO"
    "KFENCE"
    "KMALLOC_PARTITION_TYPED"
    "LEGACY_VSYSCALL_NONE"
    "LIST_HARDENED"
    "LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY"
    "MSEAL_SYSTEM_MAPPINGS"
    "PAGE_TABLE_CHECK"
    "PAGE_TABLE_CHECK_ENFORCED"
    "PANIC_ON_OOPS"
    "RANDOMIZE_BASE"
    "RANDOMIZE_KSTACK_OFFSET_DEFAULT"
    "RANDOMIZE_MEMORY"
    "RANDSTRUCT_FULL"
    "SECURITY_APPARMOR"
    "SECURITY_DMESG_RESTRICT"
    "SECURITY_LANDLOCK"
    "SECURITY_LOCKDOWN_LSM"
    "SECURITY_LOCKDOWN_LSM_EARLY"
    "SECURITY_YAMA"
    "SHUFFLE_PAGE_ALLOCATOR"
    "SLAB_FREELIST_HARDENED"
    "SLAB_FREELIST_RANDOM"
    "STACKPROTECTOR_STRONG"
    "STATIC_USERMODEHELPER"
    "STRICT_KERNEL_RWX"
    "STRICT_SIGALTSTACK_SIZE"
    "SYN_COOKIES"
    "UBSAN"
    "UBSAN_TRAP"
    "VMAP_STACK"
    "X86_KERNEL_IBT"
    "X86_UMIP"
    "X86_USER_SHADOW_STACK"
    "ZERO_CALL_USED_REGS"
  ];

  # Common x86_64 virtio/Btrfs host platform baseline.
  requiredCommonPlatformBuiltins = [
    "ACPI"
    "BLK_DEV_INITRD"
    "BTRFS_FS"
    "BTRFS_FS_POSIX_ACL"
    "DEVTMPFS"
    "EFI_PARTITION"
    "PCI"
    "SERIAL_8250"
    "SERIAL_8250_CONSOLE"
    "TMPFS"
    "TTY"
    "UNIX98_PTYS"
    "VIRTIO"
    "VIRTIO_BALLOON"
    "VIRTIO_NET"
    "VIRTIO_PCI"
  ]
  ++ lib.optionals (config.infra.host.disko.bootMode == "uefi") [
    "EFI"
    "EFI_STUB"
  ];

  requiredBuiltins =
    requiredCommonPlatformBuiltins
    ++ cfg.requiredPlatformBuiltins
    ++ requiredSystemBuiltins
    ++ requiredWorkloadBuiltins
    ++ requiredSecurityBuiltins
    ++ [
      "IPV6"
      "NF_TABLES_IPV6"
      "NFT_REJECT_IPV6"
    ];

  # Intentionally removed kernel interfaces and dynamic extension mechanisms.
  requiredDisabled = [
    "AF_UNIX_OOB"
    "BINFMT_MISC"
    "BLK_DEV_DM"
    "BLK_DEV_WRITE_MOUNTED"
    "BPF_SYSCALL"
    "CACHESTAT_SYSCALL"
    "CHECKPOINT_RESTORE"
    "COMPAT_32BIT_TIME"
    "CROSS_MEMORY_ATTACH"
    "DEVMEM"
    "DEVKMEM"
    "DM_CRYPT"
    "FTRACE"
    "FUSE_PASSTHROUGH"
    "GPIO_CDEV"
    "HIBERNATION"
    "HUGETLBFS"
    "IA32_EMULATION"
    "IO_URING"
    "KCMP"
    "KEXEC"
    "KEXEC_FILE"
    "KEYS"
    "KPROBES"
    "MD"
    "MODIFY_LDT_SYSCALL"
    "MODULES"
    "MODULE_SIG"
    "NET_CLS_ACT"
    "NET_DEVMEM"
    "PROC_KCORE"
    "PROC_PAGE_MONITOR"
    "SECRETMEM"
    "SGETMASK_SYSCALL"
    "SLAB_MERGE_DEFAULT"
    "SYSCALL_USER_DISPATCH"
    "SYSVIPC"
    "TASKSTATS"
    "USERFAULTFD"
    "X86_X32_ABI"
    "ZSWAP"
  ];

  # Normalize the checked-in config against the same source, patches, compiler,
  # and make flags as the real kernel without compiling the kernel itself.
  generatedKernelConfig = hostKernel.overrideAttrs (_: {
    pname = "${configurationName}-kernel-config";
    outputs = [ "out" ];
    installFlags = [ ];
    # The inherited kernel hook writes under $dev/lib/modules, but this
    # config-only derivation has no dev output ($dev would resolve empty).
    preUnpack = "";

    configurePhase = ''
      runHook preConfigure

      mkdir build
      export buildRoot="$PWD/build"
      cp ${cfg.configfile} "$buildRoot/.config"
      chmod u+w "$buildRoot/.config"
      make "''${makeFlags[@]}" olddefconfig

      runHook postConfigure
    '';

    buildPhase = ''
      runHook preBuild
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      cp "$buildRoot/.config" "$out"
      runHook postInstall
    '';

    postInstall = "";
    preFixup = "";
  });
in
{
  options.infra.host.kernel = {
    configfile = lib.mkOption {
      type = lib.types.path;
      description = "Checked-in kernel .config file for this host.";
    };

    requiredPlatformBuiltins = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Host platform kernel CONFIG_* options required to be built-in (=y).";
    };
  };

  config = {
    boot.kernelPackages = pkgs.linuxPackagesFor hostKernel;
    system.build.kernelConfig = generatedKernelConfig;
    systemd.coredump.enable = lib.mkIf (hostKernel.config.isDisabled "COREDUMP") false;

    assertions =
      map (option: {
        assertion = hostKernel.config.isYes option;
        message = "${configurationName} requires CONFIG_${option}=y";
      }) requiredBuiltins
      ++ map (option: {
        assertion = hostKernel.config.isDisabled option;
        message = "${configurationName} requires CONFIG_${option}=n";
      }) requiredDisabled;
  };
}
