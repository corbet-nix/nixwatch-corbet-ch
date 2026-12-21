# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/battery-log.nix
#
# Opt-in automatic battery discharge session logger (usable on both NixOS
# and system-manager). Nothing runs on AC power: a udev rule starts
# `battery-log.service` the instant a mains supply goes offline and stops
# it when one comes back, and the unit also starts at boot when the host
# boots on battery (ConditionACPower=false makes the unit skipped, not
# failed, on AC). The measurement script is supplied explicitly by the
# caller (see the `script` option); it is invoked with `run` by the unit
# and with arbitrary arguments by the `battery-log` command on PATH.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.batteryLog;
  scriptPath = lib.optionalString (cfg.script != null) "${cfg.script}";
  cli = pkgs.writeShellScriptBin "battery-log" ''exec ${cfg.pythonPackage}/bin/python3 ${scriptPath} "$@"'';

  # NixOS owns etc."udev/rules.d" as a read-only store directory (see
  # services.udev), so a plain environment.etc file below it cannot be
  # linked into the built /etc tree. On NixOS the rule therefore goes
  # through services.udev.packages; only system-manager (which has no
  # services.udev option) uses environment.etc directly.
  isNixos = options ? services && options.services ? udev;

  udevRuleText = ''
    # Managed by nixwatch.batteryLog -- do not edit by hand.
    ACTION=="change", SUBSYSTEM=="power_supply", ENV{POWER_SUPPLY_TYPE}=="Mains", ENV{POWER_SUPPLY_ONLINE}=="0", RUN+="${cfg.systemctlPath} --no-block start battery-log.service"
    ACTION=="change", SUBSYSTEM=="power_supply", ENV{POWER_SUPPLY_TYPE}=="Mains", ENV{POWER_SUPPLY_ONLINE}=="1", RUN+="${cfg.systemctlPath} --no-block stop battery-log.service"
  '';

  udevRulePackage = pkgs.writeTextDir "etc/udev/rules.d/${cfg.udevRuleName}" udevRuleText;
in
{
  options.nixwatch.batteryLog = {
    enable = lib.mkEnableOption "automatic battery discharge session logger (runs only on battery via udev)";

    script = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the battery discharge session logger script (invoked as <script> run by the service, and with caller arguments by the battery-log command). Must be set when nixwatch.batteryLog.enable is true.";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.python3;
      defaultText = lib.literalExpression "pkgs.python3";
      description = "Python interpreter package used to run the battery-log script.";
    };

    systemctlPath = lib.mkOption {
      type = lib.types.str;
      default = if isNixos then "${config.systemd.package}/bin/systemctl" else "/usr/bin/systemctl";
      defaultText =
        if isNixos then
          lib.literalExpression ''"''${config.systemd.package}/bin/systemctl"''
        else
          lib.literalExpression ''"/usr/bin/systemctl"'';
      description = "systemctl binary named in the udev rules. On NixOS this defaults to the configured systemd package (NixOS's udev-rules check rejects /usr/bin/systemctl); on system-manager hosts it defaults to /usr/bin/systemctl.";
    };

    udevRuleName = lib.mkOption {
      type = lib.types.str;
      default = "90-battery-log.rules";
      description = "File name of the udev rule written under /etc/udev/rules.d/.";
    };
  };

  # Mains offline -> start, mains online -> stop. The properties come
  # from the udev event itself, so a late sysfs read cannot invert the
  # decision. --no-block: a udev worker must never wait for systemd.
  # The rule text (udevRuleText above) is installed via
  # services.udev.packages on NixOS and via environment.etc on
  # system-manager; see isNixos at the top of this file.
  config = lib.mkIf cfg.enable (
    {
      assertions = [
        {
          assertion = cfg.script != null;
          message = "nixwatch.batteryLog.script must be set when nixwatch.batteryLog.enable is true.";
        }
      ];

      # `environment` here holds both systemPackages and (off NixOS)
      # the etc entry below; the NixOS branch instead adds the rule via
      # services.udev.packages. The two branches must merge INTO
      # environment, never replace it: `//` on the outer attrset would
      # let the etc-only branch shadow systemPackages.
      environment = {
        systemPackages = [ cli ];
      }
      // lib.optionalAttrs (!isNixos) {
        etc."udev/rules.d/${cfg.udevRuleName}".text = udevRuleText;
      };

      systemd.services.battery-log = {
        description = "Log battery discharge sessions (runs only on battery; started by udev)";
        # Boot on battery: start. Boot on AC: the condition below skips the unit.
        wantedBy = [ "multi-user.target" ];
        unitConfig = {
          ConditionACPower = "false";
          # A crash loop ends as a visible failed unit instead of restarting
          # every 30 s for as long as the battery lasts.
          StartLimitIntervalSec = 600;
          StartLimitBurst = 5;
        };
        serviceConfig = {
          Type = "simple";
          ExecStart = "${cfg.pythonPackage}/bin/python3 ${scriptPath} run";
          Restart = "on-failure";
          RestartSec = 30;
          # SIGTERM writes the closing row; this only bounds a hang.
          TimeoutStopSec = 20;
          # Root-owned directory under /var/log, created by systemd.
          LogsDirectory = "battery-log";
          LogsDirectoryMode = "0755";
          # It must stay a bystander of the measurement: low CPU weight,
          # idle IO class. It must NOT get a private /proc or PID namespace
          # (ProtectProc, PrivatePIDs): the script's top-consumers column
          # reads every process.
          Nice = 10;
          IOSchedulingClass = "idle";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          LockPersonality = true;
        };
      };
    }
    // lib.optionalAttrs isNixos {
      services.udev.packages = [ udevRulePackage ];
    }
  );
}
