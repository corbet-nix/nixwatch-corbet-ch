# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/textfiles.nix
#
# Eval-time tests for modules/textfiles.nix (`nixwatch.textfiles`):
#   1. Disabled by default: `active == false`, none of the 6 services, 3 timers, or 1 path unit defined.
#   2. `readDirectory = true`: `active == true`, still no units defined.
#   3. All 6 writers enabled: all 6 services, 3 timers, and 1 path unit exist with exact unit names,
#      hardening flags, schedules, and `deviceClasses` flattened into deterministic `CLASS=PREFIX` args
#      in the `o11y-fra-traffic-textfile` wrapper.
#   4. Custom directory outside `/var/lib/` uses `ReadWritePaths` instead of `StateDirectory`, and
#      defensive `nixbackup.textfileDir` wiring works when the sibling option exists.
#   5. System-manager compatibility: evaluating `modules/textfiles.nix` on a minimal config without
#      `config.boot.zfs` or `config.services.k3s` succeeds with `readDirectory = true` and falls back
#      to `pkgs.zfs`.
#   6. Negative assertions: enabling any writer without `script`, or `juicefsStaging.enable = true`
#      without `root`, fails evaluation.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  textfilesModule,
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

  stubZpool = pkgs.writeText "stub-zpool.sh" "#!/bin/sh\n";
  stubOomd = pkgs.writeText "stub-oomd.sh" "#!/bin/sh\n";
  stubUnitOom = pkgs.writeText "stub-unit-oom.sh" "#!/bin/sh\n";
  stubFraTraffic = pkgs.writeText "stub-fra-traffic.sh" "#!/bin/sh\n";
  stubJuicefsStaging = pkgs.writeText "stub-juicefs-staging.sh" "#!/bin/sh\n";
  stubK3sCerts = pkgs.writeText "stub-k3s-certs.sh" "#!/bin/sh\n";

  evalTextfiles =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        textfilesModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalTextfiles extraConfig).system.build.toplevel.drvPath true))
    .success;

  # Pure-eval spy for `pkgs.writeShellApplication` so wrapper script text and runtime inputs can
  # be checked across all architectures without building derivations.
  spyPkgs = pkgs // {
    writeShellApplication =
      {
        name,
        text,
        runtimeInputs ? [ ],
        ...
      }:
      {
        type = "derivation";
        meta.mainProgram = name;
        outPath = "SPY:${name}|${text}";
        __spy = {
          inherit name text runtimeInputs;
        };
      };
  };

  systemManagerStub = {
    options = {
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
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
        paths = lib.mkOption {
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
        textfilesModule
        extraConfig
      ];
    }).config;

  check = name: ok: detail: { inherit name ok detail; };

  expectedServices = [
    "o11y-zpool-textfile"
    "o11y-fra-traffic-textfile"
    "o11y-oomd-textfile"
    "o11y-unit-oom-textfile"
    "o11y-juicefs-staging-textfile"
    "o11y-k3s-certs-textfile"
  ];
  expectedTimers = [
    "o11y-zpool-textfile"
    "o11y-fra-traffic-textfile"
    "o11y-juicefs-staging-textfile"
  ];
  expectedPaths = [
    "o11y-k3s-certs-textfile"
  ];

  noWriterUnits =
    cfg:
    lib.all (u: !(cfg.systemd.services ? ${u})) expectedServices
    && lib.all (u: !(cfg.systemd.timers ? ${u})) expectedTimers
    && lib.all (u: !(cfg.systemd.paths ? ${u})) expectedPaths;

  # 1. Disabled by default
  disabledCfg = evalTextfiles { };

  # 2. readDirectory = true
  readDirCfg = evalTextfiles {
    nixwatch.textfiles.readDirectory = true;
  };

  # 3. All 6 writers enabled
  allEnabledModule = {
    nixwatch.textfiles = {
      zpool = {
        enable = true;
        script = stubZpool;
        package = pkgs.hello;
      };
      oomdKills = {
        enable = true;
        script = stubOomd;
      };
      unitOomKills = {
        enable = true;
        script = stubUnitOom;
      };
      fraTraffic = {
        enable = true;
        script = stubFraTraffic;
        deviceClasses = {
          backbone = [
            "wg0"
            "wg1"
          ];
        };
      };
      juicefsStaging = {
        enable = true;
        script = stubJuicefsStaging;
        root = "/var/cache/juicefs";
      };
      k3sCerts = {
        enable = true;
        script = stubK3sCerts;
      };
    };
  };

  allCfg = evalTextfiles allEnabledModule;
  allSmCfg = evalSystemManager allEnabledModule;

  # 4. Custom directory outside /var/lib/ and defensive nixbackup wiring
  customDirCfg = evalTextfiles {
    options.nixbackup.textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "";
    };
    config.nixwatch.textfiles = {
      directory = "/run/custom-textfile";
      zpool = {
        enable = true;
        script = stubZpool;
        package = pkgs.hello;
      };
    };
  };

  # 5. System-manager minimal config with readDirectory = true
  smReadDirCfg = evalSystemManager {
    nixwatch.textfiles.readDirectory = true;
  };

  oneMinTimer = {
    OnBootSec = "1min";
    OnUnitActiveSec = "1min";
    AccuracySec = "5s";
  };
