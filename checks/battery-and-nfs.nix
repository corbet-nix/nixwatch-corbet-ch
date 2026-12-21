# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/battery-and-nfs.nix
#
# Eval-time tests for modules/battery-log.nix (`nixwatch.batteryLog`) and
# modules/nfs-latency.nix (`nixwatch.nfsLatency`):
#   1. Disabled by default: no battery-log or nfs-latency services or
#      timers, no battery-log package, and no udev rules file.
#   2. batteryLog enabled: the exact unit contract (ConditionACPower,
#      wantedBy, ExecStart, LogsDirectory, no ProtectProc/PrivatePIDs),
#      the exact udev start/stop rules (via services.udev.packages on
#      NixOS, via environment.etc on system-manager), the battery-log
#      command on environment.systemPackages, and custom
#      udevRuleName/systemctlPath. Checked on both evals.
#   3. nfsLatency enabled: oneshot type, preserved runtime directory,
#      timer schedule, default omission of the threshold environment,
#      and custom thresholds populating it. Checked on both evals too.
#   4. Negative assertions: enabling either module without `script`
#      fails forcing system.build.toplevel.drvPath.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  batteryLogModule,
  nfsLatencyModule,
}:

let
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  stubBattery = pkgs.writeText "stub-battery-log.py" "# stub\n";
  stubNfs = pkgs.writeText "stub-nfs-latency-report.py" "# stub\n";

  evalWith =
    modules: extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = modules ++ [
        extraConfig
        bareStubs
      ];
    }).config;

  buildFailsWith =
    modules: extraConfig:
    !(builtins.tryEval (builtins.seq (evalWith modules extraConfig).system.build.toplevel.drvPath true))
    .success;

  check = name: ok: detail: { inherit name ok detail; };

  stripCtx = builtins.unsafeDiscardStringContext;

  has = needle: haystack: lib.hasInfix (stripCtx needle) (stripCtx haystack);

  # Pure-eval spy pkgs for the system-manager stub: writeShellScriptBin is
  # recorded as text so the battery-log wrapper can be asserted without
  # building a derivation.
  spyPkgs = pkgs // {
    writeShellScriptBin = name: text: {
      type = "derivation";
      meta.mainProgram = name;
      outPath = "SPYBIN:${name}|${text}";
      __spyText = text;
    };
  };

  systemManagerStub = {
    options = {
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
      };
      environment = {
        systemPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
        };
        etc = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
      };
      systemd = {
        services = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        timers = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
      };
    };
  };

  evalSystemManager =
    extraConfig:
    (lib.evalModules {
      specialArgs = {
        pkgs = spyPkgs;
      };
      modules = [
        systemManagerStub
        batteryLogModule
        nfsLatencyModule
        extraConfig
      ];
    }).config;

  # --- Disabled by default --------------------------------------------------
  disabledCfg = evalWith [
    batteryLogModule
    nfsLatencyModule
  ] { };

  # --- Enabled ----------------------------------------------------------------
  batteryModule = {
    nixwatch.batteryLog = {
      enable = true;
      script = stubBattery;
    };
  };
  batteryCfg = evalWith [ batteryLogModule ] batteryModule;
  batterySmCfg = evalSystemManager batteryModule;

  batteryCustomModule = {
    nixwatch.batteryLog = {
      enable = true;
      script = stubBattery;
      systemctlPath = "${pkgs.systemd}/bin/systemctl";
      udevRuleName = "90-custom-battery-log.rules";
    };
  };
  batteryCustomCfg = evalWith [ batteryLogModule ] batteryCustomModule;

  nfsModule = {
    nixwatch.nfsLatency = {
      enable = true;
      script = stubNfs;
    };
  };
  nfsCfg = evalWith [ nfsLatencyModule ] nfsModule;
  nfsSmCfg = evalSystemManager nfsModule;

  nfsCustomModule = {
    nixwatch.nfsLatency = {
      enable = true;
      script = stubNfs;
      onBootSec = "3min";
      onUnitActiveSec = "2min";
      accuracySec = "10s";
      slowMs = 400;
      minOps = 7;
      stallMs = 2000;
    };
  };
  nfsCustomCfg = evalWith [ nfsLatencyModule ] nfsCustomModule;
  nfsCustomSmCfg = evalSystemManager nfsCustomModule;

  # On NixOS the rule lives in a services.udev.packages entry, not in
  # environment.etc (NixOS owns etc."udev/rules.d" as a store source).
  # Our entry is the writeTextDir package carrying the rule text; find it
  # by the managed-by header and read its `text`/`destination` attrs.
  findRulePkg =
    pkgsList:
    lib.findFirst (p: p ? text && has "nixwatch.batteryLog" p.text && p ? destination) null pkgsList;

  batteryRulePkg = findRulePkg batteryCfg.services.udev.packages;
  batteryRules = if batteryRulePkg != null then batteryRulePkg.text else "";
  batteryCustomRulePkg = findRulePkg batteryCustomCfg.services.udev.packages;
  batteryCustomRulesFile = if batteryCustomRulePkg != null then batteryCustomRulePkg.text else "";

  batteryUnitOk = svc: {
    inherit svc;
    ok =
      svc.description == "Log battery discharge sessions (runs only on battery; started by udev)"
      && svc.wantedBy == [ "multi-user.target" ]
      && svc.unitConfig.ConditionACPower == "false"
      && svc.unitConfig.StartLimitIntervalSec == 600
      && svc.unitConfig.StartLimitBurst == 5
      && svc.serviceConfig.Type == "simple"
      && has " run" svc.serviceConfig.ExecStart
      && has "${stubBattery}" svc.serviceConfig.ExecStart
      && svc.serviceConfig.Restart == "on-failure"
      && svc.serviceConfig.RestartSec == 30
      && svc.serviceConfig.TimeoutStopSec == 20
      && svc.serviceConfig.LogsDirectory == "battery-log"
      && svc.serviceConfig.LogsDirectoryMode == "0755"
      && svc.serviceConfig.Nice == 10
      && svc.serviceConfig.IOSchedulingClass == "idle"
      && svc.serviceConfig.NoNewPrivileges == true
      && svc.serviceConfig.ProtectSystem == "strict"
      && svc.serviceConfig.ProtectHome == true
      && svc.serviceConfig.PrivateTmp == true
      && svc.serviceConfig.LockPersonality == true
      && !(svc.serviceConfig ? ProtectProc)
      && !(svc.serviceConfig ? PrivatePIDs);
  };

  nfsUnitOk = svc: {
    inherit svc;
    ok =
      svc.description == "Log the last minute of NFS client latency"
      && svc.serviceConfig.Type == "oneshot"
      && svc.serviceConfig.RuntimeDirectory == "nfs-latency"
      && svc.serviceConfig.RuntimeDirectoryPreserve == "yes"
      && has "${stubNfs}" svc.serviceConfig.ExecStart;
  };
