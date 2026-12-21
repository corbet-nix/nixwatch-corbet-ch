# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/box.nix
#
# Opt-in generic observability box runtime, composing alongside
# `nixwatch.store` (modules/store.nix): sealed datagram intake,
# board generation, the tiles server, an optional log store, egress quota
# and a read-only query account, all on loopback. Binaries and scripts that
# live outside this repository are supplied by the importing host through
# the `packages` / `scripts` options; alert policy and host-specific
# configuration stay with the host.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.box;
  obs = config.nixwatch.store;

  vmUrl = cfg.vmUrl;
  vlUrl = "http://127.0.0.1:${toString cfg.logs.port}";
  boardState = cfg.boardStateDir;

  egressScriptPath = if cfg.egress.script != null then cfg.egress.script else cfg.scripts.egressQuota;
  boxMetricsScriptPath =
    if cfg.boxMetrics.script != null then cfg.boxMetrics.script else cfg.scripts.boxMetrics;
  readScriptPath =
    if cfg.readAccount.script != null then cfg.readAccount.script else cfg.scripts.o11yRead;
  logsHelpersPath =
    if cfg.readAccount.logsHelpersScript != null then
      cfg.readAccount.logsHelpersScript
    else
      cfg.scripts.o11yReadLogs;
  logsModesPath =
    if cfg.readAccount.logsModesScript != null then
      cfg.readAccount.logsModesScript
    else
      cfg.scripts.o11yReadLogModes;

  unsealCredential = "/run/credentials/cmqt-unseal.service/key";
  logsReceive = cfg.logs.enable && cfg.logs.receive;

  meshIntakeToml = pkgs.writeText "cmqt-mesh-intake.toml" ''
    http_listen = "[${toString cfg.meshIntake.listen}]:${toString cfg.meshIntake.port}"
    tokens_file = "/run/credentials/cmqt-mesh-intake.service/tokens"
    key_file = "/run/credentials/cmqt-mesh-intake.service/key"
    target = "[::1]:${toString cfg.unseal.port}"
    rate_pps = ${toString cfg.meshIntake.ratePps}
    burst = ${toString cfg.meshIntake.burst}
    datagram_format = ${toString cfg.meshIntake.datagramFormat}
  '';
  unsealToml = pkgs.writeText "cmqt-unseal.toml" (
    ''
      listen = "[::]:${toString cfg.unseal.port}"
      key_file = "${unsealCredential}"
      rcvbuf = ${toString cfg.unseal.rcvbuf}
      forward_url = "${vmUrl}/influx/write"
      metrics_listen = "127.0.0.1:${toString cfg.unseal.metricsPort}"
    ''
    + lib.optionalString logsReceive ''
      log_forward_url = "${vlUrl}/insert/jsonline?_stream_fields=${lib.concatStringsSep "," cfg.logs.streamFields}&_msg_field=_msg&_time_field=_time"
    ''
  );
  unsealScrape = pkgs.writeText "obs-box-scrape.json" (
    builtins.toJSON (
      [
        {
          job_name = "obs-cmqt-unseal";
          scrape_interval = "60s";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString cfg.unseal.metricsPort}" ];
              labels.instance = "self";
            }
          ];
        }
      ]
      ++ lib.optional cfg.logs.enable {
        job_name = "obs-victorialogs";
        scrape_interval = "60s";
        static_configs = [
          {
            targets = [ "127.0.0.1:${toString cfg.logs.port}" ];
            labels.instance = "self";
          }
        ];
        metric_relabel_configs = [
          {
            action = "drop";
            source_labels = [ "__name__" ];
            regex = "flag|vm_log_messages_total|go_gc_pauses_seconds_bucket|vm_.*_bucket";
          }
        ];
      }
    )
  );

  nftRules = used: ''
          table inet egress_quota
          delete table inet egress_quota
          table inet egress_quota {
            quota egress_month { over ${toString cfg.egress.limitBytes} bytes used ${toString used} bytes }
            counter egress_cut_dropped { }
            chain output {
              type filter hook output priority -10; policy accept;
              oifname { ${
                lib.concatMapStringsSep ", " (i: ''"${i}"'') cfg.egress.uncountedInterfaces
              } } accept
              ip daddr 169.254.169.254 accept
              ip6 daddr fd00:ec2::254 accept
              udp dport { 67, 547 } accept
              ip6 nexthdr icmpv6 icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
              quota name "egress_month" jump over
            }
            chain over {
    ${
      lib.optionalString (cfg.egress.overFwmark != null) ''
        meta mark ${cfg.egress.overFwmark} accept
      ''
    }          meta skuid "alertmanager" tcp dport ${toString cfg.egress.overAlertmanagerPort} accept
              counter name "egress_cut_dropped" drop
            }
          }
  '';
  egressScript = pkgs.writeShellApplication {
    name = "egress-quota";
    runtimeInputs = [
      pkgs.nftables
      pkgs.jq
      pkgs.coreutils
    ];
    text =
      builtins.replaceStrings
        [
          "@stateDir@"
          "@textfileDir@"
          "@limitBytes@"
          "@nftRules@"
        ]
        [
          "${cfg.egress.stateDir}"
          "${cfg.egress.textfileDir}"
          "${toString cfg.egress.limitBytes}"
          "${nftRules "@USED@"}"
        ]
        (builtins.readFile egressScriptPath);
  };
  guardRules = pkgs.writeText "o11y-guard.nft" ''
    table inet o11y_guard
    delete table inet o11y_guard
    table inet o11y_guard {
      counter unseal_ratelimited { }
      chain input {
        type filter hook input priority -20; policy accept;
        udp dport ${toString cfg.unseal.port} limit rate over ${toString cfg.unseal.rateLimitPerSecond}/second burst ${
          toString (cfg.unseal.rateLimitPerSecond * 2)
        } packets counter name "unseal_ratelimited" drop
      }
    }
  '';
  logsUsage = lib.optionalString cfg.logs.enable " | logs <limit> <window-seconds> <logsql> | hits <window-seconds> <step-seconds> <logsql> | stats <window-seconds> <logsql>";
  o11yFill =
    builtins.replaceStrings
      [
        "@coreutils@"
        "@curl@"
        "@gzip@"
        "@vmUrl@"
        "@vlUrl@"
      ]
      [
        "${pkgs.coreutils}"
        "${pkgs.curl}"
        "${pkgs.gzip}"
        "${vmUrl}"
        "${vlUrl}"
      ];
  o11yReader = pkgs.writeShellScript "o11y-read" (
    builtins.replaceStrings
      [
        "@coreutils@"
        "@curl@"
        "@vmUrl@"
        "@logsUsage@"
        "@logsHelpers@"
        "@logsModes@"
      ]
      [
        "${pkgs.coreutils}"
        "${pkgs.curl}"
        "${vmUrl}"
        "${logsUsage}"
        (lib.optionalString cfg.logs.enable (o11yFill (builtins.readFile logsHelpersPath)))
        (lib.optionalString cfg.logs.enable (o11yFill (builtins.readFile logsModesPath)))
      ]
      (builtins.readFile readScriptPath)
  );

  boxMetricsUnit = pkgs.writeShellApplication {
    name = "nixdeploy-box-metrics";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      exec ${pkgs.runtimeShell} ${boxMetricsScriptPath} ${lib.escapeShellArg "${cfg.egress.textfileDir}/${cfg.boxMetrics.textfileName}"} ${lib.escapeShellArg cfg.boxMetrics.convergedFile} ${lib.escapeShellArg cfg.boxMetrics.watchUnit}
    '';
  };
