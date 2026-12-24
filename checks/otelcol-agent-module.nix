# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/otelcol-agent-module.nix
#
# Eval-time tests for modules/otelcol-agent.nix (`nixwatch.otelcolAgent`):
#   1. Disabled by default: emits no `otelcol-agent` or `o11y-node-exporter` units.
#   2. Plain host (`metrics.enable = true`, `nodeExporter.enable = true`, `logs.journald = true`,
#      `textfileDirectory = "/var/lib/node-exporter-textfile"`): expected `generatedConfig`,
#      `o11y-node-exporter` flags, `otelcol-agent` `LoadCredential`, and `SupplementaryGroups`.
#   3. Logs-only cluster node (`metrics.enable = false`, `logs.journald = true`, `logs.pods = true`):
#      no prometheus receiver or `health_check`, `CAP_DAC_READ_SEARCH`, `TemporaryFileSystem`,
#      `BindReadOnlyPaths`, and tmpfiles rule for `/var/log/pods`.
#   4. Negative assertion tests:
#      - `metrics.enable = false` with `nodeExporter.enable = true` fails build.
#      - `extraConfig` adding a `logs/leak` pipeline exporting to a foreign exporter fails build.
#      - `extraConfig` redefining the `metrics` pipeline fails build.
#      - `extraConfig` referencing a relay component from a non-logs pipeline fails build.
#   5. Standalone / system-manager-like module evaluation (no NixOS `systemd.package` option)
#      verifying `journalctlPackage` fallback and exact `o11y-node-exporter` wrapper flags.
#   6. `x86_64-linux`-only check that default `package` evaluates cleanly via `pkgs/otelcol-agent`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  otelcolAgentModule,
}:

let
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  syntheticPolicy = {
    metrics = [
      "node_cpu_seconds_total"
      "node_disk_read_bytes_total"
      "node_filesystem_avail_bytes"
      "node_memory_MemAvailable_bytes"
      "node_pressure_io_waiting_seconds_total"
      "node_systemd_service_restart_total"
      "node_systemd_unit_state"
      "node_textfile_scrape_error"
      "node_vmstat_oom_kill"
      "up"
    ];
    le_keep = { };
    job_keep = {
      node_cpu_seconds_total = "node-exporter";
      node_disk_read_bytes_total = "node-exporter";
      node_filesystem_avail_bytes = "node-exporter";
      node_memory_MemAvailable_bytes = "node-exporter";
      node_pressure_io_waiting_seconds_total = "node-exporter";
      node_systemd_service_restart_total = "node-exporter";
      node_systemd_unit_state = "node-exporter";
      node_textfile_scrape_error = "node-exporter";
      node_vmstat_oom_kill = "node-exporter";
    };
    keep_all_jobs = { };
    node_exporter_collectors = [
      "cpu"
      "diskstats"
      "filesystem"
      "meminfo"
      "pressure"
      "systemd"
      "textfile"
      "vmstat"
    ];
  };

  baseRelay = {
    device = "host-a";
    endpoint = "https://relay.example.test/otlp";
    discoveryUrl = "https://relay.example.test/sd/v1";
    tokenFile = "/run/secrets/relay-token";
  };

  evalAgent =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        otelcolAgentModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalAgent extraConfig).system.build.toplevel.drvPath true)).success;

  # Standalone system-manager-like evaluation (no NixOS `systemd.package` option) with a spy
  # `writeShellScript` so the exact shell wrapper text for `o11y-node-exporter` can be verified
  # at pure eval time across all architectures.
  spyPkgs = pkgs // {
    writeShellScript = name: text: "SPY:${name}\n${text}";
  };

  systemManagerStub = {
    options = {
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
      };
      systemd = {
        services = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        tmpfiles.rules = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };
    };
  };

  evalSystemManager =
    extraConfig:
    (lib.evalModules {
      specialArgs = {
        pkgs = spyPkgs;
      };
      modules = [
        systemManagerStub
        otelcolAgentModule
        extraConfig
      ];
    }).config;

  check = name: ok: detail: { inherit name ok detail; };

  # 1. Disabled by default
  disabledCfg = evalAgent { };

  # 2. Plain host configuration
  plainHostModule = {
    nixwatch.otelcolAgent = {
      enable = true;
      package = pkgs.hello;
      policy = syntheticPolicy;
      relay = baseRelay;
      externalLabels.cluster = "primary";
      targets.node-exporter = {
        address = "127.0.0.1:9100";
        labels.instance = "host-a";
      };
      credentials.extra-token = "/run/secrets/extra-token";
      logs.journald = true;
      nodeExporter = {
        enable = true;
        systemdUnits = [ "haproxy" ];
        systemdRestarts = true;
        textfileDirectory = "/var/lib/node-exporter-textfile";
      };
    };
  };

  plainCfg = evalAgent plainHostModule;
  plainAgent = plainCfg.nixwatch.otelcolAgent;
  plainGc = plainAgent.generatedConfig;
  plainUnit = plainCfg.systemd.services.otelcol-agent;
  plainNodeUnit = plainCfg.systemd.services.o11y-node-exporter;

  plainSmCfg = evalSystemManager plainHostModule;
  plainNodeExec = plainSmCfg.systemd.services.o11y-node-exporter.serviceConfig.ExecStart;

  # 3. Logs-only cluster node configuration
  logsOnlyModule = {
    nixwatch.otelcolAgent = {
      enable = true;
      package = pkgs.hello;
      policy = syntheticPolicy;
      metrics.enable = false;
      relay = baseRelay // {
        device = "node-0";
        fallbackEndpoint = "http://[2001:db8::2]:4318";
      };
      logs = {
        journald = true;
        pods = true;
        labels = {
          cluster = "primary";
          instance = "node-0";
          host_name = "node-0";
        };
      };
    };
  };

  logsOnlyCfg = evalAgent logsOnlyModule;
  logsOnlyGc = logsOnlyCfg.nixwatch.otelcolAgent.generatedConfig;
  logsOnlyUnit = logsOnlyCfg.systemd.services.otelcol-agent.serviceConfig;