in
[
  # --- 1. Disabled by default -------------------------------------------------
  (check "battery-and-nfs/disabled-by-default"
    (
      !(disabledCfg.systemd.services ? battery-log)
      && !(disabledCfg.systemd.services ? nfs-latency)
      && !(disabledCfg.systemd.timers ? nfs-latency)
      && !(disabledCfg.environment.etc ? "udev/rules.d/90-battery-log.rules")
      && !(lib.any (
        p: (p.meta.mainProgram or (lib.getName p)) == "battery-log"
      ) disabledCfg.environment.systemPackages)
    )
    "both modules disabled by default must define no services, timers, udev rules, or battery-log package"
  )

  # --- 2. batteryLog enabled --------------------------------------------------
  (check "battery-and-nfs/battery-log-unit"
    (
      !(buildFailsWith [ batteryLogModule ] batteryModule)
      && (batteryUnitOk batteryCfg.systemd.services.battery-log).ok
    )
    "battery-log must preserve ConditionACPower=false, wantedBy, ExecStart with run, LogsDirectory, hardening, and no private /proc"
  )

  (check "battery-and-nfs/battery-log-udev-rules"
    (
      batteryRulePkg != null
      && batteryRulePkg.destination == "/etc/udev/rules.d/90-battery-log.rules"
      && !(batteryCfg.environment.etc ? "udev/rules.d/90-battery-log.rules")
      && has ''ACTION=="change", SUBSYSTEM=="power_supply", ENV{POWER_SUPPLY_TYPE}=="Mains", ENV{POWER_SUPPLY_ONLINE}=="0", RUN+="${batteryCfg.systemd.package}/bin/systemctl --no-block start battery-log.service"'' batteryRules
      && has ''ACTION=="change", SUBSYSTEM=="power_supply", ENV{POWER_SUPPLY_TYPE}=="Mains", ENV{POWER_SUPPLY_ONLINE}=="1", RUN+="${batteryCfg.systemd.package}/bin/systemctl --no-block stop battery-log.service"'' batteryRules
      && has "# Managed by nixwatch.batteryLog -- do not edit by hand." batteryRules
      && batteryCfg.nixwatch.batteryLog.systemctlPath == "${batteryCfg.systemd.package}/bin/systemctl"
    )
    "on NixOS the udev rule must come via services.udev.packages with the systemd systemctl path, never via environment.etc; it must start the unit when mains goes offline and stop it when mains returns, with --no-block"
  )

  (check "battery-and-nfs/battery-log-package-on-path" (lib.any (p: lib.getName p == "battery-log")
    batteryCfg.environment.systemPackages
  ) "the battery-log command must be in environment.systemPackages when enabled")

  (check "battery-and-nfs/battery-log-custom-udev-and-systemctl"
    (
      batteryCustomRulePkg != null
      && batteryCustomRulePkg.destination == "/etc/udev/rules.d/90-custom-battery-log.rules"
      && has ''RUN+="${pkgs.systemd}/bin/systemctl --no-block start battery-log.service"'' batteryCustomRulesFile
      && has ''RUN+="${pkgs.systemd}/bin/systemctl --no-block stop battery-log.service"'' batteryCustomRulesFile
      && !(batteryCustomCfg.environment.etc ? "udev/rules.d/90-battery-log.rules")
      && !(batteryCustomCfg.environment.etc ? "udev/rules.d/90-custom-battery-log.rules")
    )
    "custom udevRuleName and systemctlPath must reach the udev rule package and its RUN lines, with no environment.etc entry"
  )

  (check "battery-and-nfs/battery-log-system-manager" (
    let
      svc = batterySmCfg.systemd.services.battery-log;
      cli = lib.findFirst (
        p: (p.meta.mainProgram or "") == "battery-log"
      ) null batterySmCfg.environment.systemPackages;
      rules = batterySmCfg.environment.etc."udev/rules.d/90-battery-log.rules".text;
    in
    (batteryUnitOk svc).ok
    && cli != null
    && has ''exec ${spyPkgs.python3}/bin/python3 ${stubBattery} "$@"'' cli.__spyText
    && has ''RUN+="/usr/bin/systemctl --no-block start battery-log.service"'' rules
  ) "system-manager eval must define the same battery-log unit, CLI wrapper, and udev rules")

  # --- 3. nfsLatency enabled --------------------------------------------------
  (check "battery-and-nfs/nfs-latency-unit-and-timer" (
    !(buildFailsWith [ nfsLatencyModule ] nfsModule)
    && !(buildFailsWith [ nfsLatencyModule ] nfsCustomModule)
    && (nfsUnitOk nfsCfg.systemd.services.nfs-latency).ok
    && nfsCfg.systemd.timers.nfs-latency.description == "Log NFS client latency every minute"
    && nfsCfg.systemd.timers.nfs-latency.wantedBy == [ "timers.target" ]
    &&
      nfsCfg.systemd.timers.nfs-latency.timerConfig == {
        OnBootSec = "2min";
        OnUnitActiveSec = "1min";
        AccuracySec = "5s";
      }
  ) "nfs-latency must be a oneshot with a preserved runtime directory and a 2min/1min/5s timer")

  (check "battery-and-nfs/nfs-latency-defaults-omit-thresholds" (
    let
      svc = nfsCfg.systemd.services.nfs-latency;
    in
    !(svc.environment ? SLOW_MS)
    && !(svc.environment ? MIN_OPS)
    && !(svc.environment ? STALL_MS)
    && !(svc.serviceConfig ? Environment)
  ) "with defaults, no SLOW_MS, MIN_OPS, or STALL_MS environment must be emitted")

  (check "battery-and-nfs/nfs-latency-custom-thresholds"
    (
      let
        svc = nfsCustomCfg.systemd.services.nfs-latency;
        tmr = nfsCustomCfg.systemd.timers.nfs-latency;
      in
      svc.environment.SLOW_MS == "400"
      && svc.environment.MIN_OPS == "7"
      && svc.environment.STALL_MS == "2000"
      && !(svc.serviceConfig ? Environment)
      &&
        tmr.timerConfig == {
          OnBootSec = "3min";
          OnUnitActiveSec = "2min";
          AccuracySec = "10s";
        }
    )
    "custom thresholds must populate SLOW_MS, MIN_OPS, and STALL_MS via the service environment only (no serviceConfig.Environment duplication), and custom times must reach the timer"
  )

  (check "battery-and-nfs/nfs-latency-system-manager"
    (
      let
        svc = nfsSmCfg.systemd.services.nfs-latency;
        custom = nfsCustomSmCfg.systemd.services.nfs-latency;
        tmr = nfsCustomSmCfg.systemd.timers.nfs-latency;
      in
      (nfsUnitOk svc).ok
      && !(svc.environment ? SLOW_MS)
      && !(svc.serviceConfig ? Environment)
      && custom.environment.SLOW_MS == "400"
      && custom.environment.MIN_OPS == "7"
      && custom.environment.STALL_MS == "2000"
      && !(custom.serviceConfig ? Environment)
      && tmr.wantedBy == [ "timers.target" ]
      && tmr.timerConfig.OnUnitActiveSec == "2min"
    )
    "system-manager eval must define the same nfs-latency unit, thresholds via the service environment (no serviceConfig.Environment duplication), and timer"
  )

  # --- 4. Negative assertions -------------------------------------------------
  (check "battery-and-nfs/battery-log-missing-script-fails" (buildFailsWith [ batteryLogModule ] {
    nixwatch.batteryLog.enable = true;
  }) "batteryLog.enable = true without script must fail forcing system.build.toplevel.drvPath")

  (check "battery-and-nfs/nfs-latency-missing-script-fails" (buildFailsWith [ nfsLatencyModule ] {
    nixwatch.nfsLatency.enable = true;
  }) "nfsLatency.enable = true without script must fail forcing system.build.toplevel.drvPath")
]
