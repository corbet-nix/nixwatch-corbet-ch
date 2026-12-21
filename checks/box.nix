# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/box.nix
#
# Eval-time tests for modules/box.nix (`nixwatch.box`), composed with
# modules/store.nix (`nixwatch.store`):
#   1. Disabled by default (and when the store is off): none of the box
#      units are defined.
#   2. Enabled (neutral fixtures): every unit, the exact TOML texts, the
#      nftables guard ExecStart, RequiresMountsFor, the fixed users,
#      LoadCredential entries and restartTriggers.
#   3. With `logs.receive = false` the unseal TOML carries no
#      log_forward_url; with no broker URL the tiles TOML and unit carry
#      no broker credential.
#   4. Negative assertions: logs.receive without logs.enable, a missing
#      cmqt package, a missing registry and a missing egress script all
#      fail forcing `system.build.toplevel.drvPath`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  storeModule,
  boxModule,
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

  stubPkg = name: pkgs.writeShellScriptBin name "#!/bin/sh\nexit 0\n";
  stubCmqt = stubPkg "cmqt";
  stubCgrf = stubPkg "cgrf";
  stubCprm = stubPkg "cprm";
  stubCmqtServer = stubPkg "cmqt-server";

  stubRegistry = pkgs.writeText "registry.json" "{}\n";
  stubEgress = builtins.toFile "egress-quota.sh" ''
    export state=@stateDir@ text=@textfileDir@ limit=@limitBytes@
    cat <<'NFT'
    @nftRules@
    NFT
  '';
  stubBoxMetrics = builtins.toFile "stub-box-metrics.sh" "#!/bin/sh\n";
  stubRead = builtins.toFile "o11y-read.sh" ''
    core=@coreutils@ curl=@curl@ vm=@vmUrl@ usage=@logsUsage@ helpers=@logsHelpers@ modes=@logsModes@
  '';
  stubLogsHelpers = builtins.toFile "o11y-read.logs.sh" ''
    helpers core=@coreutils@ curl=@curl@ gzip=@gzip@ vm=@vmUrl@ vl=@vlUrl@
  '';
  stubLogsModes = builtins.toFile "o11y-read.logmodes.sh" ''
    modes vl=@vlUrl@
  '';

  ntfyFixture = {
    url = "https://ntfy.example.test";
    tokenFile = "/run/secrets/ntfy-token";
    receivers = {
      page = {
        topic = "alerts";
        priority = 5;
      };
    };
    criticalReceiver = "page";
  };

  boxFixture = {
    enable = true;
    degradedQuery = "up == 0";
    registryFile = stubRegistry;
    packages = {
      cmqt = stubCmqt;
      cgrf = stubCgrf;
      cprm = stubCprm;
      cmqtServer = stubCmqtServer;
    };
    secretProviderUnits = [ "sec-provider.service" ];
    firewallAfterUnits = [ "fw.service" ];
    meshIntake = {
      listen = "2001:db8::1";
      afterUnits = [ "mesh-net.service" ];
    };
    logs = {
      enable = true;
      receive = true;
    };
    tiles = {
      enable = true;
      brokerUrl = "wss://broker.example.test/mqtt";
    };
    egress = {
      script = stubEgress;
      stateDir = "/var/lib/egress-quota";
      extraAfterUnits = [ "state-dirs.service" ];
    };
    boxMetrics = {
      enable = true;
      script = stubBoxMetrics;
    };
    readAccount = {
      enable = true;
      script = stubRead;
      logsHelpersScript = stubLogsHelpers;
      logsModesScript = stubLogsModes;
      authorizedKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDummy neutral" ];
    };
  };

  storeFixture = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
    };
  };

  withBox =
    bf:
    storeFixture
    // {
      nixwatch = {
        store = storeFixture.nixwatch.store;
        box = bf;
      };
    };

  evalBox =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        storeModule
        boxModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalBox extraConfig).system.build.toplevel.drvPath true)).success;

  check = name: ok: detail: { inherit name ok detail; };
  stripCtx = builtins.unsafeDiscardStringContext;
  has = needle: haystack: lib.hasInfix (stripCtx needle) (stripCtx haystack);
  txt = d: d.text;

  # 1. Disabled by default / store off
  disabledCfg = evalBox storeFixture;
  storeOffCfg = evalBox {
    nixwatch.box = boxFixture;
  };

  # 2. Enabled
  enabledCfg = evalBox (withBox (boxFixture));
  es = enabledCfg.systemd.services;

  # 3. Logs receive off, no broker URL, no mesh listen
  noLogsFixture = boxFixture // {
    meshIntake.listen = null;
    logs = {
      enable = false;
      receive = false;
    };
    tiles.brokerUrl = null;
  };
  noLogsCfg = evalBox (withBox (noLogsFixture));

  expectedUnsealLogs = ''
    listen = "[::]:9514"
    key_file = "/run/credentials/cmqt-unseal.service/key"
    rcvbuf = 8388608
    forward_url = "http://127.0.0.1:8429/influx/write"
    metrics_listen = "127.0.0.1:9515"
    log_forward_url = "http://127.0.0.1:9428/insert/jsonline?_stream_fields=host_name,unit,namespace,container&_msg_field=_msg&_time_field=_time"
  '';
  expectedUnsealNoLogs = ''
    listen = "[::]:9514"
    key_file = "/run/credentials/cmqt-unseal.service/key"
    rcvbuf = 8388608
    forward_url = "http://127.0.0.1:8429/influx/write"
    metrics_listen = "127.0.0.1:9515"
  '';
  expectedMesh = ''
    http_listen = "[2001:db8::1]:4318"
    tokens_file = "/run/credentials/cmqt-mesh-intake.service/tokens"
    key_file = "/run/credentials/cmqt-mesh-intake.service/key"
    target = "[::1]:9514"
    rate_pps = 200
    burst = 20
    datagram_format = 3
  '';
  expectedCmqtToml = ''
    dashboards_dir = "/var/lib/obs-board/dashboards"
    victoria_url = "http://127.0.0.1:8429"
    broker_host = "127.0.0.1"
    broker_port = 1883
    broker_url = "wss://broker.example.test/mqtt"
    broker_user = "box"
    broker_password_file = "/run/credentials/cmqt-server.service/tiles-mqtt-password"
    interval_s = 60
    prometheus_manifest = "/var/lib/obs-board/prometheus/manifest.json"
    degraded_query = 'up == 0'
  '';
  expectedCmqtTomlNoBroker = ''
    dashboards_dir = "/var/lib/obs-board/dashboards"
    victoria_url = "http://127.0.0.1:8429"
    broker_host = "127.0.0.1"
    broker_port = 1883
    interval_s = 60
    prometheus_manifest = "/var/lib/obs-board/prometheus/manifest.json"
    degraded_query = 'up == 0'
  '';

  boxUnits = [
    "cmqt-unseal"
    "cmqt-mesh-intake"
    "o11y-guard-nft"
    "obs-board-gen"
    "obs-board-gen-deploy"
    "cmqt-server"
    "egress-quota"
    "egress-quota-save"
    "nixdeploy-box-metrics"
  ];
  noBoxUnits = cfg: lib.all (u: !(cfg.systemd.services ? ${u})) boxUnits;