in
[
  # --- 1. Disabled by default ---------------------------------------------------------------
  (check "otelcol-agent-module/disabled-by-default-no-units" (
    !(disabledCfg.systemd.services ? otelcol-agent)
    && !(disabledCfg.systemd.services ? o11y-node-exporter)
  ) "disabled module must not emit otelcol-agent or o11y-node-exporter systemd services")

  # --- 2. Plain host ------------------------------------------------------------------------
  (check "otelcol-agent-module/plain-host-builds-cleanly" (
    !(buildFails plainHostModule)
  ) "plain host configuration must pass all assertions and evaluate system.build.toplevel")

  (check "otelcol-agent-module/plain-host-generated-config-shape"
    (
      plainGc.receivers ? prometheus
      && plainGc.receivers ? "prometheus/focus"
      && plainGc.receivers ? journald
      && !(plainGc.receivers ? "file_log/pods")
      && plainGc.extensions ? health_check
      && plainGc.extensions.health_check.endpoint == "127.0.0.1:13133"
      && plainGc.extensions ? file_storage
      && plainGc.extensions.file_storage.directory == "/var/lib/otelcol-agent"
      && plainGc.exporters."otlp_http/relay".endpoint == "https://relay.example.test/otlp"
      && plainGc.service.pipelines ? metrics
      && plainGc.service.pipelines ? "metrics/focus"
      && plainGc.service.pipelines ? logs
      && plainGc.service.pipelines.logs.receivers == [ "journald" ]
      && plainGc.service.pipelines.logs.exporters == [ "otlp_http/relay" ]
    )
    "plain host generatedConfig must include prometheus, focus, journald, health_check, file_storage, and relay pipelines"
  )

  (check "otelcol-agent-module/plain-host-otelcol-unit-hardening-and-creds"
    (
      plainUnit.serviceConfig.DynamicUser == true
      && plainUnit.serviceConfig.StateDirectory == "otelcol-agent"
      &&
        plainUnit.serviceConfig.LoadCredential == [
          "relay-token:/run/secrets/relay-token"
          "extra-token:/run/secrets/extra-token"
        ]
      && plainUnit.serviceConfig.SupplementaryGroups == [ "systemd-journal" ]
      && plainUnit.serviceConfig.NoNewPrivileges == true
      && plainUnit.serviceConfig.ProtectSystem == "strict"
      && plainUnit.serviceConfig.ProtectHome == true
      && plainUnit.serviceConfig.PrivateTmp == true
      && !(plainUnit.serviceConfig ? AmbientCapabilities)
      && !(plainUnit.serviceConfig ? TemporaryFileSystem)
    )
    "plain host otelcol-agent unit must set LoadCredential, SupplementaryGroups, and hardening without pod capabilities"
  )

  (check "otelcol-agent-module/plain-host-node-exporter-unit-and-flags"
    (
      plainCfg.systemd.services ? o11y-node-exporter
      && plainNodeUnit.serviceConfig.NoNewPrivileges == true
      && plainNodeUnit.serviceConfig.ProtectHome == true
      && plainNodeUnit.serviceConfig.PrivateTmp == true
      && lib.hasInfix "--web.listen-address=127.0.0.1:9100" plainNodeExec
      && lib.hasInfix "--collector.disable-defaults" plainNodeExec
      && lib.hasInfix "--collector.cpu" plainNodeExec
      && lib.hasInfix "--collector.diskstats" plainNodeExec
      && lib.hasInfix "--collector.filesystem" plainNodeExec
      && lib.hasInfix "--collector.meminfo" plainNodeExec
      && lib.hasInfix "--collector.pressure" plainNodeExec
      && lib.hasInfix "--collector.vmstat" plainNodeExec
      && lib.hasInfix "'--collector.diskstats.device-exclude=^(z?ram|loop|fd|zd|(h|s|v|xv)d[a-z]|nvme\\d+n\\d+p)\\d+$'" plainNodeExec
      && lib.hasInfix "'--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/(user|credentials)/.+|var/lib/docker/.+)($|/)|/[.]zfs/snapshot/'" plainNodeExec
      && lib.hasInfix "--collector.systemd --collector.systemd.enable-restarts-metrics '--collector.systemd.unit-include=^(?:haproxy)\\.service$'" plainNodeExec
      && lib.hasInfix "--collector.textfile --collector.textfile.directory=/var/lib/node-exporter-textfile" plainNodeExec
    )
    "plain host o11y-node-exporter must include expected flags, excludes, systemd unit filter, and textfile directory"
  )

  (check "otelcol-agent-module/system-manager-journalctl-fallback"
    (plainSmCfg.nixwatch.otelcolAgent.logs.journalctlPackage == spyPkgs.systemd)
    "standalone system-manager evaluation without config.systemd.package must fall back to pkgs.systemd"
  )

  # --- 3. Logs-only cluster node ------------------------------------------------------------
  (check "otelcol-agent-module/logs-only-builds-cleanly" (!(buildFails logsOnlyModule))
    "logs-only cluster node configuration must pass all assertions and evaluate system.build.toplevel"
  )

  (check "otelcol-agent-module/logs-only-config-no-metrics-no-health-check"
    (
      !(logsOnlyGc.receivers ? prometheus)
      && !(logsOnlyGc.receivers ? "prometheus/focus")
      && logsOnlyGc.receivers ? journald
      && logsOnlyGc.receivers ? "file_log/pods"
      && !(logsOnlyGc.extensions ? health_check)
      && logsOnlyGc.extensions ? file_storage
      &&
        logsOnlyGc.service.pipelines.logs.receivers == [
          "journald"
          "file_log/pods"
        ]
      && logsOnlyGc.service.pipelines.logs.exporters == [ "failover/logs" ]
      && logsOnlyGc.exporters ? "otlp_http/relay"
      && logsOnlyGc.exporters ? "otlp_http/box"
      && logsOnlyGc.exporters."otlp_http/box".endpoint == "http://[2001:db8::2]:4318"
    )
    "logs-only cluster node must omit prometheus/health_check and route journald+pods via failover/logs"
  )

  (check "otelcol-agent-module/logs-only-pod-confinement-and-tmpfiles"
    (
      logsOnlyUnit.AmbientCapabilities == [ "CAP_DAC_READ_SEARCH" ]
      && logsOnlyUnit.CapabilityBoundingSet == [ "CAP_DAC_READ_SEARCH" ]
      && logsOnlyUnit.TemporaryFileSystem == [ "/:ro" ]
      &&
        logsOnlyUnit.BindReadOnlyPaths == [
          "/nix/store"
          "/var/log/pods"
          "-/var/log/journal"
          "-/run/log/journal"
          "/etc/machine-id"
        ]
      && logsOnlyUnit.MountAPIVFS == true
      && logsOnlyUnit.PrivateDevices == true
      && logsOnlyUnit.ProtectProc == "invisible"
      && lib.elem "d /var/log/pods 0750 root root - -" logsOnlyCfg.systemd.tmpfiles.rules
      && !(logsOnlyCfg.systemd.services ? o11y-node-exporter)
    )
    "logs-only pod-log unit must set CAP_DAC_READ_SEARCH, TemporaryFileSystem, BindReadOnlyPaths, and /var/log/pods tmpfiles rule"
  )

  # --- 4. Negative assertion tests ----------------------------------------------------------
  (check "otelcol-agent-module/logs-only-with-node-exporter-fails" (buildFails {
    nixwatch.otelcolAgent = {
      enable = true;
      package = pkgs.hello;
      policy = syntheticPolicy;
      relay = baseRelay;
      metrics.enable = false;
      logs.journald = true;
      nodeExporter.enable = true;
    };
  }) "metrics.enable = false combined with nodeExporter.enable = true must fail the build")

  (check "otelcol-agent-module/logs-leak-to-foreign-exporter-fails"
    (buildFails {
      nixwatch.otelcolAgent = {
        enable = true;
        package = pkgs.hello;
        policy = syntheticPolicy;
        relay = baseRelay;
        logs.journald = true;
        extraConfig = {
          exporters."otlp_http/foreign".endpoint = "https://foreign.example.test/otlp";
          service.pipelines."logs/leak" = {
            receivers = [ "journald" ];
            processors = [ "batch" ];
            exporters = [ "otlp_http/foreign" ];
          };
        };
      };
    })
    "extraConfig adding a logs/leak pipeline exporting to a foreign exporter must fail the logs-to-relay-only assertion"
  )

  (check "otelcol-agent-module/extra-config-redefining-metrics-pipeline-fails" (buildFails {
    nixwatch.otelcolAgent = {
      enable = true;
      package = pkgs.hello;
      policy = syntheticPolicy;
      relay = baseRelay;
      extraConfig = {
        service.pipelines.metrics = {
          receivers = [ "prometheus" ];
          processors = [ "batch" ];
          exporters = [ "otlp_http/relay" ];
        };
      };
    };
  }) "extraConfig redefining the metrics pipeline must fail the build")

  (check "otelcol-agent-module/extra-non-logs-pipeline-using-relay-fails" (buildFails {
    nixwatch.otelcolAgent = {
      enable = true;
      package = pkgs.hello;
      policy = syntheticPolicy;
      relay = baseRelay;
      otlp.enable = true;
      extraConfig = {
        service.pipelines."traces/leak" = {
          receivers = [ "otlp" ];
          processors = [ "batch" ];
          exporters = [ "otlp_http/relay" ];
        };
      };
    };
  }) "extraConfig non-logs pipeline exporting to otlp_http/relay must fail the build")
]
++ lib.optionals (system == "x86_64-linux") [
  # --- 5. Default package on x86_64-linux ---------------------------------------------------
  (check "otelcol-agent-module/default-package-on-x86_64-linux" (
    let
      defaultPkgCfg = evalAgent {
        nixwatch.otelcolAgent = {
          enable = true;
          policy = syntheticPolicy;
          relay = baseRelay;
        };
      };
    in
    defaultPkgCfg.nixwatch.otelcolAgent.package.version == "0.1.0"
    && (builtins.tryEval (builtins.seq defaultPkgCfg.system.build.toplevel.drvPath true)).success
  ) "default pkgs/otelcol-agent package must evaluate cleanly on x86_64-linux")
]
