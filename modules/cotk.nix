# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/cotk.nix
#
# Opt-in `cotk` key trust-state, expiry and rotation-readiness metrics:
# deploys a caller-supplied `cotk` release binary and key inventory file as
# a hardened, network-isolated systemd oneshot on a timer, writing
# Prometheus textfile metrics for node_exporter. This module never compiles
# `cotk` and embeds no private facts: the caller supplies both the pinned
# release package and the inventory path explicitly.
{
  config,
  lib,
  ...
}:
let
  cfg = config.nixwatch.cotk;
  durationLib = import ../lib/duration.nix { inherit lib; };
  packagePath = lib.optionalString (cfg.package != null) "${cfg.package}";
  # `"${cfg.inventoryFile}"`, not `(toString cfg.inventoryFile)`: the string
  # interpolation copies a Nix path literal into the store and keeps its
  # context, `toString` on a path drops both and leaves a bare source path
  # that is absent from the deployed closure.
  inventoryPath = lib.optionalString (cfg.inventoryFile != null) "${cfg.inventoryFile}";
in
{
  options.nixwatch.cotk = {
    enable = lib.mkEnableOption "cotk key trust-state, expiry and rotation-readiness textfile metrics";

    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing `bin/cotk` from a published `cotk` release. Must be set when `nixwatch.cotk.enable` is true.";
    };

    inventoryFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the TOML key inventory file read by `cotk check`. Must be set when `nixwatch.cotk.enable` is true.";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = config.nixwatch.textfiles.directory or "/var/lib/node-exporter-textfile";
      defaultText = lib.literalExpression ''config.nixwatch.textfiles.directory or "/var/lib/node-exporter-textfile"'';
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    textfileName = lib.mkOption {
      type = lib.types.str;
      default = "cotk.prom";
      description = "Metric file name written inside `textfileDir` (must end in `.prom` and contain no `/`).";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "15m";
      description = "How often `cotk-check.timer` runs, in `nixwatch` duration grammar (e.g. `5m`, `15m`, `1h`).";
    };

    strict = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Pass `--strict` to `cotk check`.";
    };

    supplementaryGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Optional supplementary groups for the service.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.package != null;
        message = "nixwatch.cotk.package must be set when nixwatch.cotk.enable is true.";
      }
      {
        assertion = cfg.inventoryFile != null;
        message = "nixwatch.cotk.inventoryFile must be set when nixwatch.cotk.enable is true.";
      }
      {
        assertion = durationLib.toSeconds cfg.interval != null && durationLib.toSeconds cfg.interval > 0;
        message = "nixwatch.cotk.interval = \"${cfg.interval}\" does not parse as a positive duration (expected a bare integer of seconds, or a number suffixed with `s`, `m`, `h` or `d`, e.g. `5m`, `15m`, `1h`).";
      }
      {
        assertion =
          cfg.textfileName != ""
          && cfg.textfileName != ".prom"
          && lib.hasSuffix ".prom" cfg.textfileName
          && !(lib.hasInfix "/" cfg.textfileName);
        message = "nixwatch.cotk.textfileName must be a non-empty file name ending in `.prom` and containing no `/`, got \"${cfg.textfileName}\".";
      }
    ];

    systemd.services.cotk-check = {
      description = "cotk: evaluate key inventory trust state, expiry and rotation readiness";
      after = [ "systemd-tmpfiles-setup.service" ];
      restartIfChanged = false;
      unitConfig.ConditionPathIsDirectory = cfg.textfileDir;
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        ExecStart =
          "${packagePath}/bin/cotk check --inventory ${lib.escapeShellArg inventoryPath} --format metrics --out ${lib.escapeShellArg "${cfg.textfileDir}/${cfg.textfileName}"}"
          + lib.optionalString cfg.strict " --strict";
        # Exit 0 = healthy; exit 1 = valid metrics emitted with warning/critical
        # key findings. Exit 2 (parse/I/O error) still fails the unit.
        SuccessExitStatus = [
          0
          1
        ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [ "none" ];
        ReadOnlyPaths = [ inventoryPath ];
        # Deliberately no `StateDirectory`: with `DynamicUser = true` systemd
        # would symlink `/var/lib/<dir>` into the private state directory and
        # fail with EEXIST whenever a real directory already exists there --
        # which it does, created by `nixwatch.textfiles` and friends -- while a
        # missing directory is skipped by `ConditionPathIsDirectory` anyway.
        # `ReadWritePaths` alone grants write access to the existing directory.
        ReadWritePaths = [ cfg.textfileDir ];
        TimeoutStartSec = "1min";
        MemoryMax = "64M";
      }
      // lib.optionalAttrs (cfg.supplementaryGroups != [ ]) {
        SupplementaryGroups = cfg.supplementaryGroups;
      };
    };

    systemd.timers.cotk-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = cfg.interval;
        OnUnitActiveSec = cfg.interval;
        RandomizedDelaySec = "30s";
        Persistent = false;
      };
    };
  };
}
