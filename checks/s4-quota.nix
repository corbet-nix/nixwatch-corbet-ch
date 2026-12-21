# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/s4-quota.nix
#
# Eval-time tests for modules/s4-quota.nix (`nixwatch.s4Quota`), composed
# with modules/store.nix (`nixwatch.store`):
#   1. Disabled by default (and when the store is off): no ledger unit
#      and no s4-quota/s4-health rule group.
#   2. Enabled (neutral fixtures): the ledger service and timer, the
#      exact placeholder substitution in the wrapped script (read on
#      x86_64 only, so the aarch64 drvPath evaluation needs no
#      cross-build), the s4-quota recordings and all six alerts with
#      their exact expressions, durations, severities and summaries,
#      and the s4-health share recordings, share alert and the
#      appended extra health rules.
#   3. Without a secondary or planned stored expression and without
#      shares: the stored reading is the primary expression alone, no
#      planned recording or alert, and no s4-health group.
#   4. Negative assertions: a missing ledgerScript and empty sources
#      both fail forcing `system.build.toplevel.drvPath`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  storeModule,
  s4QuotaModule,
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

  stubLedger = builtins.toFile "s4-quota-ledger.sh" ''
    state=@stateDir@ text=@textfileDir@ start=@windowStart@ hour=@hourExpr@ vm=@vmUrl@ prov=@provisional@ oneoffs=@oneOffs@ tb=@transferBudget@ sb=@storageBudget@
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

  s4Fixture = {
    enable = true;
    ledgerScript = stubLedger;
    stateDir = "/var/lib/objstore-quota";
    textfileDir = "/run/textfiles";
    vmUrl = "http://127.0.0.1:8429";
    afterUnits = [
      "victoriametrics.service"
      "state-dirs.service"
    ];
    windowStart = "2026-01-05";
    windowStartProvisional = true;
    transferBudgetTiB = 15;
    storageBudgetTiB = 3;
    oneOffs = [
      {
        at = "2026-01-05T10:00:00Z";
        client = "manual";
        direction = "download";
        bytes = 12345;
        note = "test booking";
      }
    ];
    recordPrefix = "testns";
    ledgerMetricPrefix = "ledgerraw";
    hostName = "objstore";
    providerLabel = "OBJSTORE";
    sources = [
      {
        client = "alpha";
        direction = "download";
        sel = ''alpha_download_total{job="alpha"}'';
      }
      {
        client = "beta";
        direction = "upload";
        sel = ''beta_upload_total{job="beta"}'';
        factor = 300;
      }
    ];
    storedExprs = {
      primary = ''alpha_stored_bytes{job="alpha"}'';
      primaryFrom = "alpha-src";
      secondary = ''beta_listing_bytes{job="beta"}'';
      secondaryFrom = "beta-src";
      planned = ''alpha_planned_bytes{job="alpha"}'';
    };
    shares = {
      alpha = {
        limitGiB = 10;
        usedExpr = ''alpha_share_used_bytes{job="alpha"}'';
      };
      beta = {
        limitGiB = 20;
        usedExpr = ''beta_share_used_bytes{job="beta"}'';
      };
    };
    extraHealthRules = [
      {
        alert = "ObjstoreRequestErrors";
        expr = "objstore_request_errors_total > 0";
        for = "30m";
        labels.severity = "warning";
        annotations.summary = "objstore request errors";
      }
    ];
  };

  minimalFixture = s4Fixture // {
    recordPrefix = "objns";
    storedExprs = {
      primary = ''alpha_stored_bytes{job="alpha"}'';
      secondary = null;
      planned = null;
    };
    shares = { };
    extraHealthRules = [ ];
    windowStartProvisional = false;
  };

  storeFixture = {
    nixwatch.store = {
      enable = true;
      ntfy = ntfyFixture;
    };
  };

  withS4 =
    sf:
    storeFixture
    // {
      nixwatch = {
        store = storeFixture.nixwatch.store;
        s4Quota = sf;
      };
    };

  evalS4 =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        storeModule
        s4QuotaModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalS4 extraConfig).system.build.toplevel.drvPath true)).success;

  check = name: ok: detail: { inherit name ok detail; };
  stripCtx = builtins.unsafeDiscardStringContext;
  has = needle: haystack: lib.hasInfix (stripCtx needle) (stripCtx haystack);

  groupOf = cfg: name: lib.findFirst (g: g.name == name) null cfg.nixwatch.store.extraRuleGroups;
  rulesOf =
    cfg: name:
    let
      g = groupOf cfg name;
    in
    if g == null then [ ] else g.rules;
  ruleByAlert =
    cfg: group: alertName:
    lib.findFirst (r: (r.alert or "") == alertName) null (rulesOf cfg group);
  recordByName =
    cfg: group: recName:
    lib.findFirst (r: (r.record or "") == recName) null (rulesOf cfg group);
  alertNames = cfg: group: map (r: r.alert) (lib.filter (r: r ? alert) (rulesOf cfg group));

  # 1. Disabled by default / store off
  disabledCfg = evalS4 storeFixture;
  storeOffCfg = evalS4 {
    nixwatch.s4Quota = s4Fixture;
  };

  # 2. Enabled
  enabledCfg = evalS4 (withS4 s4Fixture);
  es = enabledCfg.systemd.services;

  # Pure-eval spy for `pkgs.writeShellApplication` so the wrapped ledger
  # script text and runtime inputs can be checked across all
  # architectures without building derivations (the check style of
  # checks/textfiles.nix and checks/d9-metrics.nix).
  spyPkgs = pkgs // {
    writeShellApplication =
      {
        name,
        text,
        runtimeInputs ? [ ],
        ...
      }:
      {
        type = "derivation";
        meta.mainProgram = name;
        outPath = "SPY:${name}|${text}";
        __spy = {
          inherit name text runtimeInputs;
        };
      };
  };

  evalSpyS4 =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      specialArgs = {
        pkgs = spyPkgs;
      };
      modules = [
        storeModule
        s4QuotaModule
        extraConfig
        bareStubs
      ];
    }).config;

  spyLedgerText =
    cfg:
    let
      exec = stripCtx cfg.systemd.services.s4-quota-ledger.serviceConfig.ExecStart;
    in
    if lib.hasPrefix "SPY:s4-quota-ledger|" exec then
      lib.removePrefix "SPY:s4-quota-ledger|" exec
    else
      "";

  spyEnabledCfg = evalSpyS4 (withS4 s4Fixture);
  ledgerText = spyLedgerText spyEnabledCfg;

  # 3. Minimal: no secondary/planned, no shares, not provisional
  minimalCfg = evalS4 (withS4 minimalFixture);
  spyMinimalCfg = evalSpyS4 (withS4 minimalFixture);
  minimalLedgerText = spyLedgerText spyMinimalCfg;
