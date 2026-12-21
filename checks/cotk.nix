# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/cotk.nix
#
# Eval-time tests for modules/cotk.nix (`nixwatch.cotk`):
#   1. Disabled by default: neither `cotk-check.service` nor its timer exists.
#   2. Enabled with defaults: service and timer exist with expected ExecStart
#      (without `--strict`), hardening fields and timer schedule.
#   3. Enabled with `strict`, custom interval, textfile name and supplementary
#      groups: all custom options are reflected in the unit.
#   4. Negative assertions: missing package, missing inventory file, invalid
#      interval, and invalid textfile name each fail forcing
#      `system.build.toplevel.drvPath`.
#   5. No `StateDirectory` (it clashes with `DynamicUser` on a directory that
#      other modules already create), and a Nix path literal as
#      `inventoryFile` keeps its store context in `ExecStart`/`ReadOnlyPaths`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  cotkModule,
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

  dummyPackage = pkgs.runCommand "cotk-stub" { } "mkdir -p $out/bin; touch $out/bin/cotk";
  dummyInventory = pkgs.writeText "inventory.toml" "schema = 1\n";

  evalCotk =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        cotkModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalCotk extraConfig).system.build.toplevel.drvPath true))
    .success;

  check = name: ok: detail: { inherit name ok detail; };

  stripCtx = builtins.unsafeDiscardStringContext;

  has = needle: haystack: lib.hasInfix (stripCtx needle) (stripCtx haystack);

  # 1. Disabled by default
  disabledCfg = evalCotk { };

  # 2. Enabled with defaults
  defaultModule = {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = dummyInventory;
    };
  };
  defaultCfg = evalCotk defaultModule;
  defaultUnit = defaultCfg.systemd.services.cotk-check;
  defaultTimer = defaultCfg.systemd.timers.cotk-check;
  defaultExec = stripCtx defaultUnit.serviceConfig.ExecStart;

  # 3. Enabled with custom options
  customModule = {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = dummyInventory;
      strict = true;
      interval = "5m";
      textfileName = "keys.prom";
      supplementaryGroups = [ "cotk" ];
    };
  };
  customCfg = evalCotk customModule;
  customUnit = customCfg.systemd.services.cotk-check;
  customTimer = customCfg.systemd.timers.cotk-check;
  customExec = stripCtx customUnit.serviceConfig.ExecStart;

  # 5. A Nix path literal as inventoryFile must keep its store context:
  # `"${cfg.inventoryFile}"` copies the file to the store and carries the
  # context, `(toString cfg.inventoryFile)` silently drops both.
  pathLiteralModule = {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = ../flake.nix;
    };
  };
  pathLiteralUnit = (evalCotk pathLiteralModule).systemd.services.cotk-check;
  pathLiteralExec = pathLiteralUnit.serviceConfig.ExecStart;
  pathLiteralReadOnly = pathLiteralUnit.serviceConfig.ReadOnlyPaths;
