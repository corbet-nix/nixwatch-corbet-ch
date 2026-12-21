# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/foveal-collection.nix
#
# Pure function tests for lib/foveal-collection.nix -- no NixOS eval-config and no file reads
# anywhere in this file. Exercises policy curation, histogram expansion, node_exporter collector
# derivation, sender/failover wiring, full/floor/logs-only collectorConfig assembly, the
# logsToRelayOnly invariant, and negative assertions.
{ lib }:

let
  mkFoveal = import ../lib/foveal-collection.nix { inherit lib; };
  check = name: ok: detail: { inherit name ok detail; };

  policy = {
    metrics = [
      "app_request_duration_seconds_bucket"
      "node_cpu_seconds_total"
      "node_disk_read_bytes_total"
      "node_memory_MemAvailable_bytes"
      "node_systemd_unit_state"
      "node_textfile_scrape_error"
      "node_vmstat_oom_kill"
      "node_vmstat_pgmajfault"
      "up"
    ];
    le_keep = {
      app_request_duration_seconds_bucket = "0\\.1|0\\.5|\\+Inf";
    };
    job_keep = {
      app_request_duration_seconds_bucket = "app-api|(?:app-worker)";
      node_cpu_seconds_total = "node-exporter";
      node_disk_read_bytes_total = "node-exporter";
      node_memory_MemAvailable_bytes = "node-exporter";
      node_systemd_unit_state = "node-exporter";
      node_textfile_scrape_error = "node-exporter";
      node_vmstat_oom_kill = "node-exporter";
      node_vmstat_pgmajfault = "node-exporter";
    };
    keep_all_jobs = {
      probe-all = true;
    };
    node_exporter_collectors = [
      "cpu"
      "diskstats"
      "meminfo"
      "systemd"
      "textfile"
      "vmstat"
    ];
  };

  fc = mkFoveal { inherit policy; };

  fcWithCuts = mkFoveal {
    inherit policy;
    cuts = {
      apiserver-sum-count = {
        enable = true;
        deny = [ "(apiserver|etcd|workqueue)_.*_(sum|count)" ];
      };
      ksm-metadata = {
        enable = false;
        deny = [ "kube_.*_(created|labels|annotations|info)" ];
      };
    };
  };

  # 1. withHistogramParts
  histExpanded = fc.withHistogramParts [
    "app_request_duration_seconds_bucket"
    "node_cpu_seconds_total"
    "app_request_duration_seconds_count"
  ];

  # 2. floorCuration, fullCuration, withCuration, keepAllJobs
  appFloorCur = fc.floorCuration "app-api";
  appFullCur = fc.fullCuration "app-api";
  nodeFloorCur = fc.floorCuration "node-exporter";

  keepAllJob =
    fc.withCuration "floor"
      [
        {
          action = "drop";
          source_labels = [ "device" ];
          regex = "loop.*";
        }
      ]
      {
        job_name = "probe-all";
        metric_relabel_configs = [
          {
            action = "keep";
            source_labels = [ "env" ];
            regex = "prod";
          }
        ];
      };

  floorOnlyJob = fc.withCuration "full" [ ] {
    job_name = "kubelet-dup";
    jobLabel = "app-worker";
    floorOnly = true;
  };

  # 3. jobCollectors and subsystemsFor
  nodeJobCollectors = fc.jobCollectors "node-exporter";
  appJobCollectors = fc.jobCollectors "app-api";
  narrowSubsystems = fc.subsystemsFor [
    "cpu"
    "meminfo"
    "diskstats"
  ];

  # 4. senders with and without fallbackEndpoint
  singleSender = fc.senders {
    endpoint = "https://relay.example.test/otlp";
    storage = "file_storage";
  };

  failoverSenders = fc.senders {
    endpoint = "https://relay.example.test/otlp";
    fallbackEndpoint = "https://box.example.test/otlp";
    storage = "file_storage";
  };

  # 5. collectorConfig scenarios
  baseJob = fc.peripheryJob {
    name = "node-exporter";
    address = "127.0.0.1:9100";
    labels = {
      host = "node-alpha";
    };
  };

  focusList = fc.focusJobs {
    device = "node-alpha";
    discoveryUrl = "https://relay.example.test/sd/v1";
    tokenFile = "/run/credentials/otelcol/token";
    address = "127.0.0.1:9100";
    labels = {
      host = "node-alpha";
    };
    subsystems = narrowSubsystems;
  };

  fullFocusFailoverCfg = fc.collectorConfig {
    scrapeJobs = [ baseJob ];
    focus = focusList;
    externalLabels = {
      cluster = "edge-a";
    };
    exporter = failoverSenders.exporter;
    fallbackExporter = failoverSenders.fallbackExporter;
    extensions = {
      file_storage.directory = "/var/lib/otelcol";
      health_check.endpoint = "127.0.0.1:13133";
    };
    otlp = {
      protocols.http.endpoint = "127.0.0.1:4318";
    };
    logs = {
      journald = true;
      pods = true;
      labels = {
        cluster = "edge-a";
        host_name = "node-alpha";
      };
    };
    collection = "full";
  };

  floorOtlpCfg = fc.collectorConfig {
    scrapeJobs = [ baseJob ];
    exporter = singleSender.exporter;
    otlp = {
      protocols.http.endpoint = "127.0.0.1:4318";
    };
    collection = "floor";
  };

  logsOnlyCfg = fc.collectorConfig {
    scrapeJobs = [ ];
    exporter = singleSender.exporter;
    logs = {
      journald = true;
      pods = true;
      labels = {
        host_name = "node-alpha";
      };
    };
    metrics = false;
    collection = "floor";
  };

  foreignLogsCfg = {
    service.pipelines = {
      logs = {
        receivers = [ "journald" ];
        exporters = [ "otlp_http/foreign" ];
      };
    };
  };

  boxLogsCfg = {
    service.pipelines = {
      "logs/box" = {
        receivers = [ "failover/logs" ];
        exporters = [ fc.boxExporterName ];
      };
    };
  };

  # 6. Negative assertion tests
  logsMissingHostName = builtins.tryEval (
    builtins.deepSeq (fc.collectorConfig {
      scrapeJobs = [ baseJob ];
      exporter = singleSender.exporter;
      logs = {
        journald = true;
        labels = {
          cluster = "edge-a";
        };
      };
      collection = "floor";
    }) true
  );

  logsOnlyWithScrapeJobs = builtins.tryEval (
    builtins.deepSeq (fc.collectorConfig {
      scrapeJobs = [ baseJob ];
      exporter = singleSender.exporter;
      logs = {
        journald = true;
        labels = {
          host_name = "node-alpha";
        };
      };
      metrics = false;
      collection = "floor";
    }) true
  );

  invalidCollectionMode = builtins.tryEval (
    builtins.deepSeq (fc.collectorConfig {
      scrapeJobs = [ baseJob ];
      exporter = singleSender.exporter;
      collection = "partial";
    }) true
  );
