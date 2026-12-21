# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/d9-metrics.nix
#
# Eval-time tests for the four D9 metrics modules (modules/cgroup-cpu-metrics.nix,
# modules/fra-conductor-metrics.nix, modules/train-metrics.nix,
# modules/published-state-metrics.nix):
#   1. Disabled by default: no units defined by any of the four modules.
#   2. Enabled configurations: exact unit names, ordering, hardening flags,
#      schedules, path/timer configs, and wrapper / ExecStart CLI arguments.
#   3. Negative assertions: enabling any module without `script` fails forcing
#      `system.build.toplevel.drvPath`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  cgroupCpuModule,
  conductorModule,
  trainModule,
  publishedStateModule,
}:

let
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    networking.hostName = "testhost";
    system.stateVersion = "25.05";
  };

  stubCgroup = pkgs.writeText "stub-cgroup-cpu-metrics.sh" "#!/bin/sh\n";
  stubConductor = pkgs.writeText "stub-fra-conductor-metrics.sh" "#!/bin/sh\n";
  stubTrain = pkgs.writeText "stub-train-metrics.sh" "#!/bin/sh\n";
  stubPublished = pkgs.writeText "stub-o11y-published-state.py" "# dummy\n";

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

  # Wrapper (writeShellApplication) script text, read from a spy pkgs so the
  # NixOS-level ExecStart (a bare store path) is not what gets asserted on.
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

  evalWriter =
    module: extraConfig:
    (lib.evalModules {
      specialArgs = {
        pkgs = spyPkgs;
      };
      modules = [
        {
          options = {
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [ ];
            };
            networking.hostName = lib.mkOption {
              type = lib.types.str;
              default = "testhost";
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
              tmpfiles.rules = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
              };
            };
          };
        }
        module
        extraConfig
      ];
    }).config;

  # --- Disabled by default ----------------------------------------------------
  disabledCfg = evalWith [
    cgroupCpuModule
    conductorModule
    trainModule
    publishedStateModule
  ] { };

  # --- Enabled ----------------------------------------------------------------
  cgroupModule = {
    nixwatch.cgroupCpuMetrics = {
      enable = true;
      script = stubCgroup;
    };
  };
  cgroupCfg = evalWith [ cgroupCpuModule ] cgroupModule;
  cgroupService = cgroupCfg.systemd.services.cgroup-cpu-metrics;

  cgroupCustomModule = {
    nixwatch.cgroupCpuMetrics = {
      enable = true;
      script = stubCgroup;
      textfileDir = "/run/custom-textfile";
      intervalSeconds = 45;
    };
  };
  cgroupCustomCfg = evalWith [ cgroupCpuModule ] cgroupCustomModule;

  conductorModuleCfg = {
    nixwatch.conductorMetrics = {
      enable = true;
      script = stubConductor;
      host = "conductor-host";
      lastJson = "/var/lib/conductor/last.json";
      roundsDir = "/var/lib/conductor/rounds";
    };
  };
  conductorCfg = evalWith [ conductorModule ] conductorModuleCfg;
  conductorService = conductorCfg.systemd.services.fra-conductor-metrics;
  conductorPath = conductorCfg.systemd.paths.fra-conductor-metrics;

  trainModuleCfg = {
    nixwatch.trainMetrics = {
      enable = true;
      script = stubTrain;
    };
  };
  trainCfg = evalWith [ trainModule ] trainModuleCfg;
  trainService = trainCfg.systemd.services.train-metrics;
  trainPath = trainCfg.systemd.paths.train-metrics;

  publishedModuleCfg = {
    nixwatch.publishedState = {
      enable = true;
      script = stubPublished;
      stableUrl = "https://example.invalid/stable.json";
      gitDir = "/var/lib/example/repo.git";
      trainNodes = [
        "node-a"
        "node-b"
      ];
      supplementaryGroups = [ "gitreaders" ];
    };
  };
  publishedCfg = evalWith [ publishedStateModule ] publishedModuleCfg;
  publishedService = publishedCfg.systemd.services.o11y-published-state;
  publishedTimer = publishedCfg.systemd.timers.o11y-published-state;

  publishedDefaultModuleCfg = {
    nixwatch.publishedState = {
      enable = true;
      script = stubPublished;
      stableUrl = "https://example.invalid/stable.json";
      gitDir = "/var/lib/example/repo.git";
    };
  };
  publishedDefaultCfg = evalWith [ publishedStateModule ] publishedDefaultModuleCfg;

  cgroupWriterCfg = evalWriter cgroupCpuModule cgroupModule;
  conductorWriterCfg = evalWriter conductorModule conductorModuleCfg;
  trainWriterCfg = evalWriter trainModule trainModuleCfg;
