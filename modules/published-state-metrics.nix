# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/published-state-metrics.nix
#
# Opt-in published-state freshness textfile metrics: how fresh the declared
# state is -- the sources of every published plane as Prometheus textfile
# series. A oneshot service runs once after boot (via its timer, never from
# multi-user.target: a oneshot a switch starts would run at every switch)
# and on demand (e.g. OnSuccess= of a publication unit). The writer script,
# the stable pointer URL, and the git directory are supplied explicitly by
# the caller; nothing about any particular deployment is baked in.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.publishedState;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";
  outPath = "${cfg.textfileDir}/${cfg.textfileName}";

  trainNodeArgs = lib.concatMapStringsSep " " (
    n: "--train-node ${lib.escapeShellArg n}"
  ) cfg.trainNodes;

  execStart =
    "${lib.getExe cfg.pythonPackage} ${scriptPath}"
    + " --stable-url ${lib.escapeShellArg cfg.stableUrl}"
    + " --git-dir ${lib.escapeShellArg cfg.gitDir}"
    + " --out ${lib.escapeShellArg outPath}"
    + " --git-bin ${lib.escapeShellArg "${cfg.gitPackage}/bin/git"}"
    + lib.optionalString (trainNodeArgs != "") " ${trainNodeArgs}";

  stateDirAttrs =
    if lib.hasPrefix "/var/lib/" cfg.textfileDir then
      {
        StateDirectory = lib.removePrefix "/var/lib/" cfg.textfileDir;
        StateDirectoryMode = "0755";
      }
    else
      { };
in
{
  options.nixwatch.publishedState = {
    enable = lib.mkEnableOption "published-state source dates as textfile metrics";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the published-state writer script (invoked with --stable-url, --git-dir, --out and --git-bin flags).";
    };

    stableUrl = lib.mkOption {
      type = lib.types.str;
      description = "URL of the signed stable pointer document. Must be set when publishedState.enable is true.";
    };

    gitDir = lib.mkOption {
      type = lib.types.str;
      description = "Path to the git directory holding flake.lock at each published revision. Must be set when publishedState.enable is true.";
    };

    trainNodes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Train node names passed as repeated --train-node flags.";
    };

    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = config.nixwatch.textfiles.directory or "/var/lib/node-exporter-textfile";
      defaultText = lib.literalExpression ''config.nixwatch.textfiles.directory or "/var/lib/node-exporter-textfile"'';
      description = "Directory read by the Prometheus node_exporter textfile collector.";
    };

    textfileName = lib.mkOption {
      type = lib.types.str;
      default = "published_state.prom";
      description = "Metric file name written inside textfileDir.";
    };

    supplementaryGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Supplementary groups for the collector service (e.g. a group allowed to read the git directory).";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.python3;
      defaultText = lib.literalExpression "pkgs.python3";
      description = "Python interpreter package used to run the published-state script.";
    };

    gitPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.git;
      defaultText = lib.literalExpression "pkgs.git";
      description = "Git package whose binary is passed to the script via --git-bin.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.script != null;
        message = "nixwatch.publishedState.script must be set when nixwatch.publishedState.enable is true.";
      }
    ];

    systemd.services.o11y-published-state = {
      description = "The published state's source dates as textfile metrics";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = execStart;
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        TimeoutStartSec = "2min";
      }
      // lib.optionalAttrs (cfg.supplementaryGroups != [ ]) {
        SupplementaryGroups = cfg.supplementaryGroups;
      }
      // stateDirAttrs;
    };

    systemd.timers.o11y-published-state = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnBootSec = "2min";
    };
  };
}
