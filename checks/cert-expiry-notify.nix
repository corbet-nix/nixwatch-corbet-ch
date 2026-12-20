# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/cert-expiry-notify.nix
#
# Pure function tests for lib/cert-expiry-notify.nix -- no NixOS eval-config anywhere in this
# file, since `toEpoch` and `rulesFor` are plain Nix functions over dates and row attrsets.
{ lib }:

let
  certExpiryNotify = import ../lib/cert-expiry-notify.nix { inherit lib; };
  check = name: ok: detail: { inherit name ok detail; };

  gateOnlyRows = [
    {
      name = "default-class-row";
      not_after = "2027-05-01";
      warn_days = 30;
      what = "Row without explicit class.";
      record = "synthetic/default-class-row";
    }
    {
      class = "gate";
      name = "explicit-gate-row";
      not_after = "2027-06-01";
      warn_days = 14;
      what = "Row with explicit gate class.";
      record = "synthetic/explicit-gate-row";
    }
  ];

  notifyRow = {
    class = "notify";
    name = "owner-token";
    not_after = "2027-02-13";
    warn_days = 21;
    what = "Synthetic owner-renewed token.";
    record = "synthetic/owner-token";
  };

  expectedRule = {
    alert = "credential-expiry-owner-token";
    expr = "vector(1802476800) - time() < 21 * 86400";
    for = "1h";
    labels = {
      severity = "warning";
      credential = "owner-token";
    };
    annotations = {
      summary = "Credential owner-token ends 2027-02-13.";
      description = "Synthetic owner-renewed token. Owner record: synthetic/owner-token.";
    };
  };

  mixedDefaultGroup = certExpiryNotify.rulesFor {
    rows = gateOnlyRows ++ [ notifyRow ];
  };

  mixedCustomGroup = certExpiryNotify.rulesFor {
    rows = gateOnlyRows ++ [ notifyRow ];
    groupName = "custom-expiry-notify";
  };
in
[
  (check "cert-expiry-notify/toEpoch-unix-epoch" (
    certExpiryNotify.toEpoch "1970-01-01" == 0
  ) "expected 1970-01-01 to convert to epoch second 0")

  (check "cert-expiry-notify/toEpoch-leap-day-400yr" (
    certExpiryNotify.toEpoch "2000-02-29" == 951782400
  ) "expected 2000-02-29 to convert to epoch second 951782400")

  (check "cert-expiry-notify/toEpoch-zero-padded-month" (
    certExpiryNotify.toEpoch "2027-02-13" == 1802476800
  ) "expected 2027-02-13 (zero-padded month 02) to convert to epoch second 1802476800")

  (check "cert-expiry-notify/toEpoch-malformed-date-fails" (
    !(builtins.tryEval (certExpiryNotify.toEpoch "2027/02/13")).success
  ) "expected malformed date \"2027/02/13\" to fail evaluation")

  (check "cert-expiry-notify/rulesFor-empty-on-gate-and-default-rows" (
    certExpiryNotify.rulesFor { rows = gateOnlyRows; } == [ ]
  ) "expected rulesFor to skip gate and default-class rows and return []")

  (check "cert-expiry-notify/rulesFor-default-group-and-exact-rule-shape"
    (
      mixedDefaultGroup == [
        {
          name = "credential-expiry-notify";
          rules = [ expectedRule ];
        }
      ]
    )
    "expected rulesFor to emit default groupName \"credential-expiry-notify\" and exact rule shape for notify rows"
  )

  (check "cert-expiry-notify/rulesFor-respects-custom-groupName" (
    mixedCustomGroup == [
      {
        name = "custom-expiry-notify";
        rules = [ expectedRule ];
      }
    ]
  ) "expected rulesFor to respect custom groupName")
]
