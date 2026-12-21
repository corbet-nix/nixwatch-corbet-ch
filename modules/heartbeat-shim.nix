# SPDX-License-Identifier: MIT OR Apache-2.0
# Opt-in loopback HTTP heartbeat shim: receives legacy external-endpoint
# heartbeat pushes over loopback and records each sender's last success as a
# Prometheus node_exporter textfile metric. Generic on purpose: the caller
# supplies the shim script path explicitly.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.heartbeatShim;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";
in
{
  options.nixwatch.heartbeatShim = {
    enable = lib.mkEnableOption "loopback HTTP heartbeat shim writing Prometheus textfile metrics";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to heartbeat-shim.py implementing --listen ADDR:PORT --textfile PATH [--forward URL].";
    };

    listen = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1:8481";
      description = "Loopback ADDR:PORT to listen on (must start with 127.0.0.1: or ::1:).";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    textfileName = lib.mkOption {
      type = lib.types.str;
      default = "heartbeat.prom";
      description = "Metric file name written inside textfileDir.";
    };

    forward = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Optional upstream base URL passed via --forward when non-empty.";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.python3;
      defaultText = lib.literalExpression "pkgs.python3";
      description = "Python interpreter package used to run the heartbeat shim script.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.heartbeatShim.script must be set when nixwatch.heartbeatShim.enable is true.";
      }
      {
        assertion = lib.hasPrefix "127.0.0.1:" cfg.listen || lib.hasPrefix "::1:" cfg.listen;
        message = "nixwatch.heartbeatShim.listen must bind to loopback (127.0.0.1: or ::1:), got ${cfg.listen}.";
      }
    ];

    systemd.services.heartbeat-shim = {
      description = "Heartbeat shim: record each sender's success as a textfile metric";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      unitConfig.ConditionPathIsDirectory = cfg.textfileDir;
      serviceConfig = {
        ExecStart =
          "${lib.getExe cfg.pythonPackage} ${scriptPath} --listen ${lib.escapeShellArg cfg.listen} --textfile ${lib.escapeShellArg "${cfg.textfileDir}/${cfg.textfileName}"}"
          + lib.optionalString (cfg.forward != "") " --forward ${lib.escapeShellArg cfg.forward}";
        Restart = "always";
        RestartSec = "5s";
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.textfileDir ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };
  };
}
