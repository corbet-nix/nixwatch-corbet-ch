# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/cgroup-cpu-metrics.nix
#
# Opt-in cgroup CPU time and CPU pressure textfile metrics: a long-running
# loop writes per-top-level-cgroup cpu.stat usage and cpu.pressure totals as
# Prometheus textfile series, read by the host's node_exporter textfile
# collector. The writer script is supplied explicitly by the caller (see the
# `script` option) and invoked as `<script> --loop OUTPUT_FILE INTERVAL`.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.cgroupCpuMetrics;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";

  writer = pkgs.writeShellApplication {
    name = "cgroup-cpu-metrics";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath} --loop ${lib.escapeShellArg "${cfg.textfileDir}/cgroup-cpu.prom"} ${toString cfg.intervalSeconds}
    '';
  };
in
{
  options.nixwatch.cgroupCpuMetrics = {
    enable = lib.mkEnableOption "cgroup CPU time and CPU pressure textfile metrics";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the cgroup CPU metrics writer script (invoked as <script> --loop OUTPUT_FILE INTERVAL_SECONDS).";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Interval in seconds between cgroup metric passes.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.cgroupCpuMetrics.script must be set when nixwatch.cgroupCpuMetrics.enable is true.";
      }
    ];

    systemd.tmpfiles.rules = [ "d ${cfg.textfileDir} 0755 root root - -" ];

    systemd.services.cgroup-cpu-metrics = {
      description = "CPU time and CPU pressure of the top-level cgroups as textfile metrics";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      serviceConfig = {
        ExecStart = lib.getExe writer;
        Restart = "always";
        RestartSec = 30;
        # reads /sys/fs/cgroup, writes one file of the textfile directory
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.textfileDir ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
  };
}