in
[
  # --- 1. Disabled by default -------------------------------------------------
  (check "d9-metrics/disabled-by-default" (
    !(disabledCfg.systemd.services ? cgroup-cpu-metrics)
    && !(disabledCfg.systemd.services ? fra-conductor-metrics)
    && !(disabledCfg.systemd.services ? train-metrics)
    && !(disabledCfg.systemd.services ? o11y-published-state)
    && !(disabledCfg.systemd.paths ? fra-conductor-metrics)
    && !(disabledCfg.systemd.paths ? train-metrics)
    && !(disabledCfg.systemd.timers ? o11y-published-state)
  ) "all four modules disabled by default must define none of their services, paths, or timers")

  # --- 2a. cgroupCpuMetrics ---------------------------------------------------
  (check "d9-metrics/cgroup-cpu-unit"
    (
      !(buildFailsWith [ cgroupCpuModule ] cgroupModule)
      &&
        cgroupService.description
        == "CPU time and CPU pressure of the top-level cgroups as textfile metrics"
      && cgroupService.wantedBy == [ "multi-user.target" ]
      && cgroupService.after == [ "systemd-tmpfiles-setup.service" ]
      && cgroupService.serviceConfig.Restart == "always"
      && cgroupService.serviceConfig.RestartSec == 30
      && cgroupService.serviceConfig.ProtectSystem == "strict"
      && cgroupService.serviceConfig.ReadWritePaths == [ "/var/lib/node-exporter-textfile" ]
      && cgroupService.serviceConfig.ProtectHome == true
      && cgroupService.serviceConfig.PrivateTmp == true
      && cgroupService.serviceConfig.NoNewPrivileges == true
      && (builtins.elem "d /var/lib/node-exporter-textfile 0755 root root - -" cgroupCfg.systemd.tmpfiles.rules)
    )
    "cgroup-cpu-metrics must preserve wantedBy, after, Restart, RestartSec 30, hardening, and tmpfiles rule"
  )

  (check "d9-metrics/cgroup-cpu-cli-defaults" (
    let
      exec = stripCtx cgroupWriterCfg.systemd.services.cgroup-cpu-metrics.serviceConfig.ExecStart;
    in
    has "exec ${spyPkgs.runtimeShell} ${stubCgroup} --loop /var/lib/node-exporter-textfile/cgroup-cpu.prom 30" exec
  ) "wrapper must invoke the script with --loop <textfileDir>/cgroup-cpu.prom 30 by default")

  (check "d9-metrics/cgroup-cpu-custom-dir-and-interval" (
    let
      svc = cgroupCustomCfg.systemd.services.cgroup-cpu-metrics;
    in
    svc.serviceConfig.ReadWritePaths == [ "/run/custom-textfile" ]
    && (builtins.elem "d /run/custom-textfile 0755 root root - -" cgroupCustomCfg.systemd.tmpfiles.rules)
  ) "custom textfileDir must reach ReadWritePaths and the tmpfiles rule")

  (check "d9-metrics/cgroup-cpu-custom-interval" (
    let
      exec = stripCtx (evalWriter cgroupCpuModule cgroupCustomModule)
        .systemd.services.cgroup-cpu-metrics.serviceConfig.ExecStart;
    in
    has "--loop /run/custom-textfile/cgroup-cpu.prom 45" exec
  ) "custom intervalSeconds must reach the wrapper --loop invocation")

  # --- 2b. conductorMetrics ---------------------------------------------------
  (check "d9-metrics/conductor-unit-and-path"
    (
      !(buildFailsWith [ conductorModule ] conductorModuleCfg)
      && conductorService.unitConfig.ConditionPathIsDirectory == "/var/lib/node-exporter-textfile"
      && conductorService.unitConfig.StartLimitIntervalSec == 0
      && conductorService.serviceConfig.Type == "oneshot"
      && conductorPath.wantedBy == [ "paths.target" ]
      &&
        conductorPath.pathConfig == {
          PathChanged = [
            "/var/lib/conductor/last.json"
            "/var/lib/conductor/rounds"
          ];
          Unit = "fra-conductor-metrics.service";
        }
    )
    "fra-conductor-metrics must preserve ConditionPathIsDirectory, StartLimitIntervalSec 0, oneshot type, and pathConfig"
  )

  (check "d9-metrics/conductor-cli-arguments" (
    let
      exec = stripCtx conductorWriterCfg.systemd.services.fra-conductor-metrics.serviceConfig.ExecStart;
    in
    has "exec ${spyPkgs.runtimeShell} ${stubConductor} conductor-host /var/lib/conductor/last.json /var/lib/conductor/rounds /var/lib/node-exporter-textfile/fra-conductor.prom" exec
  ) "wrapper must invoke the script with HOST LAST_JSON ROUNDS_DIR OUTPUT_FILE")

  # --- 2c. trainMetrics -------------------------------------------------------
  (check "d9-metrics/train-unit-and-path"
    (
      !(buildFailsWith [ trainModule ] trainModuleCfg)
      && trainService.serviceConfig.Type == "oneshot"
      && trainPath.wantedBy == [ "paths.target" ]
      && trainPath.pathConfig.PathChanged == "/var/lib/nixdeploy/converged-nixos.json"
      && (builtins.elem "d /var/lib/node-exporter-textfile 0755 root root - -" trainCfg.systemd.tmpfiles.rules)
    )
    "train-metrics must preserve oneshot type, path unit on the default record path, and tmpfiles rule"
  )

  (check "d9-metrics/train-cli-arguments"
    (
      let
        exec = stripCtx trainWriterCfg.systemd.services.train-metrics.serviceConfig.ExecStart;
      in
      has "exec ${spyPkgs.runtimeShell} ${stubTrain} testhost nixos /var/lib/nixdeploy/converged-nixos.json /var/lib/node-exporter-textfile/fleet-train.prom" exec
    )
    "wrapper must invoke the script with HOST PLANE RECORD_JSON OUTPUT_FILE using hostName and plane defaults"
  )

  # --- 2d. publishedState -----------------------------------------------------
  (check "d9-metrics/published-state-unit"
    (
      !(buildFailsWith [ publishedStateModule ] publishedModuleCfg)
      && publishedService.wants == [ "network-online.target" ]
      && publishedService.after == [ "network-online.target" ]
      && publishedService.wantedBy == [ ]
      && publishedService.serviceConfig.Type == "oneshot"
      && publishedService.serviceConfig.StateDirectory == "node-exporter-textfile"
      && publishedService.serviceConfig.StateDirectoryMode == "0755"
      && publishedService.serviceConfig.ProtectSystem == "strict"
      && publishedService.serviceConfig.PrivateTmp == true
      && publishedService.serviceConfig.NoNewPrivileges == true
      && publishedService.serviceConfig.TimeoutStartSec == "2min"
      && publishedService.serviceConfig.SupplementaryGroups == [ "gitreaders" ]
    )
    "o11y-published-state must preserve network ordering, no wantedBy, StateDirectory, hardening, TimeoutStartSec, and SupplementaryGroups"
  )

  (check "d9-metrics/published-state-timer" (
    publishedTimer.wantedBy == [ "timers.target" ] && publishedTimer.timerConfig.OnBootSec == "2min"
  ) "o11y-published-state timer must be wanted by timers.target with OnBootSec 2min")

  (check "d9-metrics/published-state-cli-arguments"
    (
      let
        exec = stripCtx publishedService.serviceConfig.ExecStart;
      in
      has "--stable-url https://example.invalid/stable.json" exec
      && has "--git-dir /var/lib/example/repo.git" exec
      && has "--out /var/lib/node-exporter-textfile/published_state.prom" exec
      && has "--git-bin " exec
      && has "--train-node node-a" exec
      && has "--train-node node-b" exec
    )
    "ExecStart must pass --stable-url, --git-dir, --out, --git-bin, and one --train-node flag per train node"
  )

  (check "d9-metrics/published-state-defaults-no-train-nodes" (
    let
      svc = publishedDefaultCfg.systemd.services.o11y-published-state;
      exec = stripCtx svc.serviceConfig.ExecStart;
    in
    !(has "--train-node" exec) && !(svc.serviceConfig ? SupplementaryGroups)
  ) "with defaults, no --train-node flags and no SupplementaryGroups must be emitted")

  # --- 3. Negative assertions -------------------------------------------------
  (check "d9-metrics/cgroup-cpu-missing-script-fails" (buildFailsWith [ cgroupCpuModule ] {
    nixwatch.cgroupCpuMetrics.enable = true;
  }) "cgroupCpuMetrics.enable = true without script must fail forcing system.build.toplevel.drvPath")

  (check "d9-metrics/conductor-missing-script-fails" (buildFailsWith [ conductorModule ] {
    nixwatch.conductorMetrics = {
      enable = true;
      host = "conductor-host";
      lastJson = "/var/lib/conductor/last.json";
      roundsDir = "/var/lib/conductor/rounds";
    };
  }) "conductorMetrics.enable = true without script must fail forcing system.build.toplevel.drvPath")

  (check "d9-metrics/train-missing-script-fails" (buildFailsWith [ trainModule ] {
    nixwatch.trainMetrics.enable = true;
  }) "trainMetrics.enable = true without script must fail forcing system.build.toplevel.drvPath")

  (check "d9-metrics/published-state-missing-script-fails" (buildFailsWith [ publishedStateModule ] {
    nixwatch.publishedState = {
      enable = true;
      stableUrl = "https://example.invalid/stable.json";
      gitDir = "/var/lib/example/repo.git";
    };
  }) "publishedState.enable = true without script must fail forcing system.build.toplevel.drvPath")
]
