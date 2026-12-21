# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/store.nix
#
# Eval-time tests for modules/store.nix (`nixwatch.store`):
#   1. Disabled by default: VictoriaMetrics, vmalert, Alertmanager and the
#      `obs-ntfy-credentials` unit are not enabled/emitted.
#   2. Enabled (neutral values): loopback ports, VictoriaMetrics extraOptions
#      (with and without vmFlushInterval), vmalert evaluationInterval,
#      Alertmanager notification-log retention (120h default, 744h with a
#      30-day repeat), paging.enable = false routing to "drop", the
#      obs-ntfy-credentials unit, and Alertmanager's LoadCredential.
#   3. Rule transformation (the `render` derivation below, built from the
#      realised rules file): sharedHosts wraps named alerts in
#      `unless on (instance) ...` and hostNames wraps named alerts in
#      label_replace(... "host_name" ...) with k8s_node last. This is a
#      build-level check, not a pure eval test, because the rendered rules
#      are a derivation output -- its text is not available to pure
#      evaluation without building it.
#   4. Negative assertion: an invalid repeat_interval ("5w") fails when the
#      Alertmanager flags are forced.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  storeModule,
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

  ntfyFixture = {
    url = "https://ntfy.example.test";
    tokenFile = "/run/secrets/ntfy-token";
    receivers = {
      page = {
        topic = "alerts";
        priority = 5;
      };
      notice = {
        topic = "info";
        priority = 3;
      };
    };
    criticalReceiver = "page";
    warningReceiver = "notice";
  };

  evalStore =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        storeModule
        extraConfig
        bareStubs
      ];
    }).config;

  check = name: ok: detail: { inherit name ok detail; };

  # 1. Disabled by default
  disabledCfg = evalStore { };

  # 2. Enabled, default retention/flush
  enabledModule = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
    };
  };
  enabledCfg = evalStore enabledModule;

  # 2b. Enabled with vmFlushInterval
  flushModule = {
    nixwatch.store = {
      enable = true;
      vmFlushInterval = "60s";
      ntfy = ntfyFixture;
    };
  };
  flushCfg = evalStore flushModule;

  # 2c. Enabled with a 30-day repeat_interval route
  longRepeatModule = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
      extraAlertRoutes = [
        {
          receiver = "page";
          repeat_interval = "30d";
        }
      ];
    };
  };
  longRepeatCfg = evalStore longRepeatModule;

  # 2d. Paging disabled
  noPagingModule = {
    nixwatch.store = {
      enable = true;
      paging.enable = false;
      ntfy = ntfyFixture;
    };
  };
  noPagingCfg = evalStore noPagingModule;

  routeReceivers =
    cfg: map (r: r.receiver or null) cfg.services.prometheus.alertmanager.configuration.route.routes;

  ruleFileOf = cfg: builtins.head cfg.services.vmalert.instances.main.settings.rule;

  # 3. Rule-transformation fixture: one built-in alert in sharedHosts.alerts,
  # one (different) built-in alert in hostNames.alerts, with instance and
  # k8s_node keys.
  transformModule = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
      sharedHosts = {
        selector = ''up{job="shared"}'';
        alerts = [ "HostOOMKillsDetected" ];
      };
      hostNames = {
        keys = [
          {
            label = "instance";
            value = "node-a";
            host = "dev-a";
          }
          {
            label = "k8s_node";
            value = "node-b";
            host = "dev-b";
          }
        ];
        alerts = [ "HostSwapLow" ];
      };
    };
  };
  transformCfg = evalStore transformModule;

  render = pkgs.runCommand "nixwatch-store-render" { } ''
    set -eu
    f="${ruleFileOf transformCfg}"
    ${lib.getExe pkgs.jq} -e '
      def alertExpr(n):
        [.groups[].rules[] | select(.alert == n) | .expr][0];
      (alertExpr("HostOOMKillsDetected") | test("unless on \\(instance\\) up\\{job=\"shared\"\\}")),
      (alertExpr("HostSwapLow") | test("label_replace\\(.*\"host_name\", \"dev-a\", \"instance\"")),
      (alertExpr("HostSwapLow") | test("label_replace\\(.*\"host_name\", \"dev-b\", \"k8s_node\"")),
      ((alertExpr("HostSwapLow") | index("\"k8s_node\", \".\\+\""))
        > (alertExpr("HostSwapLow") | index("\"host_name\", \"dev-a\""))),
      (alertExpr("ObsDiskFill80") | test("label_replace") | not)
    ' "$f" >/dev/null
    install -m 0444 "$f" "$out"
  '';

  # 4. Negative assertion fixture
  badRepeatModule = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
      extraAlertRoutes = [
        {
          receiver = "page";
          repeat_interval = "5w";
        }
      ];
    };
  };
  badRepeatCfg = evalStore badRepeatModule;
  badRepeatFails =
    !(builtins.tryEval (builtins.seq badRepeatCfg.services.prometheus.alertmanager.extraFlags true))
    .success;
