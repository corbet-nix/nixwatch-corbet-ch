# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/textfiles.nix
#
# Opt-in host metric textfile writer module (usable on both NixOS and system-manager).
# Manages systemd services, timers, and path units for node_exporter textfile writers
# covering ZFS pool metrics, systemd-oomd kills, per-service kernel OOM kills, nftables
# and device tunnel traffic counters, JuiceFS writeback staging backlogs, and k3s server
# TLS certificate expiry.
#
# Each enabled writer takes its shell script path explicitly from the caller and wraps it
# via pkgs.writeShellApplication using pkgs.runtimeShell and explicit runtime inputs.
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  cfg = config.nixwatch.textfiles;
  dir = cfg.directory;
  stateDirAttrs =
    if lib.hasPrefix "/var/lib/" dir then
      {
        StateDirectory = lib.removePrefix "/var/lib/" dir;
        StateDirectoryMode = "0755";
      }
    else
      {
        ReadWritePaths = [ dir ];
      };

  scriptPath = s: lib.optionalString (s != null) "${s}";

  zpoolWriter = pkgs.writeShellApplication {
    name = "o11y-zpool-textfile";
    runtimeInputs = [
      cfg.zpool.package
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.zpool.script} ${lib.escapeShellArg "${dir}/zpool.prom"}
    '';
  };

  oomdWriter = pkgs.writeShellApplication {
    name = "o11y-oomd-textfile";
    runtimeInputs = [
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.oomdKills.script} ${lib.escapeShellArg "${dir}/oomd.prom"}
    '';
  };

  unitOomWriter = pkgs.writeShellApplication {
    name = "o11y-unit-oom-textfile";
    runtimeInputs = [
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.unitOomKills.script} ${lib.escapeShellArg "${dir}/unit-oom.prom"}
    '';
  };

  deviceClassArgs = lib.concatMap (
    class: map (prefix: "${class}=${prefix}") cfg.fraTraffic.deviceClasses.${class}
  ) (lib.sort builtins.lessThan (lib.attrNames cfg.fraTraffic.deviceClasses));

  fraTrafficWriter = pkgs.writeShellApplication {
    name = "o11y-fra-traffic-textfile";
    runtimeInputs = [
      pkgs.nftables
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.fraTraffic.script} ${
        lib.escapeShellArgs (
          [
            "${dir}/fra-traffic.prom"
            cfg.fraTraffic.table
          ]
          ++ deviceClassArgs
        )
      }
    '';
  };

  juicefsStagingWriter = pkgs.writeShellApplication {
    name = "o11y-juicefs-staging-textfile";
    runtimeInputs = [
      pkgs.findutils
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.juicefsStaging.script} ${
        lib.escapeShellArgs [
          "${dir}/juicefs-staging.prom"
          (lib.optionalString (cfg.juicefsStaging.root != null) cfg.juicefsStaging.root)
        ]
      }
    '';
  };

  k3sCertsWriter = pkgs.writeShellApplication {
    name = "o11y-k3s-certs-textfile";
    runtimeInputs = [
      pkgs.openssl
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${scriptPath cfg.k3sCerts.script} ${
        lib.escapeShellArgs [
          cfg.k3sCerts.tlsDir
          dir
        ]
      }
    '';
  };
in
{
  options.nixwatch.textfiles = {
    directory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Directory read by the node_exporter textfile collector (each writer's StateDirectory when under /var/lib/).";
    };

    readDirectory = lib.mkEnableOption "reading the textfile directory without enabling any writer of this module";

    active = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default =
        cfg.readDirectory
        || cfg.zpool.enable
        || cfg.oomdKills.enable
        || cfg.unitOomKills.enable
        || cfg.juicefsStaging.enable
        || cfg.k3sCerts.enable
        || cfg.fraTraffic.enable;
      description = "Whether any writer or readDirectory is enabled (so the exporter reads the textfile directory).";
    };

    zpool = {
      enable = lib.mkEnableOption "ZFS pool size, allocation, device, and disk temperature textfile metrics";
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the ZFS pool textfile writer script (invoked as <script> OUTPUT_FILE).";
      };
      package = lib.mkOption {
        type = lib.types.package;
        default = config.boot.zfs.package or pkgs.zfs;
        defaultText = lib.literalExpression "config.boot.zfs.package or pkgs.zfs";
        description = "ZFS userland package providing zpool.";
      };
    };

    oomdKills = {
      enable = lib.mkEnableOption "systemd-oomd kill counter textfile metric";
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the systemd-oomd kill counter writer script (invoked as <script> OUTPUT_FILE).";
      };
    };

    unitOomKills = {
      enable = lib.mkEnableOption "per-service kernel OOM kill counter textfile metric";
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the per-service kernel OOM kill counter writer script (invoked as <script> OUTPUT_FILE).";
      };
    };

    fraTraffic = {
      enable = lib.mkEnableOption "tunnel traffic counter textfile metrics from an nftables netdev table and device counters";
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the tunnel traffic counter writer script (invoked as <script> OUTPUT_FILE NFT_TABLE [CLASS=PREFIX ...]).";
      };
      table = lib.mkOption {
        type = lib.types.str;
        default = "net_fra_traffic";
        description = "The netdev nftables table whose named counters are read.";
      };
      deviceClasses = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf (lib.types.strMatching "[a-z0-9-]+"));
        default = { };
        description = "Classes read from network device counters (/sys/class/net/<dev>/statistics): class name to device name prefixes.";
      };
    };

    juicefsStaging = {
      enable = lib.mkEnableOption "JuiceFS writeback rawstaging file and byte count textfile metrics";
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the JuiceFS staging writer script (invoked as <script> OUTPUT_FILE CACHE_ROOT).";
      };
      root = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "JuiceFS cache root directory (<root>/<cache-dir>/<volume-uuid>/rawstaging). Must be set when juicefsStaging.enable is true.";
      };
    };

    k3sCerts = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether to enable k3s TLS certificate expiry textfile metrics (explicit opt-in on k3s servers).";
      };
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to the k3s certificate expiry writer script (invoked as <script> TLS_DIR OUT_DIR).";
      };
      tlsDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/rancher/k3s/server/tls";
        description = "Path to the k3s server TLS certificate directory.";
      };
    };
  };

  config = lib.mkMerge [
    # Wire nixbackup.textfileDir defensively when a sibling backup module declares it.
    (lib.optionalAttrs (options ? nixbackup && options.nixbackup ? textfileDir) {
      nixbackup.textfileDir = cfg.directory;
    })

    (lib.mkIf cfg.zpool.enable {
      assertions = [
        {
          assertion = cfg.zpool.script != null;
          message = "nixwatch.textfiles.zpool.script must be set when nixwatch.textfiles.zpool.enable is true.";
        }
      ];

      systemd.services.o11y-zpool-textfile = {
        description = "ZFS pool size and allocation as textfile metrics";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe zpoolWriter;
        }
        // stateDirAttrs;
      };
      systemd.timers.o11y-zpool-textfile = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1min";
          AccuracySec = "5s";
        };
      };
    })

    (lib.mkIf cfg.fraTraffic.enable {
      assertions = [
        {
          assertion = cfg.fraTraffic.script != null;
          message = "nixwatch.textfiles.fraTraffic.script must be set when nixwatch.textfiles.fraTraffic.enable is true.";
        }
      ];

      # Runs with CAP_NET_ADMIN only (nft reads counters over netlink), read-only root, textfile directory writable.
      systemd.services.o11y-fra-traffic-textfile = {
        description = "Tunnel traffic counters (nftables and device counters) as textfile metrics";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe fraTrafficWriter;
          ProtectSystem = "strict";
          ReadWritePaths = [ dir ];
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
          RestrictAddressFamilies = [ "AF_NETLINK" ];
        }
        // stateDirAttrs;
      };
      systemd.timers.o11y-fra-traffic-textfile = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1min";
          AccuracySec = "5s";
        };
      };
    })

    (lib.mkIf cfg.oomdKills.enable {
      assertions = [
        {
          assertion = cfg.oomdKills.script != null;
          message = "nixwatch.textfiles.oomdKills.script must be set when nixwatch.textfiles.oomdKills.enable is true.";
        }
      ];

      systemd.services.o11y-oomd-textfile = {
        description = "systemd-oomd kills as a textfile counter (follows its journal)";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = lib.getExe oomdWriter;
          Restart = "always";
          RestartSec = "10s";
        }
        // stateDirAttrs;
      };
    })

    (lib.mkIf cfg.unitOomKills.enable {
      assertions = [
        {
          assertion = cfg.unitOomKills.script != null;
          message = "nixwatch.textfiles.unitOomKills.script must be set when nixwatch.textfiles.unitOomKills.enable is true.";
        }
      ];

      systemd.services.o11y-unit-oom-textfile = {
        description = "Kernel OOM kills per systemd service as a textfile counter (follows systemd's notices in the journal)";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = lib.getExe unitOomWriter;
          Restart = "always";
          RestartSec = "10s";
        }
        // stateDirAttrs;
      };
    })

    (lib.mkIf cfg.juicefsStaging.enable {
      assertions = [
        {
          assertion = cfg.juicefsStaging.script != null;
          message = "nixwatch.textfiles.juicefsStaging.script must be set when nixwatch.textfiles.juicefsStaging.enable is true.";
        }
        {
          assertion = cfg.juicefsStaging.root != null;
          message = "nixwatch.textfiles.juicefsStaging.root must be set when nixwatch.textfiles.juicefsStaging.enable is true.";
        }
      ];

      systemd.services.o11y-juicefs-staging-textfile = {
        description = "JuiceFS writeback staging (files and bytes under rawstaging) as textfile metrics";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe juicefsStagingWriter;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        }
        // stateDirAttrs;
      };
      systemd.timers.o11y-juicefs-staging-textfile = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1min";
          AccuracySec = "5s";
        };
      };
    })

    (lib.mkIf cfg.k3sCerts.enable {
      assertions = [
        {
          assertion = cfg.k3sCerts.script != null;
          message = "nixwatch.textfiles.k3sCerts.script must be set when nixwatch.textfiles.k3sCerts.enable is true.";
        }
      ];

      # Runs as root (the TLS directory is root-only) with a read-only system view and no network.
      systemd.services.o11y-k3s-certs-textfile = {
        description = "notAfter of the k3s certificate files as textfile metrics";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe k3sCertsWriter;
          ProtectSystem = "strict";
          ReadWritePaths = [ dir ];
          ProtectHome = true;
          PrivateTmp = true;
          PrivateNetwork = true;
          NoNewPrivileges = true;
        }
        // stateDirAttrs;
      };
      systemd.paths.o11y-k3s-certs-textfile = {
        wantedBy = [ "paths.target" ];
        pathConfig = {
          PathChanged = cfg.k3sCerts.tlsDir;
          Unit = "o11y-k3s-certs-textfile.service";
          TriggerLimitIntervalSec = "1min";
          TriggerLimitBurst = 3;
        };
      };
    })
  ];
}