in
[
  # --- 1. Disabled by default ---------------------------------------------------
  (check "box/disabled-by-default" (
    noBoxUnits disabledCfg && !(disabledCfg.users.users ? victoriametrics)
  ) "with nixwatch.box disabled, none of the box units or fixed users are defined")

  (check "box/store-off-stays-off" (noBoxUnits storeOffCfg)
    "with nixwatch.store disabled, nixwatch.box must not activate"
  )

  # --- 2. Enabled -----------------------------------------------------------------
  (check "box/enabled-units-exist" (
    !(buildFails (withBox (boxFixture)))
    && lib.all (u: es ? ${u}) boxUnits
    && es ? alertmanager
    && es ? obs-ntfy-credentials
  ) "enabled box must define every runtime unit and build cleanly")

  (check "box/enabled-vm-options" (
    enabledCfg.nixwatch.store.vmFlushInterval == "30s"
    && lib.elem "-influxSkipSingleField" enabledCfg.services.victoriametrics.extraOptions
    && lib.elem "-inmemoryDataFlushInterval=30s" enabledCfg.services.victoriametrics.extraOptions
    && lib.hasSuffix "-obs-box-scrape.json" (
      stripCtx (builtins.head enabledCfg.services.victoriametrics.prometheusConfig.scrape_config_files)
    )
  ) "box must set the 30s flush interval, -influxSkipSingleField, and the box scrape file")

  (check "box/enabled-sysctl" (
    toString enabledCfg.boot.kernel.sysctl."net.core.rmem_max" == "8388608"
  ) "net.core.rmem_max must be raised to at least the unseal rcvbuf")

  (check "box/enabled-fixed-users-and-mounts" (
    enabledCfg.users.users.victoriametrics.isSystemUser
    && enabledCfg.users.users.victoriametrics.group == "victoriametrics"
    && enabledCfg.users.users.victorialogs.group == "victorialogs"
    && enabledCfg.users.users.alertmanager.group == "alertmanager"
    && enabledCfg.users.users.obs-board.group == "obs-board"
    && es.victoriametrics.serviceConfig.DynamicUser == false
    && es.victoriametrics.serviceConfig.User == "victoriametrics"
    && es.victoriametrics.unitConfig.RequiresMountsFor == "/var/lib/victoriametrics"
    && es.victorialogs.serviceConfig.DynamicUser == false
    && es.victorialogs.unitConfig.RequiresMountsFor == "/var/lib/victorialogs"
    && es.alertmanager.serviceConfig.DynamicUser == false
    && es.alertmanager.serviceConfig.User == "alertmanager"
  ) "victoriametrics, victorialogs and alertmanager must be fixed users with RequiresMountsFor")

  (check "box/enabled-victorialogs" (
    enabledCfg.services.victorialogs.enable == true
    && enabledCfg.services.victorialogs.listenAddress == "127.0.0.1:9428"
    && enabledCfg.services.victorialogs.stateDir == "victorialogs"
    &&
      enabledCfg.services.victorialogs.extraOptions == [
        "-retentionPeriod=1y"
        "-retention.maxDiskSpaceUsageBytes=8589934592"
      ]
  ) "VictoriaLogs must listen on loopback 9428 with the disk-bound retention")

  (check "box/enabled-unseal-unit" (
    let
      u = es.cmqt-unseal;
    in
    u.wantedBy == [ "multi-user.target" ]
    && lib.elem "network.target" u.after
    && lib.elem "victoriametrics.service" u.after
    && lib.elem "sec-provider.service" u.after
    && lib.elem "victorialogs.service" u.after
    && lib.elem "sec-provider.service" u.wants
    && u.unitConfig.ConditionPathExists == "/run/secrets/cmqt-relay.key"
    && u.serviceConfig.LoadCredential == "key:/run/secrets/cmqt-relay.key"
    && u.serviceConfig.DynamicUser == true
    && u.serviceConfig.Restart == "on-failure"
    &&
      stripCtx u.serviceConfig.ExecStart
      == "${stripCtx stubCmqt}/bin/cmqt unseal ${stripCtx (builtins.elemAt u.restartTriggers 1)}"
    && builtins.elemAt u.restartTriggers 0 == stubCmqt
    && txt (builtins.elemAt u.restartTriggers 1) == expectedUnsealLogs
  ) "cmqt-unseal ordering, credential, triggers and TOML text must match")

  (check "box/enabled-mesh-intake-unit" (
    let
      u = es.cmqt-mesh-intake;
    in
    lib.elem "mesh-net.service" u.after
    && lib.elem "cmqt-unseal.service" u.after
    && lib.elem "sec-provider.service" u.after
    && lib.elem "mesh-net.service" u.wants
    && lib.elem "sec-provider.service" u.wants
    &&
      u.unitConfig.ConditionPathExists == [
        "/run/secrets/cmqt-relay.key"
        "/run/secrets/relay-device-tokens"
      ]
    &&
      u.serviceConfig.LoadCredential == [
        "key:/run/secrets/cmqt-relay.key"
        "tokens:/run/secrets/relay-device-tokens"
      ]
    && u.serviceConfig.Restart == "always"
    && has "/bin/cmqt flush " u.serviceConfig.ExecStart
    && txt (builtins.elemAt u.restartTriggers 1) == expectedMesh
  ) "cmqt-mesh-intake ordering, credentials and TOML text must match")

  (check "box/enabled-guard-unit" (
    let
      u = es.o11y-guard-nft;
    in
    u.wantedBy == [ "multi-user.target" ]
    && u.after == [ "fw.service" ]
    && u.serviceConfig.Type == "oneshot"
    && u.serviceConfig.RemainAfterExit == true
    && lib.hasSuffix "-o11y-guard.nft" (stripCtx u.serviceConfig.ExecStart)
    && has "/bin/nft -f " u.serviceConfig.ExecStart
  ) "o11y-guard-nft must be ordered after the firewall unit and load the guard file")

  (check "box/enabled-board-generation" (
    let
      gen = es.obs-board-gen;
      deploy = es.obs-board-gen-deploy;
    in
    lib.elem "vmalert-main.service" gen.before
    && lib.elem "cmqt-server.service" gen.before
    && gen.serviceConfig.User == "obs-board"
    && gen.serviceConfig.StateDirectory == "obs-board"
    &&
      map stripCtx gen.serviceConfig.ExecStart == [
        "${pkgs.coreutils}/bin/rm -rf /var/lib/obs-board/dashboards"
        "${stripCtx stubCgrf}/bin/cgrf --registry /etc/obs-board/registry.json --out /var/lib/obs-board"
        "${stripCtx stubCprm}/bin/cprm --registry /etc/obs-board/registry.json --dashboards /var/lib/obs-board/dashboards --out /var/lib/obs-board"
      ]
    &&
      deploy.restartTriggers == [
        stubRegistry
        stubCgrf
        stubCprm
      ]
    &&
      lib.elem "/var/lib/obs-board/prometheus/rules/*.yml"
        enabledCfg.services.vmalert.instances.main.settings."rule"
    && lib.elem "obs-board-gen.service" es.vmalert-main.after
    && es.vmalert-main.wants == [ "obs-board-gen.service" ]
    && stripCtx enabledCfg.environment.etc."obs-board/registry.json".source == stripCtx stubRegistry
  ) "board generation units, vmalert rules and the registry file must match")

  (check "box/enabled-cmqt-server-and-toml" (
    let
      u = es.cmqt-server;
    in
    u.wantedBy == [ "multi-user.target" ]
    &&
      u.after == [
        "obs-board-gen.service"
        "victoriametrics.service"
      ]
    && u.unitConfig.ConditionPathExists == "/run/secrets/tiles-mqtt-password"
    && u.serviceConfig.LoadCredential == "tiles-mqtt-password:/run/secrets/tiles-mqtt-password"
    && u.serviceConfig.User == "obs-board"
    &&
      stripCtx u.serviceConfig.ExecStart
      == "${stripCtx stubCmqtServer}/bin/cmqt-server /etc/obs-board/cmqt.toml"
    && builtins.elemAt u.restartTriggers 0 == stubCmqtServer
    && enabledCfg.environment.etc."obs-board/cmqt.toml".text == expectedCmqtToml
  ) "cmqt-server must carry the broker credential and the exact cmqt.toml text")

  (check "box/enabled-secret-provider-ordering" (
    lib.elem "sec-provider.service" es.alertmanager.after
    && lib.elem "sec-provider.service" es.alertmanager.wants
    && es.obs-ntfy-credentials.after == [ "sec-provider.service" ]
    && es.obs-ntfy-credentials.wants == [ "sec-provider.service" ]
  ) "alertmanager and obs-ntfy-credentials must be ordered after the secret provider")

  (check "box/enabled-egress-units" (
    let
      q = es.egress-quota;
      save = es.egress-quota-save;
    in
    q.wantedBy == [ "multi-user.target" ]
    && lib.elem "state-dirs.service" q.after
    && lib.elem "fw.service" q.after
    && lib.elem "local-fs.target" q.after
    && q.unitConfig.RequiresMountsFor == "/var/lib/egress-quota"
    && has "modprobe nft_quota" q.serviceConfig.ExecStartPre
    && lib.hasSuffix "/bin/egress-quota load" (stripCtx q.serviceConfig.ExecStart)
    && lib.hasSuffix "/bin/egress-quota final" (stripCtx q.serviceConfig.ExecStop)
    && save.after == [ "egress-quota.service" ]
    && save.requires == [ "egress-quota.service" ]
    &&
      enabledCfg.systemd.timers.egress-quota-save.timerConfig == {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "5s";
      }
    &&
      enabledCfg.services.prometheus.exporters.node.extraFlags
      == [ "--collector.textfile.directory=/run/o11y-textfile" ]
    && lib.elem "d /run/o11y-textfile 0755 root root - -" enabledCfg.systemd.tmpfiles.rules
  ) "egress quota units, timer, textfile flag and tmpfiles rule must match")

  (check "box/enabled-box-metrics-units" (
    enabledCfg.systemd.timers.nixdeploy-box-metrics.wantedBy == [ "timers.target" ]
    &&
      enabledCfg.systemd.timers.nixdeploy-box-metrics.timerConfig == {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        AccuracySec = "10s";
      }
    &&
      enabledCfg.systemd.paths.nixdeploy-box-metrics.pathConfig == {
        PathChanged = "/var/lib/nixdeploy/converged-nixos.json";
        Unit = "nixdeploy-box-metrics.service";
      }
    && es.nixdeploy-box-metrics.serviceConfig.Type == "oneshot"
  ) "nixdeploy-box-metrics service, timer and path must match")

  (check "box/enabled-read-account" (
    let
      user = enabledCfg.users.users.o11yread;
      key = builtins.head user.openssh.authorizedKeys.keys;
    in
    user.isSystemUser
    && user.group == "o11yread"
    && stripCtx user.shell == stripCtx pkgs.bash
    && lib.hasPrefix ''restrict,command="'' key
    && has ''" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDummy neutral'' key
    && has "-o11y-read" key
  ) "the read account must force the reader script as its only command")

  # --- 3. Logs receive off ----------------------------------------------------------
  (check "box/no-log-receive-no-forward-url" (
    txt (builtins.elemAt noLogsCfg.systemd.services.cmqt-unseal.restartTriggers 1)
    == expectedUnsealNoLogs
    && !(has "log_forward_url" (
      txt (builtins.elemAt noLogsCfg.systemd.services.cmqt-unseal.restartTriggers 1)
    ))
    && !(lib.elem "victorialogs.service" noLogsCfg.systemd.services.cmqt-unseal.after)
  ) "with logs.receive off, cmqt-unseal.toml must not contain log_forward_url")

  (check "box/no-broker-url-no-credential" (
    noLogsCfg.environment.etc."obs-board/cmqt.toml".text == expectedCmqtTomlNoBroker
    && !(noLogsCfg.systemd.services.cmqt-server.serviceConfig ? LoadCredential)
    && !(noLogsCfg.systemd.services ? cmqt-mesh-intake)
    && noLogsCfg.services.victorialogs.enable == false
  ) "without brokerUrl, cmqt-server carries no credential and the plain cmqt.toml text")

  # --- 4. Negative assertions -------------------------------------------------------
  (check "box/receive-without-logs-fails" (buildFails (
    withBox (
      boxFixture
      // {
        logs = {
          enable = false;
          receive = true;
        };
      }
    )
  )) "logs.receive = true without logs.enable must fail evaluation")

  (check "box/missing-cmqt-package-fails" (buildFails (
    withBox (
      boxFixture
      // {
        packages.cmqt = null;
      }
    )
  )) "a missing packages.cmqt must fail evaluation")

  (check "box/missing-registry-fails" (buildFails (
    withBox (
      boxFixture
      // {
        registryFile = null;
      }
    )
  )) "a missing registryFile must fail evaluation")

  (check "box/missing-egress-script-fails" (buildFails (
    withBox (
      boxFixture
      // {
        egress.script = null;
      }
    )
  )) "egress.enable without a script must fail evaluation")

  (check "box/missing-read-logs-helpers-fails" (buildFails (
    withBox (
      boxFixture
      // {
        readAccount = boxFixture.readAccount // {
          logsHelpersScript = null;
        };
      }
    )
  )) "read account with logs but no helpers script must fail evaluation")
]