in
{
  results = [
    # --- 1. Disabled by default ---------------------------------------------------
    (check "store/disabled-by-default"
      (
        disabledCfg.services.victoriametrics.enable == false
        && disabledCfg.services.prometheus.alertmanager.enable == false
        && disabledCfg.services.prometheus.exporters.node.enable == false
        && !(
          disabledCfg.services.vmalert.instances ? main && disabledCfg.services.vmalert.instances.main.enable
        )
        && !(disabledCfg.systemd.services ? obs-ntfy-credentials)
      )
      "disabled module must not enable VictoriaMetrics, vmalert, Alertmanager, node_exporter, or obs-ntfy-credentials"
    )

    # --- 2. Enabled -----------------------------------------------------------------
    (check "store/enabled-loopback-ports-and-flush-options"
      (
        enabledCfg.services.victoriametrics.enable == true
        && enabledCfg.services.victoriametrics.listenAddress == "127.0.0.1:8429"
        && enabledCfg.services.victoriametrics.retentionPeriod == "30d"
        &&
          enabledCfg.services.victoriametrics.extraOptions == [
            "-search.maxQueueDuration=60s"
            "-search.maxQueryDuration=90s"
          ]
        && enabledCfg.services.vmalert.instances.main.enable == true
        && enabledCfg.services.vmalert.instances.main.settings."evaluationInterval" == "60s"
        && enabledCfg.services.vmalert.instances.main.settings."httpListenAddr" == "127.0.0.1:8880"
        && enabledCfg.services.prometheus.alertmanager.enable == true
        && enabledCfg.services.prometheus.alertmanager.listenAddress == "127.0.0.1"
        && enabledCfg.services.prometheus.alertmanager.port == 9093
        && enabledCfg.services.prometheus.alertmanager.checkConfig == false
        && enabledCfg.services.prometheus.exporters.node.enable == true
        && enabledCfg.services.prometheus.exporters.node.listenAddress == "127.0.0.1"
        && enabledCfg.services.prometheus.exporters.node.port == 9100
      )
      "enabled module must use loopback ports 8429/8880/9093/9100, default retention, and no flush option by default"
    )

    (check "store/enabled-vm-flush-interval" (
      flushCfg.services.victoriametrics.extraOptions == [
        "-search.maxQueueDuration=60s"
        "-search.maxQueryDuration=90s"
        "-inmemoryDataFlushInterval=60s"
      ]
    ) "vmFlushInterval must append -inmemoryDataFlushInterval to extraOptions")

    (check "store/enabled-alertmanager-notification-log-default" (
      enabledCfg.services.prometheus.alertmanager.extraFlags == [
        "--cluster.listen-address="
        "--data.retention=120h"
      ]
    ) "default notification log retention must be 120h")

    (check "store/enabled-alertmanager-notification-log-long-repeat" (
      longRepeatCfg.services.prometheus.alertmanager.extraFlags == [
        "--cluster.listen-address="
        "--data.retention=744h"
      ]
    ) "a 30d repeat_interval must raise the notification log retention to 744h")

    (check "store/enabled-paging-routes-critical-and-warning" (
      let
        routes = enabledCfg.services.prometheus.alertmanager.configuration.route.routes;
      in
      lib.elem "page" (routeReceivers enabledCfg)
      && lib.elem "notice" (routeReceivers enabledCfg)
      &&
        (lib.lists.findFirst (r: r.matchers == [ ''severity="critical"'' ]) null routes).receiver == "page"
      &&
        (lib.lists.findFirst (r: r.matchers == [ ''severity="warning"'' ]) null routes).receiver == "notice"
      && enabledCfg.services.prometheus.alertmanager.configuration.route.receiver == "drop"
    ) "critical must route to criticalReceiver and warning to warningReceiver")

    (check "store/enabled-paging-disabled-routes-to-drop" (
      let
        routes = noPagingCfg.services.prometheus.alertmanager.configuration.route.routes;
      in
      (lib.lists.findFirst (r: r.matchers == [ ''severity="critical"'' ]) null routes).receiver == "drop"
      &&
        (lib.lists.findFirst (r: r.matchers == [ ''severity="warning"'' ]) null routes).receiver == "drop"
    ) "paging.enable = false must route critical and warning to drop")

    (check "store/enabled-credentials-unit-and-loadcredential" (
      enabledCfg.systemd.services ? obs-ntfy-credentials
      && enabledCfg.systemd.services.obs-ntfy-credentials.before == [ "alertmanager.service" ]
      && enabledCfg.systemd.services.obs-ntfy-credentials.requiredBy == [ "alertmanager.service" ]
      && enabledCfg.systemd.services.obs-ntfy-credentials.serviceConfig.Type == "oneshot"
      && enabledCfg.systemd.services.obs-ntfy-credentials.serviceConfig.RuntimeDirectory == "obs"
      &&
        enabledCfg.systemd.services.alertmanager.serviceConfig.LoadCredential == [
          "ntfy-token:/run/obs/ntfy-token"
        ]
    ) "obs-ntfy-credentials unit and Alertmanager LoadCredential must be present")

    (check "store/enabled-alertmanager-receivers" (
      let
        receivers = enabledCfg.services.prometheus.alertmanager.configuration.receivers;
        names = map (r: r.name) receivers;
        page = lib.lists.findFirst (r: r.name == "page") null receivers;
      in
      (
        names == [
          "drop"
          "notice"
          "page"
        ]
      )
      && page != null
      && lib.hasPrefix "https://ntfy.example.test/alerts?" (builtins.head page.webhook_configs).url
      && (builtins.head page.webhook_configs).send_resolved == false
      &&
        (builtins.head page.webhook_configs).http_config.authorization.credentials_file
        == "/run/credentials/alertmanager.service/ntfy-token"
    ) "receivers must be drop plus one ntfy webhook per configured receiver")

    # --- 4. Negative assertion --------------------------------------------------------
    (check "store/invalid-repeat-interval-fails" badRepeatFails
      "repeat_interval = \"5w\" must fail evaluation"
    )
  ];
  inherit render;
}