in
[
  # --- 1. Disabled by default ---------------------------------------------------
  (check "textfiles/disabled-by-default" (
    disabledCfg.nixwatch.textfiles.active == false && noWriterUnits disabledCfg
  ) "disabled module must have active == false and define none of the 6 services, timers, or paths")

  # --- 2. readDirectory = true --------------------------------------------------
  (check "textfiles/read-directory-only" (
    readDirCfg.nixwatch.textfiles.active == true && noWriterUnits readDirCfg
  ) "readDirectory = true must set active == true without defining any writer units")

  # --- 3. All 6 writers enabled -------------------------------------------------
  (check "textfiles/all-enabled-builds-cleanly" (
    !(buildFails allEnabledModule) && allCfg.nixwatch.textfiles.active == true
  ) "enabling all 6 writers with scripts and root must pass assertions and evaluate toplevel")

  (check "textfiles/all-enabled-units-exist" (
    lib.all (u: allCfg.systemd.services ? ${u}) expectedServices
    && lib.all (u: allCfg.systemd.timers ? ${u}) expectedTimers
    && lib.all (u: allCfg.systemd.paths ? ${u}) expectedPaths
  ) "all 6 services, 3 timers, and 1 path unit must exist with exact unit names")

  (check "textfiles/zpool-unit-and-timer" (
    let
      svc = allCfg.systemd.services.o11y-zpool-textfile.serviceConfig;
      tmr = allCfg.systemd.timers.o11y-zpool-textfile;
    in
    svc.Type == "oneshot"
    && svc.StateDirectory == "node-exporter-textfile"
    && svc.StateDirectoryMode == "0755"
    && tmr.wantedBy == [ "timers.target" ]
    && tmr.timerConfig == oneMinTimer
  ) "o11y-zpool-textfile service and timer must preserve Type, StateDirectory, and schedule")

  (check "textfiles/fra-traffic-unit-hardening-and-timer"
    (
      let
        svc = allCfg.systemd.services.o11y-fra-traffic-textfile.serviceConfig;
        tmr = allCfg.systemd.timers.o11y-fra-traffic-textfile;
      in
      svc.Type == "oneshot"
      && svc.StateDirectory == "node-exporter-textfile"
      && svc.StateDirectoryMode == "0755"
      && svc.ProtectSystem == "strict"
      && svc.ReadWritePaths == [ "/var/lib/node-exporter-textfile" ]
      && svc.ProtectHome == true
      && svc.PrivateTmp == true
      && svc.NoNewPrivileges == true
      && svc.CapabilityBoundingSet == [ "CAP_NET_ADMIN" ]
      && svc.RestrictAddressFamilies == [ "AF_NETLINK" ]
      && tmr.wantedBy == [ "timers.target" ]
      && tmr.timerConfig == oneMinTimer
    )
    "o11y-fra-traffic-textfile must preserve hardening, CAP_NET_ADMIN, AF_NETLINK, and timer schedule"
  )

  (check "textfiles/oomd-and-unit-oom-services"
    (
      let
        oomd = allCfg.systemd.services.o11y-oomd-textfile;
        unitOom = allCfg.systemd.services.o11y-unit-oom-textfile;
      in
      oomd.wantedBy == [ "multi-user.target" ]
      && oomd.serviceConfig.StateDirectory == "node-exporter-textfile"
      && oomd.serviceConfig.StateDirectoryMode == "0755"
      && oomd.serviceConfig.Restart == "always"
      && oomd.serviceConfig.RestartSec == "10s"
      && unitOom.wantedBy == [ "multi-user.target" ]
      && unitOom.serviceConfig.StateDirectory == "node-exporter-textfile"
      && unitOom.serviceConfig.StateDirectoryMode == "0755"
      && unitOom.serviceConfig.Restart == "always"
      && unitOom.serviceConfig.RestartSec == "10s"
    )
    "o11y-oomd-textfile and o11y-unit-oom-textfile must preserve wantedBy, StateDirectory, and Restart settings"
  )

  (check "textfiles/juicefs-staging-unit-and-timer" (
    let
      svc = allCfg.systemd.services.o11y-juicefs-staging-textfile.serviceConfig;
      tmr = allCfg.systemd.timers.o11y-juicefs-staging-textfile;
    in
    svc.Type == "oneshot"
    && svc.StateDirectory == "node-exporter-textfile"
    && svc.StateDirectoryMode == "0755"
    && svc.ProtectSystem == "strict"
    && svc.ProtectHome == true
    && svc.PrivateTmp == true
    && svc.NoNewPrivileges == true
    && tmr.wantedBy == [ "timers.target" ]
    && tmr.timerConfig == oneMinTimer
  ) "o11y-juicefs-staging-textfile must preserve hardening and timer schedule")

  (check "textfiles/k3s-certs-unit-and-path" (
    let
      svc = allCfg.systemd.services.o11y-k3s-certs-textfile.serviceConfig;
      pth = allCfg.systemd.paths.o11y-k3s-certs-textfile;
    in
    svc.Type == "oneshot"
    && svc.StateDirectory == "node-exporter-textfile"
    && svc.StateDirectoryMode == "0755"
    && svc.ProtectSystem == "strict"
    && svc.ReadWritePaths == [ "/var/lib/node-exporter-textfile" ]
    && svc.ProtectHome == true
    && svc.PrivateTmp == true
    && svc.PrivateNetwork == true
    && svc.NoNewPrivileges == true
    && pth.wantedBy == [ "paths.target" ]
    &&
      pth.pathConfig == {
        PathChanged = "/var/lib/rancher/k3s/server/tls";
        Unit = "o11y-k3s-certs-textfile.service";
        TriggerLimitIntervalSec = "1min";
        TriggerLimitBurst = 3;
      }
  ) "o11y-k3s-certs-textfile must preserve PrivateNetwork hardening and pathConfig trigger limits")

  (check "textfiles/wrapper-cli-arguments-and-device-classes"
    (
      let
        has =
          needle: haystack:
          lib.hasInfix (builtins.unsafeDiscardStringContext needle) (
            builtins.unsafeDiscardStringContext haystack
          );
        zpoolExec = allSmCfg.systemd.services.o11y-zpool-textfile.serviceConfig.ExecStart;
        oomdExec = allSmCfg.systemd.services.o11y-oomd-textfile.serviceConfig.ExecStart;
        unitOomExec = allSmCfg.systemd.services.o11y-unit-oom-textfile.serviceConfig.ExecStart;
        fraExec = allSmCfg.systemd.services.o11y-fra-traffic-textfile.serviceConfig.ExecStart;
        jfsExec = allSmCfg.systemd.services.o11y-juicefs-staging-textfile.serviceConfig.ExecStart;
        k3sExec = allSmCfg.systemd.services.o11y-k3s-certs-textfile.serviceConfig.ExecStart;
      in
      has "exec ${pkgs.runtimeShell} ${stubZpool} ${lib.escapeShellArg "/var/lib/node-exporter-textfile/zpool.prom"}" zpoolExec
      && has "exec ${pkgs.runtimeShell} ${stubOomd} ${lib.escapeShellArg "/var/lib/node-exporter-textfile/oomd.prom"}" oomdExec
      && has "exec ${pkgs.runtimeShell} ${stubUnitOom} ${lib.escapeShellArg "/var/lib/node-exporter-textfile/unit-oom.prom"}" unitOomExec
      && has "exec ${pkgs.runtimeShell} ${stubFraTraffic} ${
        lib.escapeShellArgs [
          "/var/lib/node-exporter-textfile/fra-traffic.prom"
          "net_fra_traffic"
          "backbone=wg0"
          "backbone=wg1"
        ]
      }" fraExec
      && has "exec ${pkgs.runtimeShell} ${stubJuicefsStaging} ${
        lib.escapeShellArgs [
          "/var/lib/node-exporter-textfile/juicefs-staging.prom"
          "/var/cache/juicefs"
        ]
      }" jfsExec
      && has "exec ${pkgs.runtimeShell} ${stubK3sCerts} ${
        lib.escapeShellArgs [
          "/var/lib/rancher/k3s/server/tls"
          "/var/lib/node-exporter-textfile"
        ]
      }" k3sExec
    )
    "each wrapper must invoke runtimeShell with its script and exact CLI arguments including backbone=wg0 and backbone=wg1"
  )

  # --- 4. Custom directory and nixbackup defensive wiring -----------------------
  (check "textfiles/non-var-lib-directory-and-nixbackup-wiring"
    (
      let
        svc = customDirCfg.systemd.services.o11y-zpool-textfile.serviceConfig;
      in
      !(svc ? StateDirectory)
      && svc.ReadWritePaths == [ "/run/custom-textfile" ]
      && customDirCfg.nixbackup.textfileDir == "/run/custom-textfile"
    )
    "non-/var/lib/ directory must use ReadWritePaths instead of StateDirectory and wire nixbackup.textfileDir"
  )

  # --- 5. System-manager compatibility ------------------------------------------
  (check "textfiles/system-manager-minimal-compatibility"
    (
      smReadDirCfg.nixwatch.textfiles.active == true
      && smReadDirCfg.nixwatch.textfiles.zpool.package == spyPkgs.zfs
      && noWriterUnits smReadDirCfg
    )
    "system-manager minimal config without boot.zfs or services.k3s must evaluate cleanly with readDirectory = true"
  )

  # --- 6. Negative assertions ---------------------------------------------------
  (check "textfiles/zpool-missing-script-fails" (buildFails {
    nixwatch.textfiles.zpool = {
      enable = true;
      package = pkgs.hello;
    };
  }) "zpool.enable = true without script must fail evaluation")

  (check "textfiles/oomd-missing-script-fails" (buildFails {
    nixwatch.textfiles.oomdKills.enable = true;
  }) "oomdKills.enable = true without script must fail evaluation")

  (check "textfiles/unit-oom-missing-script-fails" (buildFails {
    nixwatch.textfiles.unitOomKills.enable = true;
  }) "unitOomKills.enable = true without script must fail evaluation")

  (check "textfiles/fra-traffic-missing-script-fails" (buildFails {
    nixwatch.textfiles.fraTraffic.enable = true;
  }) "fraTraffic.enable = true without script must fail evaluation")

  (check "textfiles/juicefs-missing-script-fails" (buildFails {
    nixwatch.textfiles.juicefsStaging = {
      enable = true;
      root = "/var/cache/juicefs";
    };
  }) "juicefsStaging.enable = true without script must fail evaluation")

  (check "textfiles/juicefs-missing-root-fails" (buildFails {
    nixwatch.textfiles.juicefsStaging = {
      enable = true;
      script = stubJuicefsStaging;
    };
  }) "juicefsStaging.enable = true without root must fail evaluation")

  (check "textfiles/k3s-certs-missing-script-fails" (buildFails {
    nixwatch.textfiles.k3sCerts.enable = true;
  }) "k3sCerts.enable = true without script must fail evaluation")
]