in
[
  # --- 1. Disabled by default ---------------------------------------------------
  (check "cotk/disabled-by-default" (
    !(disabledCfg.systemd.services ? cotk-check) && !(disabledCfg.systemd.timers ? cotk-check)
  ) "disabled module must not define systemd.services.cotk-check or systemd.timers.cotk-check")

  # --- 2. Enabled with defaults -------------------------------------------------
  (check "cotk/enabled-defaults-build-cleanly" (!(buildFails defaultModule))
    "enabled module with defaults, package and inventoryFile must pass assertions and evaluate toplevel"
  )

  (check "cotk/enabled-defaults-unit-and-hardening"
    (
      defaultCfg.systemd.services ? cotk-check
      && defaultCfg.systemd.timers ? cotk-check
      &&
        defaultUnit.description == "cotk: evaluate key inventory trust state, expiry and rotation readiness"
      && defaultUnit.after == [ "systemd-tmpfiles-setup.service" ]
      && defaultUnit.restartIfChanged == false
      && defaultUnit.unitConfig.ConditionPathIsDirectory == "/var/lib/node-exporter-textfile"
      && defaultUnit.serviceConfig.Type == "oneshot"
      && has "check --inventory" defaultExec
      && has "--format metrics" defaultExec
      && has "--out /var/lib/node-exporter-textfile/cotk.prom" defaultExec
      && !(lib.hasInfix "--strict" defaultExec)
      &&
        defaultUnit.serviceConfig.SuccessExitStatus == [
          0
          1
        ]
      && defaultUnit.serviceConfig.PrivateNetwork == true
      && defaultUnit.serviceConfig.ProtectSystem == "strict"
      && defaultUnit.serviceConfig.ProtectHome == true
      && defaultUnit.serviceConfig.PrivateTmp == true
      && defaultUnit.serviceConfig.NoNewPrivileges == true
      && defaultUnit.serviceConfig.DynamicUser == true
      && defaultUnit.serviceConfig.RestrictAddressFamilies == [ "none" ]
      && defaultUnit.serviceConfig.TimeoutStartSec == "1min"
      && defaultUnit.serviceConfig.MemoryMax == "64M"
      && !(defaultUnit.serviceConfig ? StateDirectory)
      && !(defaultUnit.serviceConfig ? StateDirectoryMode)
      && !(defaultUnit.serviceConfig ? SupplementaryGroups)
      && has "${dummyPackage}/bin/cotk" defaultUnit.serviceConfig.ExecStart
      && has "${dummyInventory}" defaultUnit.serviceConfig.ExecStart
      && defaultUnit.serviceConfig.ReadOnlyPaths == [ "${dummyInventory}" ]
      && defaultUnit.serviceConfig.ReadWritePaths == [ "/var/lib/node-exporter-textfile" ]
      && defaultTimer.wantedBy == [ "timers.target" ]
      && defaultTimer.timerConfig.OnActiveSec == "15m"
      && defaultTimer.timerConfig.OnUnitActiveSec == "15m"
      && defaultTimer.timerConfig.RandomizedDelaySec == "30s"
      && defaultTimer.timerConfig.Persistent == false
    )
    "enabled unit and timer must match expected ExecStart without --strict, hardening fields, and schedule"
  )

  # --- 3. Enabled with custom options -------------------------------------------
  (check "cotk/enabled-custom-options"
    (
      !(buildFails customModule)
      && has "--out /var/lib/node-exporter-textfile/keys.prom" customExec
      && has "--strict" customExec
      && customUnit.serviceConfig.SupplementaryGroups == [ "cotk" ]
      && customTimer.timerConfig.OnActiveSec == "5m"
      && customTimer.timerConfig.OnUnitActiveSec == "5m"
    )
    "strict, custom interval, custom textfileName and supplementaryGroups must be reflected in ExecStart, SupplementaryGroups and timer config"
  )

  # --- 4. Negative assertions ---------------------------------------------------
  (check "cotk/null-package-fails" (buildFails {
    nixwatch.cotk = {
      enable = true;
      package = null;
      inventoryFile = dummyInventory;
    };
  }) "enable = true with package = null must fail forcing system.build.toplevel.drvPath")

  (check "cotk/null-inventory-fails" (buildFails {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = null;
    };
  }) "enable = true with inventoryFile = null must fail forcing system.build.toplevel.drvPath")

  (check "cotk/invalid-interval-fails" (buildFails {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = dummyInventory;
      interval = "not-a-duration";
    };
  }) "enable = true with interval = not-a-duration must fail forcing system.build.toplevel.drvPath")

  (check "cotk/invalid-textfile-name-slash-fails" (buildFails
    {
      nixwatch.cotk = {
        enable = true;
        package = dummyPackage;
        inventoryFile = dummyInventory;
        textfileName = "bad/name.prom";
      };
    }
  ) "enable = true with textfileName = bad/name.prom must fail forcing system.build.toplevel.drvPath")

  (check "cotk/invalid-textfile-name-suffix-fails" (buildFails
    {
      nixwatch.cotk = {
        enable = true;
        package = dummyPackage;
        inventoryFile = dummyInventory;
        textfileName = "no-suffix.txt";
      };
    }
  ) "enable = true with textfileName = no-suffix.txt must fail forcing system.build.toplevel.drvPath")

  (check "cotk/zero-interval-fails" (buildFails {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = dummyInventory;
      interval = "0s";
    };
  }) "enable = true with interval = 0s must fail forcing system.build.toplevel.drvPath")

  (check "cotk/bare-dot-prom-textfile-name-fails" (buildFails {
    nixwatch.cotk = {
      enable = true;
      package = dummyPackage;
      inventoryFile = dummyInventory;
      textfileName = ".prom";
    };
  }) "enable = true with textfileName = .prom must fail forcing system.build.toplevel.drvPath")

  # --- 5. Path-literal inventory keeps store context ----------------------------
  (check "cotk/path-literal-inventory-keeps-context"
    (
      builtins.hasContext pathLiteralExec
      && builtins.hasContext (builtins.elemAt pathLiteralReadOnly 0)
      && lib.pathExists (builtins.elemAt pathLiteralReadOnly 0)
      && (builtins.elemAt pathLiteralReadOnly 0) == "${../flake.nix}"
    )
    "a Nix path literal inventoryFile must be copied to the Nix store (context preserved) in ExecStart and ReadOnlyPaths, not left as a bare source path"
  )
]