in
[
  # --- 1. Disabled by default ---------------------------------------------------
  (check "s4Quota/disabled-by-default" (
    !(disabledCfg.systemd.services ? s4-quota-ledger)
    && !(disabledCfg.systemd.timers ? s4-quota-ledger)
    && groupOf disabledCfg "s4-quota" == null
    && groupOf disabledCfg "s4-health" == null
  ) "with nixwatch.s4Quota disabled, no ledger unit and no rule group are defined")

  (check "s4Quota/store-off-stays-off" (
    !(storeOffCfg.systemd.services ? s4-quota-ledger)
    && !(storeOffCfg.systemd.timers ? s4-quota-ledger)
    && storeOffCfg.nixwatch.store.extraRuleGroups == [ ]
  ) "with nixwatch.store disabled, nixwatch.s4Quota must not activate")

  # --- 2. Enabled: units ---------------------------------------------------------
  (check "s4Quota/enabled-units-exist" (
    !(buildFails (withS4 s4Fixture))
    && es ? s4-quota-ledger
    && enabledCfg.systemd.timers ? s4-quota-ledger
  ) "enabled s4Quota must define the ledger service and timer and build cleanly")

  (check "s4Quota/enabled-ledger-service"
    (
      let
        u = es.s4-quota-ledger;
      in
      u.after == [
        "victoriametrics.service"
        "state-dirs.service"
      ]
      && u.unitConfig.RequiresMountsFor == "/var/lib/objstore-quota"
      && u.serviceConfig.Type == "oneshot"
      && u.serviceConfig.TimeoutStartSec == "15min"
      && lib.hasSuffix "/bin/s4-quota-ledger" (stripCtx u.serviceConfig.ExecStart)
      && has "-s4-quota-ledger" u.serviceConfig.ExecStart
    )
    "s4-quota-ledger must be ordered after the configured units, require the state mount, and run the wrapped script"
  )

  (check "s4Quota/enabled-ledger-timer" (
    let
      t = enabledCfg.systemd.timers.s4-quota-ledger;
    in
    t.wantedBy == [ "timers.target" ]
    && t.timerConfig.OnCalendar == "*-*-* *:20:00"
    && t.timerConfig.Persistent == true
    && t.timerConfig.OnBootSec == "3min"
  ) "s4-quota-ledger timer must run hourly at :20, persistent, 3min after boot")

  # --- 2. Enabled: wrapped script --------------------------------------------------
  (check "s4Quota/enabled-ledger-substitution"
    (
      has "state=/var/lib/objstore-quota text=/run/textfiles start=2026-01-05" ledgerText
      && has ''hour='label_replace(label_replace(sum(increase(alpha_download_total{job="alpha"}[1h])), "client", "alpha", "", ""), "direction", "download", "", "")'' ledgerText
      && has ''label_replace(label_replace(sum(increase(beta_upload_total{job="beta"}[1h])) * 300, "client", "beta", "", ""), "direction", "upload", "", "")'' ledgerText
      && has "vm=http://127.0.0.1:8429 prov=1" ledgerText
      && has ''"client":"manual"'' ledgerText
      && has ''"bytes":12345'' ledgerText
      && has "tb=16492674416640 sb=3298534883328" ledgerText
      && !(has "@hourExpr@" ledgerText)
      && !(has "@oneOffs@" ledgerText)
    )
    "the wrapped ledger script must carry the exact substituted state, hour expression, budgets and one-offs"
  )

  # --- 2. Enabled: s4-quota recordings ----------------------------------------------
  (check "s4Quota/enabled-quota-recordings" (
    (groupOf enabledCfg "s4-quota").interval == "5m"
    &&
      (recordByName enabledCfg "s4-quota" "testns:s4_transfer_window_bytes").expr
      == "sum(last_over_time(ledgerraw_s4_transfer_window_bytes[3h]))"
    &&
      (recordByName enabledCfg "s4-quota" "testns:s4_transfer_bytes:rate6h").expr
      == ''(((sum(rate(alpha_download_total{job="alpha"}[6h]))) or vector(0)) + ((sum(rate(beta_upload_total{job="beta"}[6h])) * 300) or vector(0)))''
    &&
      (recordByName enabledCfg "s4-quota" "testns:s4_transfer_bytes:rate7d").expr
      == ''(((sum(rate(alpha_download_total{job="alpha"}[7d]))) or vector(0)) + ((sum(rate(beta_upload_total{job="beta"}[7d])) * 300) or vector(0)))''
    &&
      (recordByName enabledCfg "s4-quota" "testns:s4_stored_bytes").expr
      == ''max(label_replace(alpha_stored_bytes{job="alpha"}, "from", "alpha-src", "", "") or label_replace(beta_listing_bytes{job="beta"}, "from", "beta-src", "", ""))''
    &&
      (recordByName enabledCfg "s4-quota" "testns:s4_stored_planned_bytes").expr
      == ''alpha_planned_bytes{job="alpha"}''
  ) "s4-quota recordings must carry the exact window, rate, stored and planned expressions")

  # --- 2. Enabled: s4-quota alerts -----------------------------------------------------
  (check "s4Quota/enabled-quota-alerts" (
    alertNames enabledCfg "s4-quota" == [
      "S4TransferProjectedOver"
      "S4TransferBurnFast"
      "S4StorageHigh"
      "S4StorageFull"
      "S4StoragePlannedHigh"
      "S4LedgerGap"
    ]
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4TransferProjectedOver").expr
      == ''label_replace((last_over_time(testns:s4_transfer_window_bytes[15m]) + last_over_time(testns:s4_transfer_bytes:rate7d[15m]) * on() (max(last_over_time(ledgerraw_s4_transfer_window_end_timestamp_seconds[3h])) - time())) > 16492674416640, "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-quota" "S4TransferProjectedOver").for == "1h"
    && (ruleByAlert enabledCfg "s4-quota" "S4TransferProjectedOver").labels.severity == "warning"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4TransferProjectedOver").annotations.summary
      == "OBJSTORE: at the last 7 days' rate the transfer passes 15 TiB before the window ends (monthly window from the contract day of 2026-01-05 (PROVISIONAL: the contract's start date is not confirmed); uploads and downloads count)"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4TransferBurnFast").expr
      == ''label_replace((last_over_time(testns:s4_transfer_bytes:rate6h[15m]) * on() clamp_max(max(last_over_time(ledgerraw_s4_transfer_window_end_timestamp_seconds[3h])) - time(), 7 * 86400)) > on() (16492674416640 - (last_over_time(testns:s4_transfer_window_bytes[15m]) or vector(0))), "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-quota" "S4TransferBurnFast").for == "30m"
    && (ruleByAlert enabledCfg "s4-quota" "S4TransferBurnFast").labels.severity == "critical"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4TransferBurnFast").annotations.summary
      == "OBJSTORE: at the last 6 hours' rate the rest of this month's 15 TiB transfer is used within 7 days, before the window ends (monthly window from the contract day of 2026-01-05 (PROVISIONAL: the contract's start date is not confirmed))"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StorageHigh").expr
      == ''label_replace(last_over_time(testns:s4_stored_bytes[15m]) > 2638827906662, "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-quota" "S4StorageHigh").for == "1h"
    && (ruleByAlert enabledCfg "s4-quota" "S4StorageHigh").labels.severity == "warning"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StorageHigh").annotations.summary
      == "OBJSTORE: more than 80 % of the 3 TiB stored"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StorageFull").expr
      == ''label_replace(last_over_time(testns:s4_stored_bytes[15m]) > 2968681394995, "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-quota" "S4StorageFull").for == "30m"
    && (ruleByAlert enabledCfg "s4-quota" "S4StorageFull").labels.severity == "critical"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StorageFull").annotations.summary
      == "OBJSTORE: more than 90 % of the 3 TiB stored"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StoragePlannedHigh").expr
      == ''label_replace(last_over_time(testns:s4_stored_planned_bytes[15m]) > 2638827906662, "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-quota" "S4StoragePlannedHigh").for == "1h"
    && (ruleByAlert enabledCfg "s4-quota" "S4StoragePlannedHigh").labels.severity == "warning"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4StoragePlannedHigh").annotations.summary
      == "OBJSTORE: the planned stored total (all volumes included) uses more than 80 % of the 3 TiB stored"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4LedgerGap").expr
      == ''label_replace(max(last_over_time(ledgerraw_s4_ledger_missing_hours[3h])) > 0, "host_name", "objstore", "", "")''
    && !(ruleByAlert enabledCfg "s4-quota" "S4LedgerGap" ? for)
    && (ruleByAlert enabledCfg "s4-quota" "S4LedgerGap").labels.severity == "warning"
    &&
      (ruleByAlert enabledCfg "s4-quota" "S4LedgerGap").annotations.summary
      == "OBJSTORE: the transfer ledger has hours it could not count; the window's total is too low"
  ) "all six s4-quota alerts must carry the exact expressions, durations, severities and summaries")

  # --- 2. Enabled: s4-health ------------------------------------------------------------
  (check "s4Quota/enabled-health-group" (
    (groupOf enabledCfg "s4-health").interval == "5m"
    &&
      map (r: r.record or r.alert) (rulesOf enabledCfg "s4-health") == [
        "testns:s4_share_bytes"
        "testns:s4_share_bytes"
        "testns:s4_share_used_bytes"
        "testns:s4_share_used_bytes"
        "S4ShareOver"
        "ObjstoreRequestErrors"
      ]
    &&
      (builtins.elemAt (rulesOf enabledCfg "s4-health") 0).expr
      == ''label_replace(vector(10737418240), "share", "alpha", "", "")''
    &&
      (builtins.elemAt (rulesOf enabledCfg "s4-health") 1).expr
      == ''label_replace(vector(21474836480), "share", "beta", "", "")''
    &&
      (builtins.elemAt (rulesOf enabledCfg "s4-health") 2).expr
      == ''label_replace(alpha_share_used_bytes{job="alpha"}, "share", "alpha", "", "")''
    &&
      (builtins.elemAt (rulesOf enabledCfg "s4-health") 3).expr
      == ''label_replace(beta_share_used_bytes{job="beta"}, "share", "beta", "", "")''
    &&
      (ruleByAlert enabledCfg "s4-health" "S4ShareOver").expr
      == ''label_replace(last_over_time(testns:s4_share_used_bytes[15m]) > on (share) last_over_time(testns:s4_share_bytes[15m]), "host_name", "objstore", "", "")''
    && (ruleByAlert enabledCfg "s4-health" "S4ShareOver").for == "1h"
    && (ruleByAlert enabledCfg "s4-health" "S4ShareOver").labels.severity == "warning"
    &&
      (ruleByAlert enabledCfg "s4-health" "S4ShareOver").annotations.summary
      == "OBJSTORE share {{ $labels.share }}: {{ $value | humanize1024 }}B used, above its share (no quota is enforced)"
    &&
      (ruleByAlert enabledCfg "s4-health" "ObjstoreRequestErrors").annotations.summary
      == "objstore request errors"
  ) "s4-health must record both shares, alert on share overuse, and append the extra health rules")

  # --- 3. Minimal --------------------------------------------------------------------------
  (check "s4Quota/minimal-stored-and-alerts"
    (
      (recordByName minimalCfg "s4-quota" "objns:s4_stored_bytes").expr
      == ''alpha_stored_bytes{job="alpha"}''
      && recordByName minimalCfg "s4-quota" "objns:s4_stored_planned_bytes" == null
      && recordByName minimalCfg "s4-quota" "testns:s4_stored_bytes" == null
      &&
        alertNames minimalCfg "s4-quota" == [
          "S4TransferProjectedOver"
          "S4TransferBurnFast"
          "S4StorageHigh"
          "S4StorageFull"
          "S4LedgerGap"
        ]
      && !(has "PROVISIONAL"
        (ruleByAlert minimalCfg "s4-quota" "S4TransferProjectedOver").annotations.summary
      )
      && groupOf minimalCfg "s4-health" == null
    )
    "without secondary/planned expressions and shares, no planned recording or alert and no health group"
  )

  (check "s4Quota/minimal-not-provisional-substitution" (
    has "prov=0" minimalLedgerText
    && has "text=/run/textfiles" minimalLedgerText
    && has "tb=16492674416640 sb=3298534883328" minimalLedgerText
  ) "the minimal fixture must substitute provisional=0 into the wrapped script")

  # --- 4. Negative assertions ----------------------------------------------------------------
  (check "s4Quota/missing-ledger-script-fails" (buildFails (
    withS4 (s4Fixture // { ledgerScript = null; })
  )) "a missing ledgerScript must fail evaluation")

  (check "s4Quota/empty-sources-fails" (buildFails (
    withS4 (s4Fixture // { sources = [ ]; })
  )) "empty sources must fail evaluation")
]
