# SPDX-License-Identifier: MIT OR Apache-2.0
# Generic monthly object-storage transfer ledger and quota alert rules,
# composing alongside `nixwatch.store` (modules/store.nix) and,
# optionally, `nixwatch.box` (modules/box.nix).
#
# The storage provider exposes no usage API, so the transfer reading is
# built client-side: every hour the ledger appends one JSON line per
# completed hour, the sum of increase() of each configured source over
# that hour, and backfills every hour it missed while the raw series
# are still present. The ledger lives on a persistent disk; its
# readings are published as textfile metrics and recorded by the
# `s4-quota` rule group, which projects the monthly window total and
# alerts on fast burns and on stored bytes against the budgets.
#
# The ledger script itself stays with the caller: it is supplied
# through `ledgerScript` and filled with the `@stateDir@`,
# `@textfileDir@`, `@windowStart@`, `@hourExpr@`, `@vmUrl@`,
# `@provisional@`, `@oneOffs@`, `@transferBudget@` and
# `@storageBudget@` placeholders. All operator-specific selectors,
# stored-byte expressions, share budgets and health rules are options
# here, set by the importing host.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixwatch.s4Quota;

  TiB = 1099511627776;
  gibibyte = 1024 * 1024 * 1024;
  transferBudget = cfg.transferBudgetTiB * TiB;
  storageBudget = cfg.storageBudgetTiB * TiB;

  times = s: lib.optionalString ((s.factor or 1) != 1) " * ${toString s.factor}";
  # One query per hour: the increase of every source over the hour ending at
  # the evaluation time, labelled with client and direction.
  hourExpr = lib.concatMapStringsSep " or " (
    s:
    ''label_replace(label_replace(sum(increase(${s.sel}[1h]))${times s}, "client", "${s.client}", "", ""), "direction", "${s.direction}", "", "")''
  ) cfg.sources;
  # The same sources as a rate over a window (the burn-rate rules).
  rateOver =
    w:
    "(${
      lib.concatMapStringsSep " + " (
        s: "((sum(rate(${s.sel}[${w}]))${times s}) or vector(0))"
      ) cfg.sources
    })";

  # The stored-bytes reading: the larger of the two readings when a
  # secondary expression is given, the primary expression alone otherwise.
  storedExpr =
    if cfg.storedExprs.secondary != null then
      ''max(label_replace(${cfg.storedExprs.primary}, "from", "${cfg.storedExprs.primaryFrom}", "", "") or label_replace(${cfg.storedExprs.secondary}, "from", "${cfg.storedExprs.secondaryFrom}", "", ""))''
    else
      cfg.storedExprs.primary;

  hosted = expr: ''label_replace(${expr}, "host_name", "${cfg.hostName}", "", "")'';

  # A recording of a 5-minute group carries its interval-aligned timestamp,
  # so a plain instant read finds it only part of the time: every alert
  # reads the recordings through this.
  fresh = name: "last_over_time(${name}[15m])";

  windowNote = "monthly window from the contract day of ${cfg.windowStart}${lib.optionalString cfg.windowStartProvisional " (PROVISIONAL: the contract's start date is not confirmed)"}";

  ledger = pkgs.writeShellApplication {
    name = "s4-quota-ledger";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
    ];
    text =
      builtins.replaceStrings
        [
          "@stateDir@"
          "@textfileDir@"
          "@windowStart@"
          "@hourExpr@"
          "@vmUrl@"
          "@provisional@"
          "@oneOffs@"
          "@transferBudget@"
          "@storageBudget@"
        ]
        [
          "${cfg.stateDir}"
          "${cfg.textfileDir}"
          "${lib.escapeShellArg cfg.windowStart}"
          "${lib.escapeShellArg hourExpr}"
          "${cfg.vmUrl}"
          "${if cfg.windowStartProvisional then "1" else "0"}"
          "${lib.escapeShellArg (builtins.toJSON cfg.oneOffs)}"
          "${toString transferBudget}"
          "${toString storageBudget}"
        ]
        (builtins.readFile cfg.ledgerScript);
  };

  # The recording names are internal to this module (alerts read them
  # through `fresh`); the prefix keeps them in the caller's namespace, so a
  # deployment can keep the historical names without hardcoding them here.
  recName = name: "${cfg.recordPrefix}:s4_${name}";

  # The ledger's raw textfile metrics use an underscore prefix instead:
  # a recording must never query its own colon recording name (it would
  # evaluate empty), so every raw ledger read goes through this, never
  # through `recName`.
  rawName = name: "${cfg.ledgerMetricPrefix}_s4_${name}";

  shareBytesRules = lib.mapAttrsToList (share: s: {
    record = recName "share_bytes";
    expr = ''label_replace(vector(${toString (s.limitGiB * gibibyte)}), "share", "${share}", "", "")'';
  }) cfg.shares;
  shareUsedRules = lib.mapAttrsToList (share: s: {
    record = recName "share_used_bytes";
    expr = ''label_replace(${s.usedExpr}, "share", "${share}", "", "")'';
  }) cfg.shares;
  shareAlertRules = lib.optional (cfg.shares != { }) {
    alert = "S4ShareOver";
    expr = hosted "${fresh (recName "share_used_bytes")} > on (share) ${fresh (recName "share_bytes")}";
    for = "1h";
    labels.severity = "warning";
    annotations.summary = "${cfg.providerLabel} share {{ $labels.share }}: {{ $value | humanize1024 }}B used, above its share (no quota is enforced)";
  };

  quotaGroup = {
    name = "s4-quota";
    interval = "5m";
    rules = [
      {
        record = recName "transfer_window_bytes";
        expr = "sum(last_over_time(${rawName "transfer_window_bytes"}[3h]))";
      }
      {
        record = recName "transfer_bytes:rate6h";
        expr = rateOver "6h";
      }
      {
        record = recName "transfer_bytes:rate7d";
        expr = rateOver "7d";
      }
      {
        record = recName "stored_bytes";
        expr = storedExpr;
      }
    ]
    ++ lib.optional (cfg.storedExprs.planned != null) {
      record = recName "stored_planned_bytes";
      expr = cfg.storedExprs.planned;
    }
    ++ [
      {
        # the 7-day burn, continued to the window's end, passes the budget (uploads count)
        alert = "S4TransferProjectedOver";
        expr = hosted "(${fresh (recName "transfer_window_bytes")} + ${fresh (recName "transfer_bytes:rate7d")} * on() (max(last_over_time(${rawName "transfer_window_end_timestamp_seconds"}[3h])) - time())) > ${toString transferBudget}";
        for = "1h";
        labels.severity = "warning";
        annotations.summary = "${cfg.providerLabel}: at the last 7 days' rate the transfer passes ${toString cfg.transferBudgetTiB} TiB before the window ends (${windowNote}; uploads and downloads count)";
      }
      {
        # fast burn: at the last 6 hours' rate the rest of the window's budget is gone within 7 days
        alert = "S4TransferBurnFast";
        expr = hosted "(${fresh (recName "transfer_bytes:rate6h")} * on() clamp_max(max(last_over_time(${rawName "transfer_window_end_timestamp_seconds"}[3h])) - time(), 7 * 86400)) > on() (${toString transferBudget} - (${fresh (recName "transfer_window_bytes")} or vector(0)))";
        for = "30m";
        labels.severity = "critical";
        annotations.summary = "${cfg.providerLabel}: at the last 6 hours' rate the rest of this month's ${toString cfg.transferBudgetTiB} TiB transfer is used within 7 days, before the window ends (${windowNote})";
      }
      {
        alert = "S4StorageHigh";
        expr = hosted "${fresh (recName "stored_bytes")} > ${toString (storageBudget * 8 / 10)}";
        for = "1h";
        labels.severity = "warning";
        annotations.summary = "${cfg.providerLabel}: more than 80 % of the ${toString cfg.storageBudgetTiB} TiB stored";
      }
      {
        alert = "S4StorageFull";
        expr = hosted "${fresh (recName "stored_bytes")} > ${toString (storageBudget * 9 / 10)}";
        for = "30m";
        labels.severity = "critical";
        annotations.summary = "${cfg.providerLabel}: more than 90 % of the ${toString cfg.storageBudgetTiB} TiB stored";
      }
    ]
    ++ lib.optional (cfg.storedExprs.planned != null) {
      alert = "S4StoragePlannedHigh";
      expr = hosted "${fresh (recName "stored_planned_bytes")} > ${toString (storageBudget * 8 / 10)}";
      for = "1h";
      labels.severity = "warning";
      annotations.summary = "${cfg.providerLabel}: the planned stored total (all volumes included) uses more than 80 % of the ${toString cfg.storageBudgetTiB} TiB stored";
    }
    ++ [
      {
        # hours whose raw data was gone before the ledger counted them: the window's total is too low by an unknown amount
        alert = "S4LedgerGap";
        expr = hosted "max(last_over_time(${rawName "ledger_missing_hours"}[3h])) > 0";
        labels.severity = "warning";
        annotations.summary = "${cfg.providerLabel}: the transfer ledger has hours it could not count; the window's total is too low";
      }
    ];
  };

  healthGroup = lib.optional (cfg.shares != { } || cfg.extraHealthRules != [ ]) {
    name = "s4-health";
    interval = "5m";
    rules = shareBytesRules ++ shareUsedRules ++ shareAlertRules ++ cfg.extraHealthRules;
  };