in
{
  options.nixwatch.box = {
    enable = lib.mkEnableOption "the observability box runtime (sealed datagram intake, board generation, tiles server, optional VictoriaLogs, egress quota, read-only query account)";

    vmUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:8429";
      description = "VictoriaMetrics URL the datagram intake forwards to.";
    };
    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Board generation interval in seconds (cmqt-server interval_s).";
    };
    boardStateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/obs-board";
      description = "Directory holding the generated board dashboards, rules and manifest.";
    };
    vmFlushInterval = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "VictoriaMetrics in-memory flush interval (passed to nixwatch.store).";
    };

    packages = {
      cmqt = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "Package providing the cmqt binary (unseal and flush commands).";
      };
      cgrf = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "Package providing the board dashboard generator binary.";
      };
      cprm = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "Package providing the board Prometheus-file generator binary.";
      };
      cmqtServer = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        description = "Package providing the cmqt-server binary (tiles to MQTT).";
      };
    };

    registryFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Registry JSON file, written to /etc/obs-board/registry.json.";
    };

    degradedQuery = lib.mkOption {
      type = lib.types.str;
      description = "Degraded-pipeline query, written into /etc/obs-board/cmqt.toml as degraded_query.";
    };

    secretProviderUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Units that place the secrets (e.g. a metadata secret unit); added to after/wants of cmqt-unseal, cmqt-mesh-intake, alertmanager and obs-ntfy-credentials.";
    };

    firewallAfterUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Firewall units the nftables guard and egress quota are ordered after (e.g. the host firewall unit).";
    };

    unseal = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 9514;
        description = "UDP port of cmqt unseal (IPv6 and IPv4 wildcard).";
      };
      metricsPort = lib.mkOption {
        type = lib.types.port;
        default = 9515;
        description = "Loopback port of cmqt unseal's metrics listener.";
      };
      keyFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/cmqt-relay.key";
        description = "Path to the sealing key file (the unit starts only when it exists).";
      };
      rcvbuf = lib.mkOption {
        type = lib.types.int;
        default = 8388608;
        description = "SO_RCVBUF of the listener; net.core.rmem_max is raised to at least this.";
      };
      rateLimitPerSecond = lib.mkOption {
        type = lib.types.int;
        default = 400;
        description = "Datagrams per second admitted before the nftables guard drops (burst: twice that).";
      };
    };

    meshIntake = {
      listen = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Address the emergency ingest binds to; null = off.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 4318;
        description = "TCP port of the intake.";
      };
      tokensFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/relay-device-tokens";
        description = "Path to the device tokens file (the unit starts only when it exists).";
      };
      ratePps = lib.mkOption {
        type = lib.types.int;
        default = 200;
        description = "Intake rate limit in packets per second.";
      };
      burst = lib.mkOption {
        type = lib.types.int;
        default = 20;
        description = "Intake burst allowance.";
      };
      datagramFormat = lib.mkOption {
        type = lib.types.int;
        default = 3;
        description = "Datagram format version of the intake.";
      };
      afterUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Units providing the intake address, added to after/wants of cmqt-mesh-intake (e.g. a mesh networking unit).";
      };
    };

    logs = {
      enable = lib.mkEnableOption "VictoriaLogs on the box (loopback only, store on the data disk, read through the read-only query account)";
      port = lib.mkOption {
        type = lib.types.port;
        default = 9428;
        description = "Loopback port of VictoriaLogs.";
      };
      maxDiskBytes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8 * 1024 * 1024 * 1024;
        description = "Retention bound (-retention.maxDiskSpaceUsageBytes): when the store reaches it, VictoriaLogs drops its oldest day.";
      };
      retention = lib.mkOption {
        type = lib.types.str;
        default = "1y";
        description = "-retentionPeriod of VictoriaLogs.";
      };
      receive = lib.mkEnableOption "the log route of cmqt unseal (log_forward_url to VictoriaLogs' /insert/jsonline)";
      streamFields = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "host_name"
          "unit"
          "namespace"
          "container"
        ];
        description = "The fields that form a log stream, chosen at insert (_stream_fields of the receiver's URL): few, low-cardinality fields only.";
      };
    };

    tiles = {
      enable = lib.mkEnableOption "cmqt-server (tiles to MQTT)";
      brokerHost = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "MQTT broker host of cmqt-server.";
      };
      brokerPort = lib.mkOption {
        type = lib.types.port;
        default = 1883;
        description = "MQTT broker port of cmqt-server.";
      };
      brokerUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "MQTT over WebSocket URL (wss://host/path) instead of brokerHost/brokerPort.";
      };
      brokerUser = lib.mkOption {
        type = lib.types.str;
        default = "box";
        description = "MQTT broker user of cmqt-server.";
      };
      brokerPasswordFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/tiles-mqtt-password";
        description = "File with the broker password; passed to cmqt-server as a systemd credential.";
      };
    };

    egress = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Monthly egress quota in nftables, persisted across reboots.";
      };
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Egress quota script, used as a template with @stateDir@, @textfileDir@, @limitBytes@ and @nftRules@ placeholders.";
      };
      limitBytes = lib.mkOption {
        type = lib.types.int;
        default = 900000000;
        description = "Hard cut per billing month (decimal bytes).";
      };
      uncountedInterfaces = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "lo" ];
        description = "Interfaces whose traffic is not counted (loopback; list an overlay interface here when the box runs one).";
      };
      stateDir = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Directory on the persistent disk for the quota's state file.";
      };
      textfileDir = lib.mkOption {
        type = lib.types.str;
        default = "/run/o11y-textfile";
        description = "node_exporter textfile directory the readings are written to.";
      };
      extraAfterUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Units that prepare the state directory, added to egress-quota's after list.";
      };
      overFwmark = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "0x0001bd00";
        description = "Firewall mark whose traffic always passes the egress cut (null: no mark rule).";
      };
      overAlertmanagerPort = lib.mkOption {
        type = lib.types.port;
        default = 443;
        description = "TCP port the alertmanager user may still reach past the egress cut.";
      };
    };

    boxMetrics = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "The box's own deployment metrics as textfile series.";
      };
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Box metrics script, invoked as OUTPUT_FILE [CONVERGED_FILE] [WATCH_UNIT].";
      };
      convergedFile = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/nixdeploy/converged-nixos.json";
        description = "Convergence record file the metrics script reads.";
      };
      watchUnit = lib.mkOption {
        type = lib.types.str;
        default = "nixdeploy-receiver-watch.service";
        description = "Receiver watch unit whose state the metrics script reports.";
      };
      textfileName = lib.mkOption {
        type = lib.types.str;
        default = "nixdeploy_box.prom";
        description = "Metric file name written inside the egress textfile directory.";
      };
    };

    readAccount = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Read-only query account whose only command is the reader script.";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "o11yread";
        description = "Name of the read-only query account.";
      };
      authorizedKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Public keys authorized for the read-only query account.";
      };
      script = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Reader script, used as a template with @coreutils@, @curl@, @vmUrl@, @logsUsage@, @logsHelpers@ and @logsModes@ placeholders.";
      };
      logsHelpersScript = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Log query helpers script (with @coreutils@, @curl@, @gzip@, @vmUrl@ and @vlUrl@ placeholders); required when the read account and the log store are enabled.";
      };
      logsModesScript = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Log query modes script (same placeholders as logsHelpersScript); required when the read account and the log store are enabled.";
      };
    };

    scripts = {
      egressQuota = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = lib.literalMD "Alias of `egress.script` (the egress quota script template).";
      };
      o11yRead = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = lib.literalMD "Alias of `readAccount.script` (the reader script template).";
      };
      o11yReadLogs = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = lib.literalMD "Alias of `readAccount.logsHelpersScript` (the log query helpers template).";
      };
      o11yReadLogModes = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = lib.literalMD "Alias of `readAccount.logsModesScript` (the log query modes template).";
      };
      boxMetrics = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = lib.literalMD "Alias of `boxMetrics.script` (the box metrics script).";
      };
    };
  };

  config = lib.mkIf (obs.enable && cfg.enable) {
    assertions = [
      {
        assertion = cfg.packages.cmqt != null;
        message = "nixwatch.box.packages.cmqt must be set when nixwatch.box.enable is true.";
      }
      {
        assertion = cfg.packages.cgrf != null;
        message = "nixwatch.box.packages.cgrf must be set when nixwatch.box.enable is true.";
      }
      {
        assertion = cfg.packages.cprm != null;
        message = "nixwatch.box.packages.cprm must be set when nixwatch.box.enable is true.";
      }
      {
        assertion = cfg.packages.cmqtServer != null;
        message = "nixwatch.box.packages.cmqtServer must be set when nixwatch.box.enable is true.";
      }
      {
        assertion = cfg.registryFile != null;
        message = "nixwatch.box.registryFile must be set when nixwatch.box.enable is true.";
      }
      {
        assertion = cfg.egress.enable -> (cfg.egress.script != null || cfg.scripts.egressQuota != null);
        message = "nixwatch.box.egress.script must be set when nixwatch.box.egress.enable is true.";
      }
      {
        assertion = cfg.egress.enable -> cfg.egress.stateDir != null;
        message = "nixwatch.box.egress.stateDir must be set when nixwatch.box.egress.enable is true.";
      }
      {
        assertion =
          cfg.boxMetrics.enable -> (cfg.boxMetrics.script != null || cfg.scripts.boxMetrics != null);
        message = "nixwatch.box.boxMetrics.script must be set when nixwatch.box.boxMetrics.enable is true.";
      }
      {
        assertion =
          cfg.readAccount.enable -> (cfg.readAccount.script != null || cfg.scripts.o11yRead != null);
        message = "nixwatch.box.readAccount.script must be set when nixwatch.box.readAccount.enable is true.";
      }
      {
        assertion = cfg.logs.receive -> cfg.logs.enable;
        message = "nixwatch.box.logs.receive needs nixwatch.box.logs.enable (the receiver would post to a store that does not run).";
      }
      {
        assertion =
          !(cfg.readAccount.enable && cfg.logs.enable)
          || (
            (cfg.readAccount.logsHelpersScript != null || cfg.scripts.o11yReadLogs != null)
            && (cfg.readAccount.logsModesScript != null || cfg.scripts.o11yReadLogModes != null)
          );
        message = "nixwatch.box.readAccount.logsHelpersScript and logsModesScript must be set when the read account and the log store are enabled.";
      }
    ];

    nixwatch.store.vmFlushInterval = lib.mkDefault cfg.vmFlushInterval;
    services.victoriametrics.extraOptions = [ "-influxSkipSingleField" ];
    services.victoriametrics.prometheusConfig.scrape_config_files = [ "${unsealScrape}" ];

    users.users.victoriametrics = {
      isSystemUser = true;
      group = "victoriametrics";
    };
    users.groups.victoriametrics = { };
    systemd.services.victoriametrics = {
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "victoriametrics";
        Group = "victoriametrics";
      };
      unitConfig.RequiresMountsFor = "/var/lib/victoriametrics";
    };

    services.victorialogs = lib.mkIf cfg.logs.enable {
      enable = true;
      listenAddress = "127.0.0.1:${toString cfg.logs.port}";
      stateDir = "victorialogs";
      extraOptions = [
        "-retentionPeriod=${cfg.logs.retention}"
        "-retention.maxDiskSpaceUsageBytes=${toString cfg.logs.maxDiskBytes}"
      ];
    };
    users.users.victorialogs = lib.mkIf cfg.logs.enable {
      isSystemUser = true;
      group = "victorialogs";
    };
    users.groups.victorialogs = lib.mkIf cfg.logs.enable { };
    systemd.services.victorialogs = lib.mkIf cfg.logs.enable {
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "victorialogs";
        Group = "victorialogs";
      };
      unitConfig.RequiresMountsFor = "/var/lib/victorialogs";
    };

    boot.kernel.sysctl."net.core.rmem_max" = lib.mkForce (lib.max cfg.unseal.rcvbuf 8388608);

    systemd.services.cmqt-unseal = {
      description = "cmqt unseal: sealed one-way UDP datagrams to VictoriaMetrics";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "victoriametrics.service"
      ]
      ++ cfg.secretProviderUnits
      ++ lib.optional logsReceive "victorialogs.service";
      wants = [
        "victoriametrics.service"
      ]
      ++ cfg.secretProviderUnits
      ++ lib.optional logsReceive "victorialogs.service";
      restartTriggers = [
        cfg.packages.cmqt
        unsealToml
      ];
      unitConfig.ConditionPathExists = cfg.unseal.keyFile;
      serviceConfig = {
        ExecStart = "${cfg.packages.cmqt}/bin/cmqt unseal ${unsealToml}";
        LoadCredential = "key:${cfg.unseal.keyFile}";
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = 5;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.cmqt-mesh-intake = lib.mkIf (cfg.meshIntake.listen != null) {
      description = "cmqt flush (HTTP mode): the fleet's emergency OTLP ingest on the mesh address, sealed to the local cmqt unseal";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "cmqt-unseal.service"
      ]
      ++ cfg.meshIntake.afterUnits
      ++ cfg.secretProviderUnits;
      wants = cfg.meshIntake.afterUnits ++ [ "cmqt-unseal.service" ] ++ cfg.secretProviderUnits;
      restartTriggers = [
        cfg.packages.cmqt
        meshIntakeToml
      ];
      unitConfig.ConditionPathExists = [
        cfg.unseal.keyFile
        cfg.meshIntake.tokensFile
      ];
      serviceConfig = {
        ExecStart = "${cfg.packages.cmqt}/bin/cmqt flush ${meshIntakeToml}";
        LoadCredential = [
          "key:${cfg.unseal.keyFile}"
          "tokens:${cfg.meshIntake.tokensFile}"
        ];
        DynamicUser = true;
        Restart = "always";
        RestartSec = 5;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.o11y-guard-nft = {
      description = "nftables: packet rate limit in front of cmqt unseal";
      wantedBy = [ "multi-user.target" ];
      after = cfg.firewallAfterUnits;
      path = [ pkgs.nftables ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.nftables}/bin/nft -f ${guardRules}";
      };
    };

    users.users.obs-board = {
      isSystemUser = true;
      group = "obs-board";
    };
    users.groups.obs-board = { };
    environment.etc."obs-board/registry.json".source = cfg.registryFile;
    systemd.services.obs-board-gen = {
      description = "Generate the board's dashboards (cgrf) and Prometheus files (cprm) from the registry";
      wantedBy = [ "multi-user.target" ];
      before = [
        "vmalert-main.service"
        "cmqt-server.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        User = "obs-board";
        StateDirectory = "obs-board";
        StateDirectoryMode = "0755";
        ExecStart = [
          "${pkgs.coreutils}/bin/rm -rf ${boardState}/dashboards"
          "${cfg.packages.cgrf}/bin/cgrf --registry /etc/obs-board/registry.json --out ${boardState}"
          "${cfg.packages.cprm}/bin/cprm --registry /etc/obs-board/registry.json --dashboards ${boardState}/dashboards --out ${boardState}"
        ];
        ExecStartPost = "+${pkgs.systemd}/bin/systemctl --no-block try-reload-or-restart vmalert-main.service";
      };
    };
    systemd.services.obs-board-gen-deploy = {
      description = "Run the board generation when the registry or the generators of this system generation changed";
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [
        cfg.registryFile
        cfg.packages.cgrf
        cfg.packages.cprm
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.systemd}/bin/systemctl start obs-board-gen.service";
      };
    };
    services.vmalert.instances.main.settings."rule" = [ "${boardState}/prometheus/rules/*.yml" ];
    systemd.services.vmalert-main = {
      after = [ "obs-board-gen.service" ];
      wants = [ "obs-board-gen.service" ];
    };

    environment.etc."obs-board/cmqt.toml".text = ''
      dashboards_dir = "${boardState}/dashboards"
      victoria_url = "${vmUrl}"
      broker_host = "${cfg.tiles.brokerHost}"
      broker_port = ${toString cfg.tiles.brokerPort}
      ${
        lib.optionalString (cfg.tiles.brokerUrl != null) ''
          broker_url = "${cfg.tiles.brokerUrl}"
          broker_user = "${cfg.tiles.brokerUser}"
          broker_password_file = "/run/credentials/cmqt-server.service/tiles-mqtt-password"
        ''
      }interval_s = ${toString cfg.intervalSeconds}
      prometheus_manifest = "${boardState}/prometheus/manifest.json"
      degraded_query = '${cfg.degradedQuery}'
    '';
    systemd.services.cmqt-server = {
      description = "cmqt-server: the status board's retained MQTT topics";
      wantedBy = lib.optional cfg.tiles.enable "multi-user.target";
      after = [
        "obs-board-gen.service"
        "victoriametrics.service"
      ];
      wants = [ "obs-board-gen.service" ];
      restartTriggers = [
        cfg.packages.cmqtServer
        config.environment.etc."obs-board/cmqt.toml".source
      ];
      unitConfig.ConditionPathExists = lib.mkIf (
        cfg.tiles.brokerUrl != null
      ) cfg.tiles.brokerPasswordFile;
      serviceConfig = {
        ExecStart = "${cfg.packages.cmqtServer}/bin/cmqt-server /etc/obs-board/cmqt.toml";
        LoadCredential = lib.mkIf (
          cfg.tiles.brokerUrl != null
        ) "tiles-mqtt-password:${cfg.tiles.brokerPasswordFile}";
        User = "obs-board";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    users.users.alertmanager = {
      isSystemUser = true;
      group = "alertmanager";
    };
    users.groups.alertmanager = { };
    systemd.services.alertmanager = {
      after = cfg.secretProviderUnits;
      wants = cfg.secretProviderUnits;
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "alertmanager";
        Group = "alertmanager";
      };
    };
    systemd.services.obs-ntfy-credentials = {
      after = cfg.secretProviderUnits;
      wants = cfg.secretProviderUnits;
    };

    services.prometheus.exporters.node.extraFlags =
      lib.optional cfg.egress.enable "--collector.textfile.directory=${cfg.egress.textfileDir}";

    systemd.services.nixdeploy-box-metrics = lib.mkIf cfg.boxMetrics.enable {
      description = "The box's last recorded deployment and its receiver-watch state as textfile metrics";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe boxMetricsUnit;
      };
    };
    systemd.timers.nixdeploy-box-metrics = lib.mkIf cfg.boxMetrics.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "10s";
      };
    };
    systemd.paths.nixdeploy-box-metrics = lib.mkIf cfg.boxMetrics.enable {
      wantedBy = [ "paths.target" ];
      pathConfig = {
        PathChanged = cfg.boxMetrics.convergedFile;
        Unit = "nixdeploy-box-metrics.service";
      };
    };
    systemd.tmpfiles.rules = [ "d ${cfg.egress.textfileDir} 0755 root root - -" ];

    systemd.services.egress-quota = lib.mkIf cfg.egress.enable {
      description = "Egress quota: nftables table egress_quota, restored from and saved to the data disk";
      wantedBy = [ "multi-user.target" ];
      after = [
        "local-fs.target"
        "systemd-modules-load.service"
      ]
      ++ cfg.egress.extraAfterUnits
      ++ cfg.firewallAfterUnits;
      unitConfig.RequiresMountsFor = cfg.egress.stateDir;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.kmod}/bin/modprobe nft_quota";
        Restart = "on-failure";
        RestartSec = "10s";
        ExecStart = "${egressScript}/bin/egress-quota load";
        ExecStop = "${egressScript}/bin/egress-quota final";
      };
    };
    systemd.services.egress-quota-save = lib.mkIf cfg.egress.enable {
      description = "Egress quota: month rollover, state file and textfile readings";
      after = [ "egress-quota.service" ];
      requires = [ "egress-quota.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${egressScript}/bin/egress-quota save";
      };
    };
    systemd.timers.egress-quota-save = lib.mkIf cfg.egress.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "5s";
      };
    };

    users.groups.${cfg.readAccount.user} = lib.mkIf cfg.readAccount.enable { };
    users.users.${cfg.readAccount.user} = lib.mkIf cfg.readAccount.enable {
      isSystemUser = true;
      group = cfg.readAccount.user;
      shell = pkgs.bash;
      openssh.authorizedKeys.keys = map (
        k: ''restrict,command="${o11yReader}" ${k}''
      ) cfg.readAccount.authorizedKeys;
    };
  };
}
