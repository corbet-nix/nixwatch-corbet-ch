# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/backup-proofs-rules.nix
#
# Pure alert-rule generator for backup arrival proofs.
#
# Takes a list of registered backup proof records and returns either `[]`
# (when `backups` is empty) or a single-element list containing the alert
# group `{ name = groupName; rules = ...; }`.
#
# Per backup, three alert rules are emitted over the textfile metrics
# `corbet_backup_proof_last_success_timestamp_seconds`,
# `corbet_backup_proof_last_failure_timestamp_seconds`, and
# `corbet_backup_proof_deadline_seconds`:
#   - BackupProofFailed: newest failure is newer than newest pass
#   - BackupProofLate: newest pass is older than newest deadline
#   - BackupProofMissing: no pass within the window for one declared limit
#
# The `last_over_time` window is twice the declared limit (`periodSeconds + runSeconds`),
# clamped to at least 3600s.
{ lib }:
{
  backups,
  hostName ? (h: h),
  groupName ? "backup-proofs",
  multiHostName ? "drbd",
}:
let
  sel = metric: b: ''${metric}{backup="${b.backup}"}'';
  win = b: "${toString (lib.max 3600 (2 * (b.periodSeconds + b.runSeconds)))}s";
  last = metric: b: "max(last_over_time(${sel metric b}[${win b}]))";
  labels = b: {
    severity = "critical";
    backup = b.backup;
    host_name = if builtins.length b.hosts == 1 then hostName (lib.head b.hosts) else multiHostName;
  };
  rules = b: [
    {
      alert = "BackupProofFailed";
      expr = "${last "corbet_backup_proof_last_failure_timestamp_seconds" b} > (${last "corbet_backup_proof_last_success_timestamp_seconds" b} or vector(0))";
      for = "5m";
      labels = labels b;
      annotations.description = "The arrival proof of ${b.backup} (${b.unit}) failed after its last pass: the destination does not hold the last run (journalctl -u backup-proof-${b.backup}).";
    }
    {
      alert = "BackupProofLate";
      expr = "time() - ${last "corbet_backup_proof_last_success_timestamp_seconds" b} > ${last "corbet_backup_proof_deadline_seconds" b}";
      for = "5m";
      labels = labels b;
      annotations.description = "The last proven run of ${b.backup} (${b.unit}) is older than its limit (the schedule's period plus the measured run).";
    }
    {
      alert = "BackupProofMissing";
      expr = "absent_over_time(${sel "corbet_backup_proof_last_success_timestamp_seconds" b}[${win b}])";
      for = "${toString (b.periodSeconds + b.runSeconds)}s";
      labels = labels b;
      annotations.description = "No proven run of ${b.backup} (${b.unit}) has reached the box within one limit of the registration.";
    }
  ];
in
lib.optional (backups != [ ]) {
  name = groupName;
  rules = lib.concatMap rules backups;
}
