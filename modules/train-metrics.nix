# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/train-metrics.nix
#
# Opt-in last-train-run textfile metric: a path unit watches the deployment
# record JSON written by a train run, and a oneshot writer renders its
# recorded timestamp as a Prometheus textfile series. The writer script is
# supplied explicitly by the caller (see the `script` option).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.trainMetrics;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";

  writer = pkgs.writeShellApplication {
    name = "train-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath} ${
        lib.escapeShellArgs [
          cfg.host
          cfg.plane
          cfg.recordPath
          "${cfg.textfileDir}/${cfg.textfileName}"
        ]
      }
    '';
  };
in
{
  options.nixwatch.trainMetrics = {
    enable = lib.mkEnableOption "last train run textfile metric";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the train metrics writer script (invoked as <script> HOST PLANE RECORD_JSON OUTPUT_FILE).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Host label for the train metric.";
    };

    plane = lib.mkOption {
      type = lib.types.str;
      default = "nixos";
      description = "Deployment plane recorded in the train record.";
    };

    recordPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/nixdeploy/converged-${cfg.plane}.json";
      description = "Path to the train run record JSON (watched by the path unit).";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    textfileName = lib.mkOption {
      type = lib.types.str;
      default = "fleet-train.prom";
      description = "Metric file name written inside textfileDir.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.trainMetrics.script must be set when nixwatch.trainMetrics.enable is true.";
      }
    ];

    systemd.tmpfiles.rules = [ "d ${cfg.textfileDir} 0755 root root - -" ];

    systemd.services.train-metrics = {
      description = "When the last train switched this machine, as a textfile metric";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe writer;
      };
    };

    systemd.paths.train-metrics = {
      wantedBy = [ "paths.target" ];
      pathConfig.PathChanged = cfg.recordPath;
    };
  };
}
