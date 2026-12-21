# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/otelcol-agent.nix
#
# Plain-host OpenTelemetry Collector module (usable on both NixOS and system-manager).
# Builds the Collector configuration via lib/foveal-collection.nix: slow periphery scrapes
# curated by an explicit collection policy, an optional fast focus job driven by relay HTTP
# service discovery, per-mode CPU aggregation, OTLP/HTTP gzip export with a per-device bearer
# token loaded as a systemd credential (plus optional fallback ingest via failover connector),
# optional loopback OTLP metrics ingestion, optional journald and Kubernetes pod log collection,
# and an optional loopback node_exporter (`o11y-node-exporter`).
#
# Invariant: every logs pipeline exports exclusively to the relay exporter (or through the logs
# failover connector to the relay and fallback exporters), asserted on the final merged config.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.otelcolAgent;
  mkFoveal = import ../lib/foveal-collection.nix { inherit lib; };
  fovea = mkFoveal { inherit (cfg) policy; };
  relay = cfg.relay;
  ne = cfg.nodeExporter;
  credDir = "/run/credentials/otelcol-agent.service";

  # Point labels of a target besides job/instance (they become resource attributes):
  # preserved by the CPU sum transform.
  pointLabels =
    t:
    lib.attrNames (
      builtins.removeAttrs t.labels [
        "job"
        "instance"
      ]
    );
  scrapeJobs = lib.mapAttrsToList (
    name: t:
    fovea.peripheryJob {
      inherit name;
      inherit (t) address labels;
      interval = cfg.scrapeInterval;
    }
  ) cfg.targets;
  focusTarget = cfg.targets.${relay.focus.job};
  logsOn = cfg.logs.journald || cfg.logs.pods;
  focus = lib.optionals (cfg.metrics.enable && relay.focus.subsystems != { }) (
    fovea.focusJobs {
      inherit (relay) device discoveryUrl;
      tokenFile = "${credDir}/relay-token";
      address = focusTarget.address;
      jobName = relay.focus.job;
      labels = focusTarget.labels;
      subsystems = relay.focus.subsystems;
      interval = relay.focus.interval;
    }
  );
  collectorConfig = lib.recursiveUpdate (fovea.collectorConfig {
    scrapeJobs = lib.optionals cfg.metrics.enable scrapeJobs;
    inherit focus;
    metrics = cfg.metrics.enable;
    inherit (cfg) externalLabels scrapeInterval;
    cpuLabels = lib.unique (
      lib.attrNames cfg.externalLabels ++ lib.concatMap pointLabels (lib.attrValues cfg.targets)
    );
    # Primary relay exporter, plus optional fallback ingest when `relay.fallbackEndpoint` is set.
    inherit (fovea.senders { inherit (relay) endpoint fallbackEndpoint; }) exporter fallbackExporter;
    # Omit health_check on a logs-only host so port 13133 stays free for any co-located metrics Collector.
    extensions =
      lib.optionalAttrs cfg.metrics.enable { health_check.endpoint = "127.0.0.1:13133"; }
      # Read positions store (journal cursor, pod log offsets) kept in the unit's StateDirectory.
      // lib.optionalAttrs logsOn { file_storage.directory = "/var/lib/otelcol-agent"; };
    otlp = if cfg.otlp.enable then { protocols.http.endpoint = cfg.otlp.endpoint; } else null;
    inherit (cfg) collection;
    logs = lib.optionalAttrs logsOn (
      {
        inherit (cfg.logs) labels;
      }
      // lib.optionalAttrs cfg.logs.journald { journald = true; }
      // lib.optionalAttrs cfg.logs.pods { pods = true; }
    );
  }) cfg.extraConfig;
  relayPipelines = [
    "metrics"
    "metrics/focus"
    "metrics/otlp"
    "logs"
    "metrics/relay"
    "metrics/box"
    "logs/relay"
    "logs/box"
  ];
  # Exporters and connectors of the relay path: no extra pipeline except a logs pipeline may use them.
  relayComponents = [
    fovea.relayExporterName
    fovea.boxExporterName
    fovea.failoverName.metrics
    fovea.failoverName.logs
  ];
  extraPipelines = lib.attrNames (cfg.extraConfig.service.pipelines or { });

  unitRegex = units: "^(?:${lib.concatMapStringsSep "|" lib.escapeRegex units})\\.service$";
