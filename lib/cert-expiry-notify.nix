# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/cert-expiry-notify.nix
#
# Pure Nix renderer for credential-expiry notification alert groups (vmalert / Prometheus rule
# groups). Given a list of credential rows, filters to `class == "notify"` (rows without `class`
# default to `"gate"`) and renders one metric-free alert rule per notify row using a constant
# UTC midnight epoch second (`vector(<epoch>) - time() < warn_days * 86400`), returning `[]` when
# no notify row exists.
#
# `not_after` (YYYY-MM-DD) becomes its epoch second at 00:00:00 UTC in pure Nix via Howard
# Hinnant's `days_from_civil` (days since 1970-01-01) over the split date; a malformed date fails
# evaluation (the match is asserted).
{ lib }:
let
  # lib.toInt refuses a zero-padded "02" (octal ambiguity), so the digit strings are read by position instead.
  digits = "0123456789";
  numOf =
    s:
    lib.foldl' (
      a: c: a * 10 + lib.lists.findFirstIndex (x: x == c) 0 (lib.stringToCharacters digits)
    ) 0 (lib.stringToCharacters s);
  toEpoch =
    date:
    let
      m = builtins.match "([0-9]+)-([0-9]+)-([0-9]+)" date;
      checked =
        assert lib.assertMsg (
          m != null
        ) "lib/cert-expiry-notify.nix: not_after \"${date}\" is not YYYY-MM-DD";
        m;
      y0 = numOf (lib.elemAt checked 0);
      mo = numOf (lib.elemAt checked 1);
      d = numOf (lib.elemAt checked 2);
      y = if mo <= 2 then y0 - 1 else y0;
      era = lib.div y 400;
      yoe = y - era * 400;
      mp = lib.mod (mo + 9) 12;
      doy = lib.div (153 * mp + 2) 5 + d - 1;
      doe = yoe * 365 + lib.div yoe 4 - lib.div yoe 100 + doy;
      days = era * 146097 + doe - 719468;
    in
    days * 86400;
  ruleOf = r: {
    alert = "credential-expiry-${r.name}";
    expr = "vector(${toString (toEpoch r.not_after)}) - time() < ${toString r.warn_days} * 86400";
    for = "1h";
    labels = {
      severity = "warning";
      credential = r.name;
    };
    annotations = {
      summary = "Credential ${r.name} ends ${r.not_after}.";
      description = "${r.what} Owner record: ${r.record}.";
    };
  };
  rulesFor =
    {
      rows,
      groupName ? "credential-expiry-notify",
    }:
    let
      notifyRows = lib.filter (r: (r.class or "gate") == "notify") rows;
    in
    lib.optional (notifyRows != [ ]) {
      name = groupName;
      rules = map ruleOf notifyRows;
    };
in
{
  inherit toEpoch rulesFor;
}
