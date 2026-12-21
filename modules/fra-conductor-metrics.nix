# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/fra-conductor-metrics.nix
#
# Opt-in train conductor last-pass textfile metrics: a path unit watches the
# conductor's last-pass JSON record and its rounds directory, and a oneshot
# writer renders them as Prometheus textfile series. The writer script and
# every input path are supplied explicitly by the caller (see the options);
# nothing about any particular host is baked in.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.conductorMetrics;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";

  writer = pkgs.writeShellApplication {
    name = "fra-conductor-metrics";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath} ${
        lib.escapeShellArgs [
          cfg.host
          cfg.lastJson
          cfg.roundsDir
          "${cfg.textfileDir}/${cfg.textfileName}"
        ]
      }
    '';
  };
in
{
  options.nixwatch.conductorMetrics = {
    enable = lib.mkEnableOption "train conductor last-pass textfile metrics";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the conductor metrics writer script (invoked as <script> HOST LAST_JSON ROUNDS_DIR OUTPUT_FILE).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      description = "Host label for the conductor metrics. Must be set when conductorMetrics.enable is true.";
    };

    lastJson = lib.mkOption {
      type = lib.types.str;
      description = "Path to the conductor's last-pass JSON record. Must be set when conductorMetrics.enable is true.";
    };

    roundsDir = lib.mkOption {
      type = lib.types.str;
      description = "Path to the conductor rounds directory (one JSON file per train round in progress). Must be set when conductorMetrics.enable is true.";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    textfileName = lib.mkOption {
      type = lib.types.str;
      default = "fra-conductor.prom";
      description = "Metric file name written inside textfileDir.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.conductorMetrics.script must be set when nixwatch.conductorMetrics.enable is true.";
      }
    ];

    systemd.services.fra-conductor-metrics = {
      description = "The train conductor's last pass as textfile metrics";
      unitConfig.ConditionPathIsDirectory = cfg.textfileDir;
      # No start limit: the path unit starts this oneshot for every change of
      # the rounds directory, and a train pass writes several files within
      # seconds. The writer is idempotent and takes milliseconds.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe writer;
      };
    };

    systemd.paths.fra-conductor-metrics = {
      description = "Train conductor: watch the end of a pass and the rounds in progress";
      wantedBy = [ "paths.target" ];
      pathConfig = {
        PathChanged = [
          cfg.lastJson
          cfg.roundsDir
        ];
        Unit = "fra-conductor-metrics.service";
      };
    };
  };
}