in
{
  options.nixwatch.otelcolAgent = {
    enable = lib.mkEnableOption "the OpenTelemetry Collector host agent (Prometheus scrape of local exporters, OTLP/HTTP to the observability relay)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../pkgs/otelcol-agent { };
      defaultText = lib.literalExpression "pkgs.callPackage ../pkgs/otelcol-agent { }";
      description = "OpenTelemetry Collector agent package (defaults to pkgs/otelcol-agent).";
    };

    policy = lib.mkOption {
      type = lib.types.attrs;
      description = ''
        Collection policy attrset passed to `lib/foveal-collection.nix`, describing the floor
        metric names (`metrics`), histogram `le` bucket restrictions (`le_keep`), per-job filters
        (`job_keep`), exempt jobs (`keep_all_jobs`), and required `node_exporter_collectors`.
      '';
    };

    relay = {
      device = lib.mkOption {
        type = lib.types.str;
        example = "host-a";
        description = "Device identifier registered on the relay; the bearer token belongs to this device.";
      };
      endpoint = lib.mkOption {
        type = lib.types.str;
        example = "https://relay.example.test/otlp";
        description = "OTLP/HTTP base URL of the relay (the exporter appends /v1/metrics or /v1/logs).";
      };
      discoveryUrl = lib.mkOption {
        type = lib.types.str;
        example = "https://relay.example.test/sd/v1";
        description = "Base URL of the relay's HTTP service discovery endpoint; the focus job queries <base>/<device>.";
      };
      fallbackEndpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "http://[2001:db8::1]:4318";
        description = "Optional fallback OTLP/HTTP endpoint used via a failover connector when sending to the relay fails. null disables failover and keeps queueing and retries on the primary relay exporter.";
      };
      tokenFile = lib.mkOption {
        type = lib.types.path;
        example = "/run/secrets/relay-token";
        description = "Path to the file containing this device's bearer token (outside the Nix store), loaded as a systemd credential.";
      };
      focus = {
        job = lib.mkOption {
          type = lib.types.str;
          default = "node-exporter";
          description = "The `targets` entry (a node_exporter) scraped by the focus job; reuses its address, labels, and job/instance.";
        };
        subsystems = lib.mkOption {
          type = lib.types.attrsOf (lib.types.listOf lib.types.str);
          default =
            if ne.enable && ne.disableDefaults then fovea.subsystemsFor ne.collectors else fovea.collectors;
          defaultText = lib.literalMD "every attention subsystem; with `nodeExporter.disableDefaults` only those covered by `nodeExporter.collectors`";
          description = "Subsystem -> node_exporter collectors of the focus job. Empty disables the focus job.";
        };
        interval = lib.mkOption {
          type = lib.types.str;
          default = "1s";
          description = "Scrape interval of the focus job.";
        };
      };
    };

    scrapeInterval = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Scrape interval of the periphery jobs.";
    };

    externalLabels = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        cluster = "primary";
      };
      description = "Labels added to every series.";
    };

    targets = lib.mkOption {
      default = {
        node-exporter.address = "127.0.0.1:9100";
      };
      description = "Prometheus scrape targets by job name; each target is curated according to `policy` and `collection`.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            address = lib.mkOption {
              type = lib.types.str;
              description = "host:port of the exporter.";
            };
            labels = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Static labels of the target.";
            };
          };
        }
      );
    };

    collection = lib.mkOption {
      type = lib.types.enum [
        "floor"
        "full"
      ];
      default = "floor";
      description = "Collection level for this device: \"floor\" keeps only the policy's floor names, \"full\" sends everything exposed minus the deny-list while preserving the policy floor.";
    };

    generatedConfig = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      internal = true;
      default = collectorConfig;
      description = "The Collector config rendered by this module (for checks and inspection).";
    };

    otlp = {
      enable = lib.mkEnableOption "an OTLP/HTTP receiver on loopback: its metrics go to the relay filtered by the policy; its logs enter no pipeline unless `extraConfig` adds one (to the relay only)";
      endpoint = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1:4318";
        description = "Listen address of the OTLP/HTTP receiver (loopback only).";
      };
    };

    metrics.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Set false for a logs-only Collector (for example on a cluster node whose metrics are scraped by a separate Collector). Emits only the logs pipeline with no Prometheus receiver, focus job, metrics pipeline, or health_check port.";
    };

    logs = {
      pods = lib.mkEnableOption "Kubernetes pod logs of this node (/var/log/pods, root-only) sent to the relay. Grants CAP_DAC_READ_SEARCH inside a minimal read-only root mount exposing only /nix/store, /var/log/pods, the journal, and /etc/machine-id";
      journald = lib.mkEnableOption "the host's systemd journal sent to the relay (all units, priority info and above, starting at end, cursor persisted in the unit's StateDirectory)";
      labels = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default =
          let
            name = cfg.targets.${relay.focus.job}.labels.instance or relay.device;
          in
          cfg.externalLabels
          // {
            instance = name;
            host_name = name;
          };
        defaultText = lib.literalMD "`externalLabels`, plus `instance` and `host_name` from the `instance` label of `targets.\${relay.focus.job}`, falling back to `relay.device`";
        description = "Identity labels attached as resource attributes to every log record (must include `host_name`). `job` is set by the receiver (\"journald\" or \"pods\").";
      };
      journalctlPackage = lib.mkOption {
        type = lib.types.package;
        default = config.systemd.package or pkgs.systemd;
        defaultText = lib.literalExpression "config.systemd.package or pkgs.systemd";
        description = "Package providing bin/journalctl (placed first on the unit's PATH). Must match the running systemd's journal format; on non-NixOS hosts managed with system-manager, wrap the host distribution's journalctl.";
      };
    };

    extraConfig = lib.mkOption {
      type = (pkgs.formats.json { }).type; # merged recursively across modules, like any `settings`
      default = { };
      example = lib.literalExpression ''
        {
          exporters."otlp_http/own".endpoint = "https://api.example.test/otlp";
          service.pipelines."traces/own" = {
            receivers = [ "otlp" ];
            processors = [ "batch" ];
            exporters = [ "otlp_http/own" ];
          };
        }
      '';
      description = "Merged recursively into the Collector config for host-specific exporters, processors, and pipelines. Must not redefine the relay pipelines, non-logs pipelines must not reference relay components, and any `logs/*` pipeline may export to the relay path only.";
    };

    credentials = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = "Extra systemd credentials (name -> file) for `extraConfig`, read via \${file:/run/credentials/otelcol-agent.service/<name>} (write files without a trailing newline).";
    };

    nodeExporter = {
      enable = lib.mkEnableOption "the loopback node_exporter `o11y-node-exporter` on 127.0.0.1:9100";
      disableDefaults = lib.mkOption {
        type = lib.types.bool;
        default = cfg.collection == "floor";
        defaultText = lib.literalExpression ''collection == "floor"'';
        description = "Run only `collectors` without node_exporter's defaults: a \"floor\" device needs no more than its policy collectors, while a \"full\" device keeps defaults. Set true in containers that see the host's /proc.";
      };
      collectors = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = fovea.jobCollectors relay.focus.job;
        defaultText = lib.literalMD "collectors required by `policy` for `relay.focus.job` (`fovealCollection.jobCollectors`)";
        description = "Collectors enabled explicitly (in addition to defaults unless `disableDefaults` is true).";
      };
      systemdUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "haproxy" ];
        description = "Service unit names (without .service) monitored by the systemd collector; empty disables the systemd collector.";
      };
      systemdRestarts = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Also report each listed unit's systemd restart count (node_systemd_service_restart_total).";
      };
      textfileDirectory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/var/lib/node-exporter-textfile";
        description = "Optional directory read by node_exporter's textfile collector. When non-null, enables `--collector.textfile` pointing at this directory.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.metrics.enable || (logsOn && !cfg.otlp.enable && !ne.enable);
        message = "nixwatch.otelcolAgent.metrics.enable = false is a logs-only Collector: enable logs, and disable both the OTLP receiver and nodeExporter.";
      }
      {
        assertion = lib.intersectLists relayPipelines extraPipelines == [ ];
        message = "nixwatch.otelcolAgent.extraConfig must not redefine the relay pipelines (${lib.concatStringsSep ", " relayPipelines}).";
      }
      {
        assertion = lib.all (
          p:
          fovea.isLogsPipeline p
          ||
            lib.intersectLists relayComponents (cfg.extraConfig.service.pipelines.${p}.exporters or [ ]) == [ ]
        ) extraPipelines;
        message = "nixwatch.otelcolAgent.extraConfig: only the relay pipelines and a logs pipeline may use the relay path (${lib.concatStringsSep ", " relayComponents}).";
      }
      {
        # Invariant on the FINAL config (extraConfig included): logs leave through the relay path and nothing else.
        assertion = fovea.logsToRelayOnly cfg.generatedConfig;
        message = "nixwatch.otelcolAgent: a logs pipeline may export ONLY to the relay exporter `${fovea.relayExporterName}`, or through `${fovea.failoverName.logs}` to it and the fallback exporter `${fovea.boxExporterName}`.";
      }
    ];

    systemd.services.o11y-node-exporter = lib.mkIf ne.enable {
      description = "node_exporter for the OpenTelemetry Collector agent (loopback only)";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        # Wrapper script avoids systemd ExecStart rewriting of `$` and `\d` in regex flags.
        ExecStart = "${pkgs.writeShellScript "o11y-node-exporter-start" ''
          exec ${pkgs.prometheus-node-exporter}/bin/node_exporter \
            --web.listen-address=127.0.0.1:9100 \
            ${lib.optionalString ne.disableDefaults "--collector.disable-defaults"} \
            ${lib.concatMapStringsSep " " (c: "--collector.${c}") ne.collectors} \
            ${
              lib.optionalString (
                !ne.disableDefaults || lib.elem "diskstats" ne.collectors
              ) "'--collector.diskstats.device-exclude=^(z?ram|loop|fd|zd|(h|s|v|xv)d[a-z]|nvme\\d+n\\d+p)\\d+$'"
            } \
            ${
              lib.optionalString (!ne.disableDefaults || lib.elem "filesystem" ne.collectors)
                "'--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/(user|credentials)/.+|var/lib/docker/.+)($|/)|/[.]zfs/snapshot/'"
            } \
            ${
              lib.optionalString (ne.systemdUnits != [ ])
                "--collector.systemd${lib.optionalString ne.systemdRestarts " --collector.systemd.enable-restarts-metrics"} '--collector.systemd.unit-include=${unitRegex ne.systemdUnits}'"
            } \
            ${lib.optionalString (
              ne.textfileDirectory != null
            ) "--collector.textfile --collector.textfile.directory=${ne.textfileDirectory}"}
        ''}";
        Restart = "on-failure";
        RestartSec = "10s";
        NoNewPrivileges = true;
        ProtectHome = true;
        PrivateTmp = true;
      };
    };

    # Kubelet creates this directory with the same owner and mode; declaring it here ensures
    # the bind mount succeeds even before kubelet has started.
    systemd.tmpfiles.rules = lib.optional cfg.logs.pods "d /var/log/pods 0750 root root - -";

    systemd.services.otelcol-agent = {
      description = "OpenTelemetry Collector (host agent)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # The journald receiver runs `journalctl` from PATH (unit packages precede defaults).
      path = lib.optional cfg.logs.journald cfg.logs.journalctlPackage;
      serviceConfig = {
        # Build the Authorization header at start from the systemd credential (command substitution
        # strips any trailing newline); the bearer token is never written to config or the store.
        ExecStart = "${pkgs.writeShellScript "otelcol-agent-start" ''
          OTLP_AUTHORIZATION="Bearer $(${pkgs.coreutils}/bin/cat "$CREDENTIALS_DIRECTORY/relay-token")"
          export OTLP_AUTHORIZATION
          exec ${lib.getExe cfg.package} --config=${pkgs.writeText "otelcol-agent.json" (builtins.toJSON cfg.generatedConfig)}
        ''}";
        DynamicUser = true;
        StateDirectory = "otelcol-agent";
        LoadCredential = [
          "relay-token:${toString relay.tokenFile}"
        ]
        ++ lib.mapAttrsToList (n: f: "${n}:${toString f}") cfg.credentials;
        Restart = "on-failure";
        RestartSec = "10s";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      }
      // lib.optionalAttrs cfg.logs.journald {
        # Dynamic user joins systemd-journal to read journal files.
        SupplementaryGroups = [ "systemd-journal" ];
      }
      // lib.optionalAttrs cfg.logs.pods {
        # /var/log/pods is root-owned (0750/0640). Grant CAP_DAC_READ_SEARCH to read pod logs,
        # confined to an empty read-only root filesystem containing only the listed bind mounts,
        # plus the unit's StateDirectory and credentials added by systemd.
        AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
        CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
        TemporaryFileSystem = [ "/:ro" ];
        BindReadOnlyPaths = [
          "/nix/store"
          "/var/log/pods"
          "-/var/log/journal"
          "-/run/log/journal"
          "/etc/machine-id"
        ];
        MountAPIVFS = true;
        PrivateDevices = true;
        ProtectProc = "invisible";
        # Keep ProcSubset unset: journalctl reads /proc/sys/kernel/random/boot_id and fails
        # without it; ProtectProc=invisible still hides other users' processes.
      };
    };
  };
}