in
{
  options.nixwatch.s4Quota = {
    enable = lib.mkEnableOption "monthly object-storage transfer ledger and quota alert rules";

    ledgerScript = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "The ledger script template, filled with the @stateDir@, @textfileDir@, @windowStart@, @hourExpr@, @vmUrl@, @provisional@, @oneOffs@, @transferBudget@ and @storageBudget@ placeholders; required when enabled.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      description = "Directory on the persistent disk for the ledger (one JSON line per hour).";
    };
    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = config.nixwatch.box.egress.textfileDir or "/run/o11y-textfile";
      description = "node_exporter textfile directory the ledger readings are written to.";
    };
    vmUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:8429";
      description = "VictoriaMetrics URL the ledger queries.";
    };
    afterUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "victoriametrics.service" ];
      description = "Units the ledger service is ordered after (add units that prepare the state directory here).";
    };
    windowStart = lib.mkOption {
      type = lib.types.str;
      description = "The first day of the billing contract (UTC, YYYY-MM-DD): the ledger counts from it, and every monthly transfer window starts on its day of the month.";
    };
    windowStartProvisional = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "The start date is not the confirmed contract date; the quota alerts say so.";
    };
    transferBudgetTiB = lib.mkOption {
      type = lib.types.int;
      default = 15;
      description = "Transfer budget per monthly window (TiB).";
    };
    storageBudgetTiB = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = "Stored-bytes budget (TiB).";
    };
    oneOffs = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            at = lib.mkOption {
              type = lib.types.str;
              description = "When it ended, UTC (YYYY-MM-DDTHH:MM:SSZ); it counts in the window that contains this time.";
            };
            client = lib.mkOption { type = lib.types.str; };
            direction = lib.mkOption {
              type = lib.types.enum [
                "upload"
                "download"
              ];
            };
            bytes = lib.mkOption { type = lib.types.int; };
            note = lib.mkOption {
              type = lib.types.str;
              default = "";
            };
          };
        }
      );
      default = [ ];
      description = "Transfers no collector saw, booked by hand from the run's own total; added to the window's sums.";
    };
    recordPrefix = lib.mkOption {
      type = lib.types.str;
      description = "Namespace prefix for the module's recording-rule names and the alerts that read them (recordings are named <recordPrefix>:s4_<name>).";
    };
    ledgerMetricPrefix = lib.mkOption {
      type = lib.types.str;
      default = "corbet";
      description = "Namespace prefix for the ledger's raw textfile metrics (read as <ledgerMetricPrefix>_s4_<name>); the caller's ledger script must publish its readings under this prefix. Distinct from recordPrefix: a recording reads the raw metric here, never its own recording name.";
    };
    hostName = lib.mkOption {
      type = lib.types.str;
      default = "storage";
      description = "Value of the host_name label applied to the quota alerts (via label_replace).";
    };
    providerLabel = lib.mkOption {
      type = lib.types.str;
      default = "S4";
      description = "Prefix used at the start of the quota alert summaries.";
    };
    sources = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            client = lib.mkOption { type = lib.types.str; };
            direction = lib.mkOption {
              type = lib.types.enum [
                "upload"
                "download"
              ];
            };
            sel = lib.mkOption {
              type = lib.types.str;
              description = "Counter selector of the source (bytes).";
            };
            factor = lib.mkOption {
              type = lib.types.int;
              default = 1;
              description = "Bytes per counter unit (e.g. 300 for a listing estimated at 300 bytes per object).";
            };
          };
        }
      );
      default = [ ];
      description = "Transfer sources: one byte-counter selector each. The ledger and the burn-rate rules read exactly these; required (non-empty) when enabled.";
    };
    storedExprs = lib.mkOption {
      type = lib.types.submodule {
        options = {
          primary = lib.mkOption {
            type = lib.types.str;
            description = "Stored-bytes reading, the primary expression (bytes).";
          };
          secondary = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Second stored-bytes reading; when set, the stored reading is the larger of the primary and secondary expressions, labelled with the configured primary/secondary from values.";
          };
          primaryFrom = lib.mkOption {
            type = lib.types.str;
            default = "primary";
            description = "Value of the from label on the primary stored reading when a secondary expression is set.";
          };
          secondaryFrom = lib.mkOption {
            type = lib.types.str;
            default = "secondary";
            description = "Value of the from label on the secondary stored reading when a secondary expression is set.";
          };
          planned = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Planned stored total (all volumes included); when set, it is recorded and alerted on.";
          };
        };
      };
      description = "The stored-bytes expressions (primary required).";
    };
    shares = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            limitGiB = lib.mkOption {
              type = lib.types.int;
              description = "The share's budget in GiB.";
            };
            usedExpr = lib.mkOption {
              type = lib.types.str;
              description = "The share's used-bytes expression (bytes).";
            };
          };
        }
      );
      default = { };
      description = "Per-share budgets: emits the share and used-bytes recordings and a share-over warning per share.";
    };
    extraHealthRules = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Additional rules appended to the s4-health group (e.g. request-error and latency health rules).";
    };
  };

  config = lib.mkIf (config.nixwatch.store.enable && cfg.enable) {
    assertions = [
      {
        assertion = cfg.ledgerScript != null;
        message = "nixwatch.s4Quota.ledgerScript must be set when nixwatch.s4Quota.enable is true.";
      }
      {
        assertion = cfg.sources != [ ];
        message = "nixwatch.s4Quota.sources must be non-empty when nixwatch.s4Quota.enable is true.";
      }
    ];

    nixwatch.store.extraRuleGroups = [ quotaGroup ] ++ healthGroup;

    systemd.services.s4-quota-ledger = {
      description = "Object-storage quota: the hourly transfer ledger and its textfile readings";
      after = cfg.afterUnits;
      unitConfig.RequiresMountsFor = cfg.stateDir;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${ledger}/bin/s4-quota-ledger";
        TimeoutStartSec = "15min";
      };
    };
    systemd.timers.s4-quota-ledger = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* *:20:00";
        Persistent = true;
        OnBootSec = "3min";
      };
    };
  };
}