in
[
  # 1. withHistogramParts
  (check "foveal-collection/withHistogramParts-adds-count-and-sum" (
    histExpanded == [
      "app_request_duration_seconds_bucket"
      "node_cpu_seconds_total"
      "app_request_duration_seconds_count"
      "app_request_duration_seconds_sum"
    ]
  ) "expected withHistogramParts to append _count and _sum uniquely for _bucket metrics")

  # 2. floorCuration, fullCuration, keepAllJobs, cuts
  (check "foveal-collection/floorCuration-keeps-floor-and-restricts-le"
    (
      builtins.length appFloorCur == 4
      &&
        (builtins.elemAt appFloorCur 0) == {
          action = "keep";
          source_labels = [ "__name__" ];
          regex = fc.floorRegex "app-api";
        }
      && (builtins.elemAt appFloorCur 1).action == "replace"
      &&
        (builtins.elemAt appFloorCur 1).source_labels == [
          "__name__"
          "le"
        ]
      && (builtins.elemAt appFloorCur 1).target_label == "__tmp_keep"
      && (builtins.elemAt appFloorCur 2).action == "drop"
      &&
        (builtins.elemAt appFloorCur 3) == {
          action = "labeldrop";
          regex = "__tmp_keep";
        }
      && builtins.length nodeFloorCur == 1
    )
    "expected floorCuration to emit keep on floorRegex plus le restriction only for jobs whose namesFor includes le_keep metrics"
  )

  (check "foveal-collection/fullCuration-marks-drops-unmarks-and-restricts-le"
    (
      builtins.length appFullCur == 6
      &&
        (builtins.elemAt appFullCur 0) == {
          action = "replace";
          source_labels = [ "__name__" ];
          regex = fc.floorRegex "app-api";
          target_label = "__tmp_floor";
          replacement = "1";
        }
      &&
        (builtins.elemAt appFullCur 1) == {
          action = "drop";
          source_labels = [
            "__name__"
            "__tmp_floor"
          ];
          regex = "(?:${fc.denyRegex});";
        }
      &&
        (builtins.elemAt appFullCur 2) == {
          action = "labeldrop";
          regex = "__tmp_floor";
        }
      && (builtins.elemAt appFullCur 3).action == "replace"
      && (builtins.elemAt appFullCur 3).target_label == "__tmp_keep"
      && (builtins.elemAt appFullCur 4).action == "drop"
      &&
        (builtins.elemAt appFullCur 5) == {
          action = "labeldrop";
          regex = "__tmp_keep";
        }
    )
    "expected fullCuration to mark __tmp_floor, drop denyRegex, labeldrop __tmp_floor, and restrict le"
  )

  (check "foveal-collection/keepAllJobs-skips-curation-and-preserves-job-and-extra-rules"
    (
      builtins.length keepAllJob.metric_relabel_configs == 2
      && (builtins.elemAt keepAllJob.metric_relabel_configs 0).action == "keep"
      && (builtins.elemAt keepAllJob.metric_relabel_configs 1).action == "drop"
    )
    "expected keep_all_jobs entry to skip curation while keeping job metric_relabel_configs and extra filters"
  )

  (check "foveal-collection/withCuration-strips-hints-and-honors-floorOnly" (
    !(floorOnlyJob ? jobLabel)
    && !(floorOnlyJob ? floorOnly)
    && floorOnlyJob.metric_relabel_configs == fc.floorCuration "app-worker"
  ) "expected withCuration to strip jobLabel/floorOnly and apply floorCuration for floorOnly = true")

  (check "foveal-collection/enabled-cuts-extend-deny-and-denyRegex" (
    lib.elem "(apiserver|etcd|workqueue)_.*_(sum|count)" fcWithCuts.deny
    && !(lib.elem "kube_.*_(created|labels|annotations|info)" fcWithCuts.deny)
    && !(lib.elem "(apiserver|etcd|workqueue)_.*_(sum|count)" fc.deny)
  ) "expected only enabled cuts to be appended to deny")

  # 3. jobCollectors and subsystemsFor
  (check "foveal-collection/jobCollectors-maps-node-prefixes-and-excludes-opt-ins" (
    nodeJobCollectors == [
      "cpu"
      "diskstats"
      "meminfo"
      "vmstat"
    ]
    && appJobCollectors == [ ]
    &&
      fc.nodeCollectors == [
        "cpu"
        "diskstats"
        "meminfo"
        "vmstat"
      ]
    && fc.vmstatFields "node-exporter" == "^(oom_kill|pgmajfault)$"
    && fc.collectorOf "node_exporter_build_info" == ""
    && fc.collectorOf "unknown_metric" == null
  ) "expected jobCollectors and nodeCollectors to map node_* prefixes and exclude systemd/textfile")

  (check "foveal-collection/subsystemsFor-narrows-and-prunes-empty-subsystems" (
    narrowSubsystems == {
      cpu = [ "cpu" ];
      disk-io = [ "diskstats" ];
      memory = [ "meminfo" ];
    }
  ) "expected subsystemsFor to keep only enabled collectors and omit subsystems with none")

  # 4. senders
  (check "foveal-collection/senders-without-fallback-keeps-queue-retry-and-storage"
    (
      singleSender.fallbackExporter == null
      &&
        singleSender.exporter.sending_queue == {
          enabled = true;
          queue_size = 64;
          storage = "file_storage";
        }
      &&
        singleSender.exporter.retry_on_failure == {
          enabled = true;
        }
    )
    "expected senders with fallbackEndpoint = null to keep sending_queue, retry_on_failure, and storage on exporter"
  )

  (check "foveal-collection/senders-with-fallback-moves-queue-retry-and-storage-to-fallback"
    (
      failoverSenders.exporter.endpoint == "https://relay.example.test/otlp"
      && failoverSenders.exporter.sending_queue == { enabled = false; }
      && failoverSenders.exporter.retry_on_failure == { enabled = false; }
      && failoverSenders.fallbackExporter != null
      && failoverSenders.fallbackExporter.endpoint == "https://box.example.test/otlp"
      &&
        failoverSenders.fallbackExporter.sending_queue == {
          enabled = true;
          queue_size = 64;
          storage = "file_storage";
        }
      && failoverSenders.fallbackExporter.retry_on_failure == { enabled = true; }
    )
    "expected senders with fallbackEndpoint to disable queue/retry on primary exporter and enable them with storage on fallbackExporter"
  )

  # 5. collectorConfig & logsToRelayOnly
  (check "foveal-collection/collectorConfig-full-focus-otlp-logs-failover-shape"
    (
      lib.attrNames fullFocusFailoverCfg.receivers == [
        "file_log/pods"
        "journald"
        "otlp"
        "prometheus"
        "prometheus/focus"
      ]
      && fullFocusFailoverCfg.receivers.journald.storage == "file_storage"
      && fullFocusFailoverCfg.receivers."file_log/pods".storage == "file_storage"
      &&
        lib.attrNames fullFocusFailoverCfg.processors == [
          "batch"
          "filter/focus"
          "filter/otlp"
          "metrics_transform"
          "resource"
          "resource/logs"
        ]
      &&
        lib.attrNames fullFocusFailoverCfg.connectors == [
          "failover/logs"
          "failover/metrics"
        ]
      &&
        lib.attrNames fullFocusFailoverCfg.exporters == [
          "otlp_http/box"
          "otlp_http/relay"
        ]
      &&
        lib.attrNames fullFocusFailoverCfg.service.pipelines == [
          "logs"
          "logs/box"
          "logs/relay"
          "metrics"
          "metrics/box"
          "metrics/focus"
          "metrics/otlp"
          "metrics/relay"
        ]
      && fullFocusFailoverCfg.service.pipelines.metrics.exporters == [ "failover/metrics" ]
      && fullFocusFailoverCfg.service.pipelines."metrics/focus".exporters == [ "failover/metrics" ]
      && fullFocusFailoverCfg.service.pipelines."metrics/otlp".exporters == [ "failover/metrics" ]
      && fullFocusFailoverCfg.service.pipelines.logs.exporters == [ "failover/logs" ]
      &&
        fullFocusFailoverCfg.service.pipelines.logs.receivers == [
          "journald"
          "file_log/pods"
        ]
      &&
        fullFocusFailoverCfg.service.extensions == [
          "file_storage"
          "health_check"
        ]
    )
    "expected full mode with focus, otlp, journald, pods, and failover to wire exact receivers, processors, connectors, exporters, and pipelines"
  )

  (check "foveal-collection/collectorConfig-floor-otlp-without-failover-shape"
    (
      lib.attrNames floorOtlpCfg.receivers == [
        "otlp"
        "prometheus"
      ]
      &&
        lib.attrNames floorOtlpCfg.processors == [
          "batch"
          "filter/otlp"
          "filter/periphery"
          "metrics_transform"
          "resource"
        ]
      && !(floorOtlpCfg ? connectors)
      && lib.attrNames floorOtlpCfg.exporters == [ "otlp_http/relay" ]
      &&
        lib.attrNames floorOtlpCfg.service.pipelines == [
          "metrics"
          "metrics/otlp"
        ]
      &&
        floorOtlpCfg.service.pipelines.metrics.processors == [
          "filter/periphery"
          "resource"
          "metrics_transform"
          "batch"
        ]
      && floorOtlpCfg.service.pipelines.metrics.exporters == [ "otlp_http/relay" ]
      && floorOtlpCfg.service.pipelines."metrics/otlp".exporters == [ "otlp_http/relay" ]
    )
    "expected floor mode with otlp and no failover to add filter/periphery, omit connectors, and export directly to otlp_http/relay"
  )

  (check "foveal-collection/collectorConfig-logs-only-shape"
    (
      lib.attrNames logsOnlyCfg.receivers == [
        "file_log/pods"
        "journald"
      ]
      && !(logsOnlyCfg.receivers.journald ? storage)
      && !(logsOnlyCfg.receivers."file_log/pods" ? storage)
      &&
        lib.attrNames logsOnlyCfg.processors == [
          "batch"
          "resource/logs"
        ]
      && !(logsOnlyCfg ? connectors)
      && lib.attrNames logsOnlyCfg.exporters == [ "otlp_http/relay" ]
      && lib.attrNames logsOnlyCfg.service.pipelines == [ "logs" ]
      &&
        logsOnlyCfg.service.pipelines.logs == {
          receivers = [
            "journald"
            "file_log/pods"
          ];
          processors = [
            "resource/logs"
            "batch"
          ];
          exporters = [ "otlp_http/relay" ];
        }
    )
    "expected metrics = false (logs-only) to omit prometheus/metrics processors and emit only the logs pipeline"
  )

  (check "foveal-collection/logsToRelayOnly-accepts-relay-box-failover-and-rejects-foreign" (
    fc.logsToRelayOnly fullFocusFailoverCfg
    && fc.logsToRelayOnly logsOnlyCfg
    && fc.logsToRelayOnly boxLogsCfg
    && fc.logsToRelayOnly floorOtlpCfg
    && !(fc.logsToRelayOnly foreignLogsCfg)
  ) "expected logsToRelayOnly to return true for relay/box/failover and false for a foreign exporter")

  # 6. Negative assertion tests
  (check "foveal-collection/assert-logs-without-host-name-fails" (
    !logsMissingHostName.success
  ) "expected collectorConfig with logs enabled and no host_name label to fail evaluation")

  (check "foveal-collection/assert-metrics-false-with-scrapeJobs-fails" (
    !logsOnlyWithScrapeJobs.success
  ) "expected collectorConfig with metrics = false and non-empty scrapeJobs to fail evaluation")

  (check "foveal-collection/assert-invalid-collection-mode-fails" (
    !invalidCollectionMode.success
  ) "expected collectorConfig with invalid collection mode to fail evaluation")
]
