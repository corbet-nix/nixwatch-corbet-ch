# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/nfs-latency.nix
#
# Opt-in per-minute NFS client latency logger (usable on both NixOS and
# system-manager). /proc/self/mountstats holds cumulative counters only,
# so a slow minute is indistinguishable from a slow second once it has
# passed: this oneshot writes the per-minute delta to the journal, keeping
# its previous snapshot in its preserved runtime directory. The report
# script is supplied explicitly by the caller (see the `script` option);
# the optional thresholds are passed to it as SLOW_MS, MIN_OPS, and
# STALL_MS environment variables. Read-only: it never touches a mount, so
# it cannot trigger an automount or hang on an unreachable server.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.nfsLatency;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";
in
{
  options.nixwatch.nfsLatency = {
    enable = lib.mkEnableOption "per-minute NFS client latency logger (reads /proc/self/mountstats into the journal)";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the NFS latency report script. Must be set when nixwatch.nfsLatency.enable is true.";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.python3;
      defaultText = lib.literalExpression "pkgs.python3";
      description = "Python interpreter package used to run the NFS latency report script.";
    };

    onBootSec = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "Delay after boot before the first NFS latency run (the timer's OnBootSec).";
    };

    onUnitActiveSec = lib.mkOption {
      type = lib.types.str;
      default = "1min";
      description = "Interval between NFS latency runs (the timer's OnUnitActiveSec).";
    };

    accuracySec = lib.mkOption {
      type = lib.types.str;
      default = "5s";
      description = "Timer accuracy window (the timer's AccuracySec).";
    };

    slowMs = lib.mkOption {
      type = lib.types.nullOr lib.types.number;
      default = null;
      description = "When non-null, set as the SLOW_MS environment variable for the report script (mean-execution-time latency threshold in milliseconds).";
    };

    minOps = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "When non-null, set as the MIN_OPS environment variable for the report script (minimum operation count for a latency verdict).";
    };

    stallMs = lib.mkOption {
      type = lib.types.nullOr lib.types.number;
      default = null;
      description = "When non-null, set as the STALL_MS environment variable for the report script (user-visible-stall mean execution time in milliseconds).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.nfsLatency.script must be set when nixwatch.nfsLatency.enable is true.";
      }
    ];

    systemd.services.nfs-latency = {
      description = "Log the last minute of NFS client latency";
      # NixOS renders `environment` as Environment= lines; the same values
      # are also listed in serviceConfig.Environment so the unit keeps
      # them on system-manager, whose service submodule has no separate
      # environment option.
      environment =
        lib.optionalAttrs (cfg.slowMs != null) { SLOW_MS = toString cfg.slowMs; }
        // lib.optionalAttrs (cfg.minOps != null) { MIN_OPS = toString cfg.minOps; }
        // lib.optionalAttrs (cfg.stallMs != null) { STALL_MS = toString cfg.stallMs; };
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "nfs-latency";
        RuntimeDirectoryPreserve = "yes";
        ExecStart = "${cfg.pythonPackage}/bin/python3 ${scriptPath}";
      }
      // lib.optionalAttrs (cfg.slowMs != null || cfg.minOps != null || cfg.stallMs != null) {
        Environment =
          lib.optional (cfg.slowMs != null) "SLOW_MS=${toString cfg.slowMs}"
          ++ lib.optional (cfg.minOps != null) "MIN_OPS=${toString cfg.minOps}"
          ++ lib.optional (cfg.stallMs != null) "STALL_MS=${toString cfg.stallMs}";
      };
    };

    systemd.timers.nfs-latency = {
      description = "Log NFS client latency every minute";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.onBootSec;
        OnUnitActiveSec = cfg.onUnitActiveSec;
        AccuracySec = cfg.accuracySec;
      };
    };
  };
}
