# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/foveal-collection.nix
#
# Pure, operator-agnostic OpenTelemetry Collector configuration builders for foveal telemetry
# collection:
#
#   policy      a collection policy attrset describing the floor metric names, `le` bucket
#               restrictions (`le_keep`), per-job filters (`job_keep`), exempt jobs
#               (`keep_all_jobs`), and required `node_exporter_collectors`.
#   periphery   ordinary scrape jobs on a slow interval (default 30 s).
#   focus       one fast job (default 1 s) driven by HTTP service discovery that selects the
#               node_exporter collectors of subsystems currently in focus, rewriting target
#               address, `job`, and `instance` back to the local periphery target so fast
#               samples continue the same series. Its pipeline drops `up` and `scrape_*`
#               synthetic series so a fast timeout never overwrites periphery liveness.
#   cpu         `node_cpu_seconds_total` is aggregated across CPUs per mode (keeping all modes).
#   logs        optional journald and/or Kubernetes pod log receivers routed exclusively to the
#               relay (or relay -> box failover) exporter.
#
# Completely pure: reads no files from disk and embeds no operator hostnames, addresses, or paths.
{ lib }:
{
  policy,
  baseDeny ? [
    "go_.*"
    "process_.*"
    "node_scrape_.*"
    ".*_bucket"
    "container_blkio_device_usage_total"
    "container_fs_.*"
    "container_tasks_state"
    "container_memory_failures_total"
    "node_zfs_zpool_dataset_zil_.*"
    "zot_repo_.*"
  ],
  cuts ? {
    apiserver-sum-count = {
      enable = false;
      deny = [ "(apiserver|etcd|workqueue)_.*_(sum|count)" ];
    };
    ksm-metadata = {
      enable = false;
      deny = [ "kube_.*_(created|labels|annotations|info)" ];
    };
  },
}:
rec {
  inherit policy baseDeny cuts;

  # node_exporter collectors per attention subsystem.
  collectors = {
    cpu = [
      "cpu"
      "loadavg"
    ];
    memory = [
      "meminfo"
      "vmstat"
    ];
    disk-io = [
      "diskstats"
      "pressure"
    ]; # `pressure` carries the PSI series used for I/O stall alerts
    disk-space = [ "filesystem" ]; # walks every mount: uses a slower focus interval below
    network = [
      "netdev"
      "netstat"
    ];
  };

  # ---------------------------------------------------------------- the policy

  # Drop the series of `names` unless `label` matches `re`. Prometheus relabelling has no
  # negative match: mark the keepers, drop the unmarked, remove the mark.
  dropUnless = names: label: re: [
    {
      action = "replace";
      source_labels = [
        "__name__"
        label
      ];
      regex = "(?:${names});(?:${re})";
      target_label = "__tmp_keep";
      replacement = "1";
    }
    {
      action = "drop";
      source_labels = [
        "__name__"
        "__tmp_keep"
      ];
      regex = "(?:${names});";
    }
    {
      action = "labeldrop";
      regex = "__tmp_keep";
    }
  ];

  # One dropUnless per distinct restriction (names sharing it joined), in a stable order.
  restrict =
    label: attrs:
    let
      groups = lib.groupBy (n: attrs.${n}) (lib.attrNames attrs);
    in
    lib.concatMap (re: dropUnless (lib.concatMapStringsSep "|" lib.escapeRegex groups.${re}) label re) (
      lib.attrNames groups
    );

  # Policy floor resolution per job:
  # - "floor" sends only the policy's floor names (plus matching `le` restrictions).
  # - "full" sends everything a target exposes except the deny-list, with the policy floor
  #   always exempt from the deny-list.
  # A `job_keep` value is an RE2 alternation ("a|b|(?:re)"); Nix matches POSIX ERE, so
  # non-capturing groups become plain groups (an unsupported expression fails evaluation).
  jobMatches = re: job: builtins.match (lib.replaceStrings [ "(?:" ] [ "(" ] re) job != null;

  namesFor =
    job:
    lib.filter (
      n: job == null || !((policy.job_keep or { }) ? ${n}) || jobMatches policy.job_keep.${n} job
    ) policy.metrics;

  # A histogram's buckets become a data point in the Collector's Prometheus receiver only
  # together with its `_count` (and `_sum` rides along): every kept `X_bucket` also keeps
  # `X_count` and `X_sum`.
  withHistogramParts =
    names:
    lib.unique (
      names
      ++ lib.concatMap (
        n:
        lib.optionals (lib.hasSuffix "_bucket" n) (
          let
            stem = lib.removeSuffix "_bucket" n;
          in
          [
            "${stem}_count"
            "${stem}_sum"
          ]
        )
      ) names
    );

  floorRegex = job: lib.concatMapStringsSep "|" lib.escapeRegex (withHistogramParts (namesFor job));

  # ---------------------------------------------------------------- deny-list & curation

  # Active deny-list: `baseDeny` plus any enabled named entries in `cuts`.
  deny = baseDeny ++ lib.concatMap (c: c.deny) (lib.filter (c: c.enable) (lib.attrValues cuts));
  denyRegex = lib.concatStringsSep "|" deny;

  # The metric_relabel_configs every scrape job starts with.
  # - "full": mark the floor, drop the deny-list unless marked, unmark, then apply `le` restrictions.
  # - "floor" (or a `floorOnly = true` job duplicating another job's registry): keep the floor only.
  fullCuration =
    job:
    [
      {
        action = "replace";
        source_labels = [ "__name__" ];
        regex = floorRegex job;
        target_label = "__tmp_floor";
        replacement = "1";
      }
      {
        action = "drop";
        source_labels = [
          "__name__"
          "__tmp_floor"
        ];
        regex = "(?:${denyRegex});";
      }
      {
        action = "labeldrop";
        regex = "__tmp_floor";
      }
    ]
    ++ restrict "le" (lib.filterAttrs (n: _: lib.elem n (namesFor job)) (policy.le_keep or { }));

  floorCuration =
    job:
    [
      {
        action = "keep";
        source_labels = [ "__name__" ];
        regex = floorRegex job;
      }
    ]
    ++ restrict "le" (lib.filterAttrs (n: _: lib.elem n (namesFor job)) (policy.le_keep or { }));

  # Jobs listed in `policy.keep_all_jobs` bypass curation at every collection level.
  # `jobLabel` and `floorOnly` are internal curation hints and are stripped from the output job.
  keepAllJobs = policy.keep_all_jobs or { };
  withCuration =
    collection: extra: job:
    let
      jobName = if job ? jobLabel then job.jobLabel else job.job_name;
    in
    builtins.removeAttrs job [
      "jobLabel"
      "floorOnly"
    ]
    // {
      metric_relabel_configs =
        (
          if jobName != null && keepAllJobs ? ${jobName} then
            [ ]
          else if collection == "floor" || (job.floorOnly or false) then
            floorCuration jobName
          else
            fullCuration jobName
        )
        ++ (job.metric_relabel_configs or [ ])
        ++ extra;
    };

  # ---------------------------------------------------------------- node_exporter collectors

  # `systemd` (needs a unit allow-list) and `textfile` (needs a directory) remain per-host opt-ins.
  nodeCollectors = lib.subtractLists [
    "systemd"
    "textfile"
  ] (policy.node_exporter_collectors or [ ]);

  # Mapping from `node_*` metric prefix to node_exporter collector name (first match wins;
  # "" denotes the exporter's own built-in metrics).
  collectorPrefixes = [
    [
      "node_cpu_"
      "cpu"
    ]
    [
      "node_memory_"
      "meminfo"
    ]
    [
      "node_filesystem_"
      "filesystem"
    ]
    [
      "node_network_"
      "netdev"
    ]
    [
      "node_pressure_"
      "pressure"
    ]
    [
      "node_vmstat_"
      "vmstat"
    ]
    [
      "node_edac_"
      "edac"
    ]
    [
      "node_md_"
      "mdadm"
    ]
    [
      "node_load"
      "loadavg"
    ]
    [
      "node_time_"
      "time"
    ]
    [
      "node_timex_"
      "timex"
    ]
    [
      "node_disk_"
      "diskstats"
    ]
    [
      "node_hwmon_"
      "hwmon"
    ]
    [
      "node_boot_time_"
      "stat"
    ]
    [
      "node_context_switches_"
      "stat"
    ]
    [
      "node_forks_"
      "stat"
    ]
    [
      "node_intr_"
      "stat"
    ]
    [
      "node_procs_"
      "stat"
    ]
    [
      "node_filefd_"
      "filefd"
    ]
    [
      "node_systemd_"
      "systemd"
    ]
    [
      "node_nf_conntrack_"
      "conntrack"
    ]
    [
      "node_textfile_"
      "textfile"
    ]
    [
      "node_thermal_zone_"
      "thermal_zone"
    ]
    [
      "node_zfs_"
      "zfs"
    ]
    [
      "node_netstat_"
      "netstat"
    ]
    [
      "node_sockstat_"
      "sockstat"
    ]
    [
      "node_uname_"
      "uname"
    ]
    [
      "node_os_"
      "os"
    ]
    [
      "node_exporter_"
      ""
    ]
    [
      "node_scrape_"
      ""
    ]
  ];

  collectorOf =
    n:
    let
      m = lib.findFirst (p: lib.hasPrefix (builtins.elemAt p 0) n) null collectorPrefixes;
    in
    if m == null then null else builtins.elemAt m 1;

  collectorsOfNames =
    names:
    lib.filter (c: c != null && c != "") (
      lib.unique (map collectorOf (lib.filter (lib.hasPrefix "node_") names))
    );

  # Exact collectors needed by the policy's names for `job` (excluding per-host opt-ins),
  # and the vmstat field regex they read.
  jobCollectors =
    job:
    lib.subtractLists [
      "systemd"
      "textfile"
    ] (collectorsOfNames (namesFor job));

  vmstatFields =
    job:
    "^(${lib.concatStringsSep "|" (map (lib.removePrefix "node_vmstat_") (lib.filter (lib.hasPrefix "node_vmstat_") (namesFor job)))})$";

  # Every collector referenced by any focus subsystem.
  focusCollectors = lib.unique (lib.concatLists (lib.attrValues collectors));

  # Narrow focus subsystems to the collectors enabled on a given host's exporter: requesting
  # a disabled collector in `collect[]` fails the scrape with HTTP 400.
  subsystemsFor =
    enabled:
    lib.filterAttrs (_: cs: cs != [ ]) (
      lib.mapAttrs (_: lib.filter (c: lib.elem c enabled)) collectors
    );

  # ---------------------------------------------------------------- jobs

  # Slow periphery scrape job over a static target.
  peripheryJob =
    {
      name ? "node-exporter",
      address,
      labels ? { },
      interval ? "30s",
    }:
    {
      job_name = name;
      scrape_interval = interval;
      static_configs = [
        {
          targets = [ address ];
          inherit labels;
        }
      ];
    };

  # Scrape interval overrides per subsystem where the default focus interval is too aggressive.
  intervals = {
    disk-space = "10s";
  };

  # Fast focus job driven by device-level HTTP SD (`<discoveryUrl>/<device>`).
  # The discovery answer supplies target groups labelled `subsystem` and `collector`.
  # Relabelling converts `collector` into `__param_collect[]`, applies per-subsystem intervals,
  # rewrites `__address__` / `job` / `instance` back to the local periphery target so the
  # discovery endpoint can never redirect scrapes elsewhere, copies static labels, and drops
  # `subsystem` and `collector`.
  focusJobs =
    {
      device,
      discoveryUrl,
      tokenFile, # file holding the device's bearer token
      address, # local exporter address, e.g. "127.0.0.1:9100"
      jobName ? "node-exporter", # periphery job name preserved in `job`
      instance ? address, # value preserved in `instance`
      labels ? { }, # static labels repeated from the periphery target
      subsystems ? collectors, # subsystem -> collector list (narrow with `subsystemsFor`)
      interval ? "1s",
      refresh ? "15s",
    }:
    let
      usedCollectors = lib.unique (lib.concatLists (lib.attrValues subsystems));
      perSub = lib.filterAttrs (sub: _: (intervals.${sub} or interval) != interval) subsystems;
    in
    [
      {
        job_name = "focus";
        jobLabel = jobName;
        scrape_interval = interval;
        scrape_timeout = interval; # drop slow scrapes instead of queueing them
        http_sd_configs = [
          {
            url = "${discoveryUrl}/${device}";
            refresh_interval = refresh;
            authorization = {
              type = "Bearer";
              credentials_file = tokenFile;
            };
          }
        ];
        relabel_configs = [
          {
            action = "keep";
            source_labels = [ "collector" ];
            regex = lib.concatStringsSep "|" usedCollectors;
          }
          {
            action = "replace";
            source_labels = [ "collector" ];
            target_label = "__param_collect[]";
          }
        ]
        ++ lib.concatMap (sub: [
          {
            action = "replace";
            source_labels = [ "subsystem" ];
            regex = sub;
            target_label = "__scrape_interval__";
            replacement = intervals.${sub};
          }
          {
            action = "replace";
            source_labels = [ "subsystem" ];
            regex = sub;
            target_label = "__scrape_timeout__";
            replacement = intervals.${sub};
          }
        ]) (lib.attrNames perSub)
        ++ [
          {
            action = "replace";
            target_label = "__address__";
            replacement = address;
          }
          {
            action = "replace";
            target_label = "job";
            replacement = jobName;
          }
          {
            action = "replace";
            target_label = "instance";
            replacement = instance;
          }
        ]
        ++ lib.mapAttrsToList (k: v: {
          action = "replace";
          target_label = k;
          replacement = v;
        }) labels
        ++ [
          {
            action = "labeldrop";
            regex = "subsystem|collector";
          }
        ];
      }
    ];

  # ---------------------------------------------------------------- processors and exporters

  relayExporterName = "otlp_http/relay";
  boxExporterName = "otlp_http/box";

  # OTLP/HTTP exporter (protobuf, gzip, bearer authorization via environment variable reference
  # so no secret is written to the rendered config or store).
  relayExporter =
    {
      endpoint,
      authorization ? "\${env:OTLP_AUTHORIZATION}",
      storage ? null,
    }:
    {
      inherit endpoint;
      encoding = "proto";
      compression = "gzip";
      headers.Authorization = authorization;
      sending_queue = {
        enabled = true;
        queue_size = 64;
      }
      // lib.optionalAttrs (storage != null) { inherit storage; };
      retry_on_failure.enabled = true;
    };

  # Builds `{ exporter; fallbackExporter; }` for `collectorConfig`:
  # - Without `fallbackEndpoint`: the primary relay exporter keeps its queue and retry.
  # - With `fallbackEndpoint`: the primary exporter disables queue and retry so failures return
  #   immediately to the failover connector, while `fallbackExporter` keeps queue, retry, and
  #   optional persistent `storage`.
  senders =
    {
      endpoint,
      fallbackEndpoint ? null,
      authorization ? "\${env:OTLP_AUTHORIZATION}",
      storage ? null,
    }:
    if fallbackEndpoint == null then
      {
        exporter = relayExporter { inherit endpoint authorization storage; };
        fallbackExporter = null;
      }
    else
      {
        exporter =
          builtins.removeAttrs (relayExporter { inherit endpoint authorization; }) [
            "sending_queue"
            "retry_on_failure"
          ]
          // {
            sending_queue.enabled = false;
            retry_on_failure.enabled = false;
          };
        fallbackExporter = relayExporter {
          endpoint = fallbackEndpoint;
          inherit authorization storage;
        };
      };

  # Interval at which the failover connector retries the primary relay exporter.
  failoverRetry = "30s";

  # Resource attribute normalization: map `service.name` / `service.instance.id` onto `job` and
  # `instance`, then remove the originals and high-churn target metadata (`k8s.*`, `server.*`,
  # `url.scheme`, `net.*`).
  resourceProcessor.attributes = [
    {
      key = "job";
      from_attribute = "service.name";
      action = "upsert";
    }
    {
      key = "instance";
      from_attribute = "service.instance.id";
      action = "upsert";
    }
    {
      key = "service.name";
      action = "delete";
    }
    {
      key = "service.instance.id";
      action = "delete";
    }
    {
      pattern = "^(k8s\\..*|server\\..*|url\\.scheme|net\\..*)$";
      action = "delete";
    }
  ];

  # Sum `node_cpu_seconds_total` across CPUs per mode (keeping all modes and `keep` labels).
  cpuTransform = keep: {
    include = "node_cpu_seconds_total";
    match_type = "strict";
    action = "update";
    operations = [
      {
        action = "aggregate_labels";
        label_set = [ "mode" ] ++ keep;
        aggregation_type = "sum";
      }
    ];
  };

  # Synthetic series Prometheus appends after `metric_relabel_configs` (so curation cannot drop them).
  synthetic = [
    "up"
    "scrape_duration_seconds"
    "scrape_samples_scraped"
    "scrape_samples_post_metric_relabeling"
    "scrape_series_added"
  ];

  # Escape a regex for embedding inside an OTTL string literal (backslashes doubled).
  ottlRegex = re: lib.replaceStrings [ "\\" ] [ "\\\\" ] re;
  ottlNames = names: ottlRegex "^(${lib.concatMapStringsSep "|" lib.escapeRegex names})$";

  # In "floor" mode, drop synthetic scrape series not referenced by the policy (except `up`,
  # which always stays for liveness, and jobs listed in `keep_all_jobs`).
  peripheryDrops =
    let
      unread = lib.subtractLists policy.metrics synthetic;
      keepAll = lib.concatMapStringsSep "|" lib.escapeRegex (lib.attrNames keepAllJobs);
      notKeepAll = lib.optionalString (
        keepAll != ""
      ) ''and not IsMatch(resource.attributes["service.name"], "${ottlRegex "^(?:${keepAll})$"}")'';
    in
    lib.optional (
      unread != [ ]
    ) ''IsMatch(metric.name, "${ottlNames (lib.remove "up" unread)}")${notKeepAll}'';

  filterProcessor = conditions: {
    error_mode = "ignore";
    metric_conditions = [
      {
        context = "metric";
        inherit conditions;
      }
    ];
  };

  # Edge-side matching for OTLP-pushed metrics before downstream sanitization turns characters
  # outside `[A-Za-z0-9_:]` into `_` and expands histograms into `_bucket`/`_count`/`_sum`.
  otlpEdge = re: lib.replaceStrings [ "_" ] [ "[^A-Za-z0-9:]" ] re;

  otlpFloor =
    let
      stem =
        n:
        lib.foldl' (acc: sfx: if acc == null && lib.hasSuffix sfx n then lib.removeSuffix sfx n else acc)
          null
          [
            "_bucket"
            "_count"
            "_sum"
          ];
      names = lib.unique (policy.metrics ++ lib.filter (x: x != null) (map stem policy.metrics));
    in
    "^(${lib.concatMapStringsSep "|" (n: otlpEdge (lib.escapeRegex n)) names})$";

  otlpDeny = "^(${otlpEdge denyRegex})$";

  # ---------------------------------------------------------------- logs

  isLogsPipeline = name: name == "logs" || lib.hasPrefix "logs/" name;
  failoverName = {
    metrics = "failover/metrics";
    logs = "failover/logs";
  };

  # Invariant check: every logs pipeline exports exclusively to the relay exporter, the box
  # fallback exporter, or the logs failover connector.
  logsToRelayOnly =
    config:
    lib.all (
      n:
      lib.elem (config.service.pipelines.${n}.exporters or [ ]) [
        [ relayExporterName ]
        [ boxExporterName ]
        [ failoverName.logs ]
      ]
    ) (lib.filter isLogsPipeline (lib.attrNames (config.service.pipelines or { })));

  # Map syslog PRIORITY strings onto the five base OTLP severity levels.
  journalSeverity = {
    fatal = "0";
    error = [
      "1"
      "2"
      "3"
    ];
    warn = "4";
    info = [
      "5"
      "6"
    ];
    debug = "7";
  };

  # Journal fields retained as log record attributes; other journal metadata is dropped.
  journalKeep = [
    "PRIORITY"
    "_SYSTEMD_UNIT"
    "SYSLOG_IDENTIFIER"
    "_PID"
    "_HOSTNAME"
  ];

  # Journald receiver: parse syslog PRIORITY, set `resource.job = "journald"`, copy unit name
  # (collapsing per-login `session-<n>.scope` into `session.scope` to bound stream cardinality
  # while preserving the exact unit in `attributes._SYSTEMD_UNIT`), keep selected fields, and
  # promote `MESSAGE` to the record body.
  journaldReceiver =
    storage:
    {
      priority = "info";
      start_at = "end";
      convert_message_bytes = true;
      operators = [
        {
          type = "severity_parser";
          "if" = ''"PRIORITY" in body'';
          parse_from = "body.PRIORITY";
          mapping = journalSeverity;
          overwrite_text = true;
        }
        {
          type = "add";
          field = "resource.job";
          value = "journald";
        }
        {
          type = "copy";
          "if" = ''"_SYSTEMD_UNIT" in body'';
          from = "body._SYSTEMD_UNIT";
          to = "resource.unit";
        }
        {
          type = "add";
          "if" = ''"_SYSTEMD_UNIT" in body and body["_SYSTEMD_UNIT"] matches "^session-[0-9]+[.]scope$"'';
          field = "resource.unit";
          value = "session.scope";
        }
      ]
      ++ map (f: {
        type = "move";
        "if" = ''"${f}" in body'';
        from = "body.${f}";
        to = "attributes.${f}";
      }) journalKeep
      ++ [
        {
          type = "retain";
          fields = [ "body.MESSAGE" ];
        }
        {
          type = "move";
          "if" = ''"MESSAGE" in body'';
          from = "body.MESSAGE";
          to = "body";
        }
      ];
    }
    // lib.optionalAttrs (storage != null) { inherit storage; };

  # Common pod log severity parsing: JSON level fields, klog prefixes, zerolog console levels,
  # syslog-numbered `LOG<n>[pid]`, and logfmt `level=`. Unmatched lines keep no severity.
  podLevelNames = {
    debug = [
      "trace"
      "trc"
      "debug"
      "dbg"
    ];
    info = [
      "info"
      "inf"
      "information"
      "notice"
      "i"
    ];
    warn = [
      "warn"
      "warning"
      "wrn"
      "w"
    ];
    error = [
      "error"
      "err"
      "crit"
      "critical"
      "alert"
      "e"
    ];
    fatal = [
      "fatal"
      "ftl"
      "panic"
      "pnc"
      "emerg"
      "f"
    ];
  };

  podLevelFormats = [
    {
      regex = ''^\s*\{.*?"(?:level|lvl|severity)"\s*:\s*"(?P<pod_log_level>[A-Za-z]+)"'';
      mapping = podLevelNames;
    }
    {
      regex = ''^(?P<pod_log_level>[IWEF])[0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+\s'';
      mapping = podLevelNames;
    }
    {
      regex = "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(?:Z|[+-][0-9:]+) (?P<pod_log_level>TRC|DBG|INF|WRN|ERR|FTL|PNC) ";
      mapping = podLevelNames;
    }
    {
      regex = ''^[0-9]{4}\.[0-9]{2}\.[0-9]{2} [0-9:]{8} LOG(?P<pod_log_level>[0-7])\['';
      mapping = journalSeverity;
    }
    {
      regex = ''^(?:[^{].*?\s)?(?:level|lvl|severity)="?(?P<pod_log_level>[A-Za-z]+)'';
      mapping = podLevelNames;
    }
  ];

  podLevelOperators =
    lib.concatMap (f: [
      {
        type = "regex_parser";
        "if" = "!(\"pod_log_level\" in attributes) and body matches `${f.regex}`";
        inherit (f) regex;
        parse_from = "body";
        parse_to = "attributes";
        severity = {
          parse_from = "attributes.pod_log_level";
          preset = "none";
          inherit (f) mapping;
          overwrite_text = true;
        };
      }
    ]) podLevelFormats
    ++ [
      {
        type = "remove";
        "if" = ''"pod_log_level" in attributes'';
        field = "attributes.pod_log_level";
      }
    ];

  # Kubernetes pod log receiver reading `/var/log/pods/*/*/*.log` via the container parser,
  # promoting namespace/pod/container to resource attributes and dropping high-churn fields.
  podLogsReceiver =
    storage:
    {
      include = [ "/var/log/pods/*/*/*.log" ];
      start_at = "end";
      include_file_name = false;
      include_file_path = true;
      preserve_leading_whitespaces = true;
      preserve_trailing_whitespaces = true;
      operators = [
        { type = "container"; }
      ]
      ++ podLevelOperators
      ++ [
        {
          type = "add";
          field = "resource.job";
          value = "pods";
        }
        {
          type = "move";
          from = ''resource["k8s.namespace.name"]'';
          to = "resource.namespace";
        }
        {
          type = "move";
          from = ''resource["k8s.pod.name"]'';
          to = "resource.pod";
        }
        {
          type = "move";
          from = ''resource["k8s.container.name"]'';
          to = "resource.container";
        }
        {
          type = "remove";
          field = ''resource["k8s.pod.uid"]'';
        }
        {
          type = "remove";
          field = ''resource["k8s.container.restart_count"]'';
        }
        {
          type = "remove";
          field = ''attributes["log.file.path"]'';
        }
        {
          type = "remove";
          field = "attributes.logtag";
        }
      ];
    }
    // lib.optionalAttrs (storage != null) { inherit storage; };

  # ---------------------------------------------------------------- full Collector config

  # Assemble a complete OpenTelemetry Collector configuration:
  # - `scrapeJobs`: periphery scrape jobs without curation (curation and per-job `deviceFilters`
  #   are attached here).
  # - `focus`: focus jobs (from `focusJobs`) or `[]`; receives curation and `focusFilters`.
  # - `cpuLabels`: point labels preserved alongside `mode` by `cpuTransform`.
  # - `transforms`: additional `metrics_transform` transforms appended after `cpuTransform`.
  # - `otlp`: optional OTLP receiver config; its metrics enter `metrics/otlp` filtered by policy.
  # - `extensions`: enabled Collector extensions (e.g. `health_check`, `file_storage`).
  # - `logs`: `{ journald ? false, pods ? false, labels ? externalLabels }`. When enabled,
  #   `labels` must include `host_name`.
  # - `metrics`: set `false` for a logs-only Collector (requires logs on and no scrape/focus/otlp).
  # - `collection`: `"floor"` or `"full"`.
  collectorConfig =
    {
      scrapeJobs,
      focus ? [ ],
      focusFilters ? [ ],
      externalLabels ? { },
      scrapeInterval ? "30s",
      cpuLabels ? lib.attrNames externalLabels,
      transforms ? [ ],
      exporter,
      fallbackExporter ? null,
      extensions ? { },
      otlp ? null,
      logs ? { },
      metrics ? true,
      collection,
    }:
    let
      prom = jobs: {
        config = {
          global = {
            scrape_interval = scrapeInterval;
            external_labels = externalLabels;
          };
          scrape_configs = jobs;
        };
      };
      cure =
        j: withCuration collection (j.deviceFilters or [ ]) (builtins.removeAttrs j [ "deviceFilters" ]);
      chain =
        filter:
        lib.optional (filter != null) filter
        ++ [
          "resource"
          "metrics_transform"
          "batch"
        ];
      drops = if metrics && collection == "floor" then peripheryDrops else [ ];
      journald = logs.journald or false;
      pods = logs.pods or false;
      logsOn = journald || pods;
      logStorage = if extensions ? file_storage then "file_storage" else null;
      logLabels = logs.labels or externalLabels;
      metricsOn = metrics || focus != [ ] || otlp != null;
      fo = fallbackExporter != null;
      out = signal: if fo then [ failoverName.${signal} ] else [ relayExporterName ];
      levels = signal: {
        connector.${failoverName.${signal}} = {
          priority_levels = [
            [ "${signal}/relay" ]
            [ "${signal}/box" ]
          ];
          retry_interval = failoverRetry;
        };
        pipelines = {
          "${signal}/relay" = {
            receivers = [ failoverName.${signal} ];
            exporters = [ relayExporterName ];
          };
          "${signal}/box" = {
            receivers = [ failoverName.${signal} ];
            exporters = [ boxExporterName ];
          };
        };
      };
      foSignals = lib.optionals fo (lib.optional metricsOn "metrics" ++ lib.optional logsOn "logs");
    in
    assert lib.assertMsg (
      !logsOn || logLabels ? host_name
    ) "foveal-collection: logs.labels needs host_name (the device's board name)";
    assert lib.elem collection [
      "floor"
      "full"
    ];
    assert lib.assertMsg (metrics || (logsOn && scrapeJobs == [ ] && focus == [ ] && otlp == null))
      "foveal-collection: metrics = false is a logs-only Collector (logs on; no scrape jobs, focus or OTLP receiver)";
    {
      receivers =
        lib.optionalAttrs metrics { prometheus = prom (map cure scrapeJobs); }
        // lib.optionalAttrs (focus != [ ]) {
          "prometheus/focus" = prom (map (j: withCuration collection focusFilters j) focus);
        }
        // lib.optionalAttrs (otlp != null) { inherit otlp; }
        // lib.optionalAttrs journald { journald = journaldReceiver logStorage; }
        // lib.optionalAttrs pods { "file_log/pods" = podLogsReceiver logStorage; };
      processors =
        lib.optionalAttrs metrics {
          resource = resourceProcessor;
          metrics_transform.transforms = [ (cpuTransform cpuLabels) ] ++ transforms;
        }
        // {
          batch.timeout = "10s";
        }
        // lib.optionalAttrs (focus != [ ]) {
          "filter/focus" = filterProcessor [ ''IsMatch(metric.name, "${ottlNames synthetic}")'' ];
        }
        // lib.optionalAttrs (drops != [ ]) {
          "filter/periphery" = filterProcessor drops;
        }
        // lib.optionalAttrs (otlp != null) {
          "filter/otlp" = filterProcessor (
            if collection == "floor" then
              [ ''not IsMatch(metric.name, "${ottlRegex otlpFloor}")'' ]
            else
              [
                ''IsMatch(metric.name, "${ottlRegex otlpDeny}") and not IsMatch(metric.name, "${ottlRegex otlpFloor}")''
              ]
          );
        }
        // lib.optionalAttrs logsOn {
          "resource/logs".attributes = lib.mapAttrsToList (key: value: {
            inherit key value;
            action = "upsert";
          }) logLabels;
        };
      exporters = {
        ${relayExporterName} = exporter;
      }
      // lib.optionalAttrs fo { ${boxExporterName} = fallbackExporter; };
    }
    // lib.optionalAttrs (foSignals != [ ]) {
      connectors = lib.foldl' (a: sig: a // (levels sig).connector) { } foSignals;
    }
    // {
      inherit extensions;
      service = {
        extensions = lib.attrNames extensions;
        telemetry = {
          metrics.level = "none";
          logs.level = "warn";
        };
        pipelines =
          lib.optionalAttrs metrics {
            metrics = {
              receivers = [ "prometheus" ];
              processors = chain (if drops != [ ] then "filter/periphery" else null);
              exporters = out "metrics";
            };
          }
          // lib.optionalAttrs (focus != [ ]) {
            "metrics/focus" = {
              receivers = [ "prometheus/focus" ];
              processors = chain "filter/focus";
              exporters = out "metrics";
            };
          }
          // lib.optionalAttrs (otlp != null) {
            "metrics/otlp" = {
              receivers = [ "otlp" ];
              processors = [
                "filter/otlp"
                "resource"
                "batch"
              ];
              exporters = out "metrics";
            };
          }
          // lib.optionalAttrs logsOn {
            logs = {
              receivers = lib.optional journald "journald" ++ lib.optional pods "file_log/pods";
              processors = [
                "resource/logs"
                "batch"
              ];
              exporters = out "logs";
            };
          }
          // lib.foldl' (a: sig: a // (levels sig).pipelines) { } foSignals;
      };
    };
}
