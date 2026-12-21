# SPDX-License-Identifier: MIT OR Apache-2.0
# Observability store for a small host: VictoriaMetrics single, vmalert,
# Alertmanager (webhook to ntfy, rendered with ntfy's own message templates)
# and node_exporter. Ready-made components only, no own code. Generic on
# purpose: no site names, hosts or keys here -- everything specific is an
# option under `nixwatch.store`, set by the importing host. Everything
# listens on loopback; nothing here is public.
#
# Alerts go to the configured ntfy server (`ntfy.url`): one webhook receiver
# per topic (`ntfy.receivers`), every request authenticated with the
# publisher's access token (`ntfy.tokenFile`, a root-only file placed by the
# host). The topic names are not secret; the token is. Alertmanager starts
# without the token too (its sends then fail and count in
# alertmanager_notifications_failed_total), so a release converges and the
# health gate stays green.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.store;

  nt = cfg.ntfy;
  vmPort = 8429; # loopback only
  vmalertPort = 8880;
  alertmanagerPort = 9093;
  nodePort = 9100;

  toJSONFile = name: value: pkgs.writeText name (builtins.toJSON value);

  # ---------------------------------------------------------------- scrape drop lists (self jobs and probes)
  # A metric_relabel_config that drops every series whose name fully matches one of the given regexes.
  dropNames = names: {
    action = "drop";
    source_labels = [ "__name__" ];
    regex = lib.concatStringsSep "|" names;
  };
  # every VictoriaMetrics component: its command-line flags (one static series per flag), log line counters and Go GC pause buckets
  selfNoise = [
    "flag"
    "vm_log_messages_total"
    "go_gc_pauses_seconds_bucket"
  ];
  # VictoriaMetrics single: request/row histograms, per-scrape-pool bookkeeping and parser counters
  vmNoise = [
    "vm_.*_bucket"
    "vminsert_.*_bucket"
    "vmselect_.*_bucket"
    "vm_promscrape_(active_scrapers|config_changes_total|scrapers_started_total|scrapers_stopped_total|scrape_pool_targets|targets)"
    "vm_protoparser_.*"
  ];
  # vmalert: per-rule sample counts, firing and pending gauges (the ALERTS series carry them), bookkeeping, histograms
  vmalertNoise = [
    "vmalert_alerting_rules_last_evaluation_samples"
    "vmalert_recording_rules_last_evaluation_samples"
    "vmalert_alerts_firing"
    "vmalert_alerts_pending"
    "vmalert_iteration_interval_seconds"
    "vmalert_iteration_reset_total"
    "vmalert_group_rule_results_limit"
    "vmalert_.*_bucket"
    "vm_.*_bucket"
  ];
  # Alertmanager: its HTTP, silence, notification-log, dispatcher and cluster bookkeeping, every histogram, the Go
  # runtime. The notification counters exist once per integration it knows and are kept for the webhook only, the
  # one integration configured.
  alertmanagerNoise = [
    "alertmanager_(http|silences|nflog|cluster|dispatcher)_.*"
    "alertmanager_notification_latency_seconds.*"
    ".*_bucket"
    "go_.*"
    "promhttp_.*"
    "net_conntrack_.*"
  ];

  # ---------------------------------------------------------------- vmalert rules
  alert =
    name: expr: severity: summary: extra:
    {
      alert = name;
      inherit expr;
      labels = { inherit severity; };
      annotations = {
        inherit summary;
        description = summary;
      };
    }
    // extra;

  # host_name on the host's device-level rules (cfg.hostNames): the expression's result gets host_name = <device> where one of its labels holds a value that
  # names that device. Later labels win, so the most specific (k8s_node: the node a kube-state-metrics series describes) decides over the scraping pod's node.
  # A PromQL double-quoted string reads JSON's escapes, so builtins.toJSON quotes the arguments.
  keyOrder = [
    "instance"
    "host"
    "node"
    "k8s_node"
  ];
  orderedKeys = lib.sort (
    a: b:
    lib.lists.findFirstIndex (l: l == a.label) 99 keyOrder
    < lib.lists.findFirstIndex (l: l == b.label) 99 keyOrder
  ) cfg.hostNames.keys;
  # Before the k8s_node keys, a series that names its subject in k8s_node at all loses the host_name its scraping pod's node gave it: a node with no
  # registry row gets no host_name rather than another node's.
  setKey =
    e: k:
    ''label_replace(${e}, "host_name", ${builtins.toJSON k.host}, ${builtins.toJSON k.label}, ${builtins.toJSON (lib.escapeRegex k.value)})'';
  keysOf = label: lib.filter (k: k.label == label) orderedKeys;
  # Host-wide counters of a multi-tenant host (cfg.sharedHosts): on a shared host, swap and the OOM-kill counter are the host's, other tenants included, so those rules are not evaluated there.
  withoutSharedHosts =
    r:
    if cfg.sharedHosts.selector != "" && r ? alert && lib.elem r.alert cfg.sharedHosts.alerts then
      r
      // {
        expr = "(${r.expr}) unless on (instance) ${cfg.sharedHosts.selector}";
      }
    else
      r;
  withHostName =
    r0:
    let
      r = withoutSharedHosts r0;
    in
    if r ? alert && lib.elem r.alert cfg.hostNames.alerts then
      r
      // {
        expr = lib.foldl' setKey ''label_replace(${
          lib.foldl' setKey "(${r.expr})" (lib.filter (k: k.label != "k8s_node") orderedKeys)
        }, "host_name", "", "k8s_node", ".+")'' (keysOf "k8s_node");
      }
    else
      r;

  # Generic host rules; the host adds its own groups through extraRuleGroups.
  rules = {
    groups = [
      {
        name = "host-safety";
        rules = [
          # An OOM kill pages only under host memory pressure (MemAvailable below 10 %): a pod that hits its own cgroup limit moves the same counter but is no host
          # emergency. The warning is visible in vmalert and Alertmanager and never pages (only critical routes to ntfy).
          # node_vmstat_oom_kill also counts kills inside a cgroup at its own MemoryMax, so the host rule needs real host pressure: the lowest MemAvailable of the ten minutes under 5 %. The join is on
          # instance AND node: every host's node exporter scraped over loopback reports instance="127.0.0.1:9100", and `on (instance)` alone paired one host's kill with another's low memory.
          (alert "HostOOMKillsDetected"
            "rate(node_vmstat_oom_kill[10m]) > 0 and on (instance, node) (min_over_time((node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)[10m:1m]) < 0.05)"
            "critical"
            "{{ $labels.instance }} {{ $labels.node }} recorded an OOM kill within ten minutes while its available memory fell under 5 %."
            { }
          )
          (alert "PodOOMKilledInOwnLimit"
            "rate(node_vmstat_oom_kill[10m]) > 0 unless on (instance, node) (min_over_time((node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)[10m:1m]) < 0.05)"
            "warning"
            "{{ $labels.instance }} {{ $labels.node }} recorded an OOM kill within ten minutes without host memory pressure: a unit or pod hit its own memory limit (named in the node kernel log, oom_memcg)."
            { }
          )
          (alert "HostSwapLow"
            "(node_memory_SwapFree_bytes / node_memory_SwapTotal_bytes) < 0.15 and node_memory_SwapTotal_bytes > 0"
            "warning"
            "{{ $labels.instance }} has less than 15% swap free for fifteen minutes."
            { for = "15m"; }
          )
        ];
      }
      {
        name = "observability-self";
        rules = [
          # Instead of a read-only tripwire in the database: warn early, page when data is at risk.
          (alert "ObsDiskFill80"
            ''100 * (1 - node_filesystem_avail_bytes{instance="self",mountpoint="/"} / node_filesystem_size_bytes{instance="self",mountpoint="/"}) > 80''
            "critical"
            "The observability disk is above 80 % full."
            { for = "10m"; }
          )
          (alert "ObsTargetDown" ''up{job=~"obs-.*"} == 0'' "critical"
            "Scrape target {{ $labels.job }} of the observability stack is down."
            { for = "5m"; }
          )
          # The alert path itself. A dead vmalert or Alertmanager cannot page about itself: these rules are what an outside reader judges.
          # Sustained only: a restart of Alertmanager during a switch makes a few errors and must not page.
          (alert "ObsAlertSendErrors"
            ''increase(vmalert_alerts_send_errors_total{job="obs-vmalert"}[5m]) > 0''
            "critical"
            "vmalert keeps failing to hand alerts to Alertmanager (errors in every five minutes for a quarter of an hour)."
            { for = "15m"; }
          )
          (alert "ObsNotificationsFailing"
            ''increase(alertmanager_notifications_failed_total{job="obs-alertmanager"}[5m]) > 0''
            "critical"
            "Alertmanager keeps failing to deliver notifications to ntfy (failures in every five minutes for a quarter of an hour)."
            { for = "15m"; }
          )
          # vmalert's own heartbeat in the store: written at every evaluation, so its age tells whether rules are evaluated AND their results written
          {
            record = "obs:vmalert:evaluation_timestamp_seconds";
            expr = "vector(time())";
            labels = {
              job = "obs-vmalert";
              instance = "self";
            };
          }
        ];
      }
    ]
    ++ cfg.extraRuleGroups;
  };
  renderedRules = {
    groups = map (g: g // { rules = map withHostName g.rules; }) rules.groups;
  };

  # ntfy renders the webhook body with its own Go template: title "<status> <alertname>", one line per alert, its description, or its summary where it has none.
  # The priority is the receiver's (ntfy.receivers).
  ntfyTemplate =
    priority:
    "tpl=yes&title=%7B%7B.status%7D%7D%20%7B%7B.commonLabels.alertname%7D%7D&message=%7B%7Brange%20.alerts%7D%7D%7B%7Bor%20.annotations.description%20.annotations.summary%7D%7D%0A%7B%7Bend%7D%7D&priority=${toString priority}";
  # the token as Alertmanager reads it: a systemd credential of its unit (LoadCredential below), re-read on every request
  tokenCredential = "/run/credentials/alertmanager.service/ntfy-token";
  # The notification log must outlive the longest repeat_interval: a firing alert whose last notification fell out of the log
  # (Alertmanager's --data.retention, default 120h) is sent again at the next group_interval, so a long reminder would repeat too often.
  # The retention is derived from the routes (root and every nested route), one day above the longest, never below the default: a retention of history, not a limit.
  rootRepeat = "24h";
  hoursOf =
    d:
    let
      m = builtins.match "([0-9]+)([dhm])" d;
      n = lib.toInt (lib.elemAt m 0);
      u = lib.elemAt m 1;
    in
    assert lib.assertMsg (
      m != null
    ) "nixwatch.store: repeat_interval \"${d}\" is not <n>d, <n>h or <n>m";
    if u == "d" then
      n * 24
    else if u == "h" then
      n
    else
      (n + 59) / 60;
  repeatsOf =
    rs:
    lib.concatMap (
      r: lib.optional (r ? repeat_interval) r.repeat_interval ++ repeatsOf (r.routes or [ ])
    ) rs;
  longestRepeatHours = lib.foldl' lib.max (hoursOf rootRepeat) (
    map hoursOf (repeatsOf cfg.extraAlertRoutes)
  );
  notificationLogHours = lib.max 120 (longestRepeatHours + 24);
  ntfyReceiver = name: r: {
    inherit name;
    # no "resolved" messages; a firing alert reminds at the route's repeat_interval
    webhook_configs = [
      {
        url = "${nt.url}/${r.topic}?${ntfyTemplate r.priority}";
        send_resolved = false;
        http_config.authorization = {
          type = "Bearer";
          credentials_file = tokenCredential;
        };
      }
    ];
  };
