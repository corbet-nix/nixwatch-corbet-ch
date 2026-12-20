# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/otelcol-agent.nix
#
# Pure evaluation tests for pkgs/otelcol-agent, pkgs/otelcol-agent/version.nix,
# and lib/otelcol-image.nix. No builds or network fetches occur during evaluation.
{ pkgs, lib }:

let
  otelcolVersion = import ../pkgs/otelcol-agent/version.nix;
  otelcolImage = import ../lib/otelcol-image.nix;

  otelcolAgent = pkgs.callPackage ../pkgs/otelcol-agent { };
  defaultImage = otelcolImage {
    inherit pkgs;
    otelcol = otelcolAgent;
  };
  customImage = otelcolImage {
    inherit pkgs;
    otelcol = otelcolAgent;
    name = "example/otelcol";
    tag = "custom";
  };

  defaultImageDrvPath = builtins.unsafeDiscardStringContext defaultImage.drvPath;
  check = name: ok: detail: { inherit name ok detail; };
in
[
  (check "otelcol-agent/version-nix" (
    otelcolVersion == "0.155.0-agent2"
  ) "expected pkgs/otelcol-agent/version.nix to be \"0.155.0-agent2\", got \"${otelcolVersion}\"")
]
++ lib.optionals (pkgs.stdenv.hostPlatform.system == "x86_64-linux") [
  (check "otelcol-agent/version" (
    otelcolAgent.version == "0.1.0"
  ) "expected otelcol-agent version to be \"0.1.0\", got \"${otelcolAgent.version}\"")

  (check "otelcol-agent/src-urls" (
    otelcolAgent.src.urls == [
      "https://git.corbet.ch/corbet-telemetry/cotl/releases/download/v0.1.0/otelcol-corbet-v0.1.0-x86_64-unknown-linux-musl"
    ]
  ) "expected otelcol-agent src.urls to point to corbet-telemetry/cotl v0.1.0 release")

  (check "otelcol-agent/src-output-hash" (
    otelcolAgent.src.outputHash == "sha256-cxd/9NwVJm2MCcKoGnA/+lzAL9IcjkgsjAeKUk5ScPk="
  ) "expected otelcol-agent src.outputHash to match the pinned release SRI hash")

  (check "otelcol-image/default-name" (
    defaultImage.imageName == "corbet/otelcol"
  ) "expected default imageName to be \"corbet/otelcol\", got \"${defaultImage.imageName}\"")

  (check "otelcol-image/default-tag" (
    defaultImage.imageTag == "0.1.0"
  ) "expected default imageTag to be \"0.1.0\", got \"${defaultImage.imageTag}\"")

  (check "otelcol-image/default-drv-path-non-empty" (
    lib.isString defaultImageDrvPath && builtins.stringLength defaultImageDrvPath > 0
  ) "expected default otelcol-image drvPath to be a non-empty string")

  (check "otelcol-image/custom-name" (
    customImage.imageName == "example/otelcol"
  ) "expected overridden imageName to be \"example/otelcol\", got \"${customImage.imageName}\"")

  (check "otelcol-image/custom-tag" (
    customImage.imageTag == "custom"
  ) "expected overridden imageTag to be \"custom\", got \"${customImage.imageTag}\"")
]
