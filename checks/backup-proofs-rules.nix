# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/backup-proofs-rules.nix
#
# Pure function tests for lib/backup-proofs-rules.nix -- no NixOS eval-config and no file
# reads anywhere in this file. Exercises empty input, single-host identity and custom
# hostName mapping, multi-host default and custom multiHostName, groupName default and
# override, the 3600s lookback window clamp on short deadlines, and unclamped windows on
# long deadlines.
{ lib }:

let
  backupProofsRules = import ../lib/backup-proofs-rules.nix { inherit lib; };
  check = name: ok: detail: { inherit name ok detail; };

  singleHostBackup = {
    backup = "alpha-data";
    unit = "backup-alpha-data.service";
    hosts = [ "node-alpha" ];
    periodSeconds = 3600;
    runSeconds = 300;
  };

  multiHostBackup = {
    backup = "replicated-pool";
    unit = "backup-replicated-pool.service";
    hosts = [
      "node-a"
      "node-b"
    ];
    periodSeconds = 3600;
    runSeconds = 300;
  };

  shortDeadlineBackup = {
    backup = "fast-stream";
    unit = "backup-fast-stream.service";
    hosts = [ "node-short" ];
    periodSeconds = 300;
    runSeconds = 60;
  };

  longDeadlineBackup = {
    backup = "daily-archive";
    unit = "backup-daily-archive.service";
    hosts = [ "node-long" ];
    periodSeconds = 86400;
    runSeconds = 3600;
  };

  emptyGroups = backupProofsRules { backups = [ ]; };

  singleDefault = backupProofsRules { backups = [ singleHostBackup ]; };
  singleDefaultGroup = builtins.head singleDefault;
  singleDefaultRules = singleDefaultGroup.rules;

  singleMapped = backupProofsRules {
    backups = [ singleHostBackup ];
    groupName = "custom-backup-proofs";
    hostName = h: if h == "node-alpha" then "alpha-mapped" else h;
  };
  singleMappedGroup = builtins.head singleMapped;

  multiDefault = backupProofsRules { backups = [ multiHostBackup ]; };
  multiDefaultRules = (builtins.head multiDefault).rules;

  multiCustom = backupProofsRules {
    backups = [ multiHostBackup ];
    multiHostName = "cluster-shared";
  };
  multiCustomRules = (builtins.head multiCustom).rules;

  shortRules =
    (builtins.head (backupProofsRules {
      backups = [ shortDeadlineBackup ];
    })).rules;
  shortFailed = builtins.elemAt shortRules 0;
  shortLate = builtins.elemAt shortRules 1;
  shortMissing = builtins.elemAt shortRules 2;

  longRules =
    (builtins.head (backupProofsRules {
      backups = [ longDeadlineBackup ];
    })).rules;
  longFailed = builtins.elemAt longRules 0;
  longLate = builtins.elemAt longRules 1;
  longMissing = builtins.elemAt longRules 2;
in
[
  (check "backup-proofs-rules/empty-returns-empty-list" (
    emptyGroups == [ ]
  ) "expected empty backups list to return []")

  (check "backup-proofs-rules/default-group-name-and-three-alerts" (
    builtins.length singleDefault == 1
    && singleDefaultGroup.name == "backup-proofs"
    &&
      map (r: r.alert) singleDefaultRules == [
        "BackupProofFailed"
        "BackupProofLate"
        "BackupProofMissing"
      ]
  ) "expected one group named \"backup-proofs\" with the three alert rules in order")

  (check "backup-proofs-rules/the-message-names-the-backup-and-says-it-is-missing" (builtins.all (
    r: builtins.match "The backup alpha-data is missing: [^.]*\\." r.annotations.description != null
  ) singleDefaultRules) "expected every message to be one plain sentence that names the backup and says that it is missing")

  (check "backup-proofs-rules/single-host-default-identity" (builtins.all
    (
      r:
      r.labels == {
        severity = "critical";
        backup = "alpha-data";
        host_name = "node-alpha";
      }
    )
    singleDefaultRules
  ) "expected single-host backup with default hostName to keep host_name = \"node-alpha\"")

  (check "backup-proofs-rules/single-host-custom-mapping-and-group-name" (
    singleMappedGroup.name == "custom-backup-proofs"
    && builtins.all (r: r.labels.host_name == "alpha-mapped") singleMappedGroup.rules
  ) "expected custom hostName mapping and groupName override to apply to all emitted rules")

  (check "backup-proofs-rules/multi-host-default-drbd" (builtins.all (
    r: r.labels.host_name == "drbd"
  ) multiDefaultRules) "expected multi-host backup to default host_name to \"drbd\"")

  (check "backup-proofs-rules/multi-host-custom-name" (builtins.all (
    r: r.labels.host_name == "cluster-shared"
  ) multiCustomRules) "expected multi-host backup to honor custom multiHostName")

  (check "backup-proofs-rules/short-deadline-clamps-window-to-3600s"
    (
      shortFailed.expr
      == ''max(last_over_time(corbet_backup_proof_last_failure_timestamp_seconds{backup="fast-stream"}[3600s])) > (max(last_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="fast-stream"}[3600s])) or vector(0))''
      &&
        shortLate.expr
        == ''time() - max(last_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="fast-stream"}[3600s])) > max(last_over_time(corbet_backup_proof_deadline_seconds{backup="fast-stream"}[3600s]))''
      &&
        shortMissing.expr
        == ''absent_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="fast-stream"}[3600s])''
      && shortMissing.for == "360s"
      && shortFailed.for == "5m"
      && shortLate.for == "5m"
    )
    "expected periodSeconds=300 runSeconds=60 to clamp window to 3600s while keeping BackupProofMissing for = \"360s\""
  )

  (check "backup-proofs-rules/long-deadline-uses-180000s-window-and-90000s-for"
    (
      longFailed.expr
      == ''max(last_over_time(corbet_backup_proof_last_failure_timestamp_seconds{backup="daily-archive"}[180000s])) > (max(last_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="daily-archive"}[180000s])) or vector(0))''
      &&
        longLate.expr
        == ''time() - max(last_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="daily-archive"}[180000s])) > max(last_over_time(corbet_backup_proof_deadline_seconds{backup="daily-archive"}[180000s]))''
      &&
        longMissing.expr
        == ''absent_over_time(corbet_backup_proof_last_success_timestamp_seconds{backup="daily-archive"}[180000s])''
      && longMissing.for == "90000s"
    )
    "expected periodSeconds=86400 runSeconds=3600 to use 180000s window and BackupProofMissing for = \"90000s\""
  )
]