in
{
  options.nixwatch.store = {
    enable = lib.mkEnableOption "the observability stack";
    retention = lib.mkOption {
      type = lib.types.str;
      default = "30d";
      description = "VictoriaMetrics retention period.";
    };
    ntfy = {
      url = lib.mkOption {
        type = lib.types.str;
        description = "The ntfy server alerts are published to.";
      };
      tokenFile = lib.mkOption {
        type = lib.types.str;
        description = "Root-only file holding the publisher's ntfy access token (tk_...), placed by the host; never a Nix value. Absent: Alertmanager runs and its sends fail.";
      };
      receivers = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              topic = lib.mkOption {
                type = lib.types.str;
                description = "The ntfy topic.";
              };
              priority = lib.mkOption {
                type = lib.types.ints.between 1 5;
                default = 3;
                description = "ntfy priority of the messages (5 = urgent).";
              };
            };
          }
        );
        default = { };
        description = "Alertmanager receivers, one per ntfy topic, by receiver name (routes name them; `drop` is always there).";
      };
      criticalReceiver = lib.mkOption {
        type = lib.types.str;
        description = "Receiver of every severity=\"critical\" alert no earlier route took.";
      };
      warningReceiver = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Receiver of every severity=\"warning\" alert no earlier route took (null: dropped).";
      };
    };
    extraRuleGroups = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "More vmalert rule groups.";
    };
    vmFlushInterval = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "VictoriaMetrics -inmemoryDataFlushInterval (null = its default of 5 s). A longer interval aggregates writes on a disk with an IOPS budget.";
    };
    paging.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        false = this Alertmanager no longer sends critical alerts to ntfy (they go to the empty receiver; vmalert still evaluates and Alertmanager still shows them).
        Set on the host that hands paging to another stack.
      '';
    };
    extraAlertRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Alertmanager routes placed before the severity routes (critical, warning). Receivers: drop and the names of ntfy.receivers.";
    };
    inhibitRules = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Alertmanager inhibit_rules (source_matchers, target_matchers, equal).";
    };
    sharedHosts = {
      alerts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Host-wide rules (swap, OOM kills) that are not evaluated on multi-tenant hosts, whose such counters are the shared host's.";
      };
      selector = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "A series selector whose `instance` values are the multi-tenant hosts (empty: none).";
      };
    };
    hostNames = {
      keys = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "{label, value, host}: a series whose `label` equals `value` belongs to device `host` (the rules in `alerts` get host_name from it).";
      };
      alerts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Alert names (of any group) about one device whose results get the host_name label from `keys`.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # ---------------------------------------------------------------- VictoriaMetrics single
    services.victoriametrics = {
      enable = true;
      listenAddress = "127.0.0.1:${toString vmPort}";
      retentionPeriod = cfg.retention;
      stateDir = "victoriametrics";
      extraOptions = [
        # No memory, cache or concurrency caps: the store runs at VictoriaMetrics' defaults (caches up to 60 % of the RAM, two
        # query slots per CPU); tight caps make vmalert's evaluations wait and fail.
        "-search.maxQueueDuration=60s"
        # The time a query waits in that queue counts against its own timeout, so the query timeout is longer than the queue wait.
        "-search.maxQueryDuration=90s"
      ]
      ++ lib.optional (cfg.vmFlushInterval != null) "-inmemoryDataFlushInterval=${cfg.vmFlushInterval}";
      prometheusConfig = {
        global.scrape_interval = "30s";
        # The self jobs carry families no rule and no reader uses; they are dropped at the scrape (drop lists, not keep lists: a rule that starts reading a
        # family nobody listed still finds it).
        # Kept on purpose: up, process_*, go_sched_latencies_seconds_bucket, vm_available_memory_bytes (the generated vmagent/vmalert rules read them),
        # the vm_rows/data/cache/slow/concurrent families (the budget of the store) and vmalert_alerting_rules_last_evaluation_series_fetched
        # (0 = a rule that reads no data).
        scrape_configs = [
          {
            job_name = "obs-vm";
            scrape_interval = "60s";
            static_configs = [
              {
                targets = [ "127.0.0.1:${toString vmPort}" ];
                labels.instance = "self";
              }
            ];
            metric_relabel_configs = [
              (dropNames selfNoise)
              (dropNames vmNoise)
            ];
          }
          {
            job_name = "obs-vmalert";
            scrape_interval = "60s";
            static_configs = [
              {
                targets = [ "127.0.0.1:${toString vmalertPort}" ];
                labels.instance = "self";
              }
            ];
            metric_relabel_configs = [
              (dropNames selfNoise)
              (dropNames vmalertNoise)
              # the iteration summary keeps its 0.99 quantile, _sum and _count
              {
                action = "drop";
                source_labels = [
                  "__name__"
                  "quantile"
                ];
                regex = "vmalert_iteration_duration_seconds;(0\\.5|0\\.9|0\\.97|1)";
              }
            ];
          }
          # Alertmanager: its health and its delivery counters (the alert path, observability-self below)
          {
            job_name = "obs-alertmanager";
            scrape_interval = "60s";
            static_configs = [
              {
                targets = [ "127.0.0.1:${toString alertmanagerPort}" ];
                labels.instance = "self";
              }
            ];
            metric_relabel_configs = [
              (dropNames alertmanagerNoise)
              {
                action = "drop";
                "if" = ''{__name__=~"alertmanager_notification.*", integration!="webhook"}'';
              }
            ];
          }
        ]
        ++ [
          {
            job_name = "obs-node";
            static_configs = [
              {
                targets = [ "127.0.0.1:${toString nodePort}" ];
                labels.instance = "self";
              }
            ];
          }
        ];
      };
    };

    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = nodePort;
      enabledCollectors = [ ];
      disabledCollectors = [
        "arp"
        "bcache"
        "bonding"
        "conntrack"
        "entropy"
        "hwmon"
        "infiniband"
        "ipvs"
        "nfs"
        "nfsd"
        "nvme"
        "powersupplyclass"
        "rapl"
        "schedstat"
        "tapestats"
        "thermal_zone"
        "xfs"
        "zfs"
      ];
    };

    # ---------------------------------------------------------------- vmalert -> Alertmanager -> ntfy
    services.vmalert.instances.main = {
      enable = true;
      settings = {
        "datasource.url" = "http://127.0.0.1:${toString vmPort}";
        "remoteWrite.url" = "http://127.0.0.1:${toString vmPort}";
        "remoteRead.url" = "http://127.0.0.1:${toString vmPort}";
        "notifier.url" = [ "http://127.0.0.1:${toString alertmanagerPort}" ];
        "httpListenAddr" = "127.0.0.1:${toString vmalertPort}";
        # 60 s, not 30 s: on a small host vmalert is the heaviest steady query source; every rule keeps its own `for` and rate window, so paging latency grows by at most one tick.
        "evaluationInterval" = "60s";
        "rule" = [ "${toJSONFile "obs-rules.yaml" renderedRules}" ];
      };
    };

    # ntfy renders the Alertmanager webhook JSON with its own templates. Routing: extraAlertRoutes (the host's policy), then critical -> criticalReceiver,
    # warning -> warningReceiver, everything else dropped. A firing alert reminds once a day.
    services.prometheus.alertmanager = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = alertmanagerPort;
      checkConfig = false; # the token (credentials_file) only exists at runtime
      extraFlags = [
        "--cluster.listen-address="
        "--data.retention=${toString notificationLogHours}h"
      ];
      configuration = {
        route = {
          receiver = "drop";
          group_by = [
            "alertname"
            "instance"
          ];
          group_wait = "30s";
          group_interval = "5m";
          repeat_interval = rootRepeat;
          routes =
            cfg.extraAlertRoutes
            ++ [
              {
                matchers = [ ''severity="critical"'' ];
                receiver = if cfg.paging.enable then nt.criticalReceiver else "drop";
              }
            ]
            ++ lib.optional (nt.warningReceiver != null) {
              matchers = [ ''severity="warning"'' ];
              receiver = if cfg.paging.enable then nt.warningReceiver else "drop";
            };
        };
        inhibit_rules = cfg.inhibitRules;
        receivers = [ { name = "drop"; } ] ++ lib.mapAttrsToList ntfyReceiver nt.receivers;
      };
    };
    # The token as a credential of Alertmanager's unit. LoadCredential refuses a missing source, so this unit always leaves a file: the token, or an empty file while
    # the host has not placed it yet (the sends then fail with 401/403 and count as failed notifications; the host restarts this unit and Alertmanager when it places the token).
    systemd.services.obs-ntfy-credentials = {
      description = "Hand the ntfy access token to Alertmanager";
      before = [ "alertmanager.service" ];
      requiredBy = [ "alertmanager.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "obs";
        RuntimeDirectoryPreserve = true;
        UMask = "0077";
      };
      script = ''
        if [ -s ${lib.escapeShellArg nt.tokenFile} ]; then
          install -m 0400 ${lib.escapeShellArg nt.tokenFile} /run/obs/ntfy-token
        else
          echo "no ntfy token at ${nt.tokenFile} yet: Alertmanager's sends fail until it is placed" >&2
          : > /run/obs/ntfy-token
        fi
      '';
    };
    systemd.services.alertmanager = {
      serviceConfig.LoadCredential = [ "ntfy-token:/run/obs/ntfy-token" ];
      restartTriggers = [ config.systemd.services.obs-ntfy-credentials.script ];
    };

  };
}
