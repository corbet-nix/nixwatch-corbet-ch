# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/heartbeat-shim.nix
#
# Eval-time tests for modules/heartbeat-shim.nix (`nixwatch.heartbeatShim`):
#   1. Disabled by default: `systemd.services` does not define `heartbeat-shim`.
#   2. Enabled with defaults: `heartbeat-shim.service` exists with expected
#      description, ordering, `ConditionPathIsDirectory`, `ExecStart` (without
#      `--forward`), and all hardening fields.
#   3. Enabled with `forward`: `ExecStart` includes `--forward <url>`.
#   4. Negative assertion: `enable = true` with `script = null` fails forcing
#      `system.build.toplevel.drvPath`.
#   5. Negative assertion: non-loopback `listen` fails forcing
#      `system.build.toplevel.drvPath`.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  heartbeatShimModule,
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

  dummyScript = pkgs.writeText "shim.py" "# dummy\n";

  evalShim =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        heartbeatShimModule
        extraConfig
        bareStubs
      ];
    }).config;

  buildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalShim extraConfig).system.build.toplevel.drvPath true))
    .success;

  check = name: ok: detail: { inherit name ok detail; };

  # 1. Disabled by default
  disabledCfg = evalShim { };

  # 2. Enabled with defaults
  defaultModule = {
    nixwatch.heartbeatShim = {
      enable = true;
      script = dummyScript;
    };
  };
  defaultCfg = evalShim defaultModule;
  defaultUnit = defaultCfg.systemd.services.heartbeat-shim;

  # 3. Enabled with forward URL
  forwardModule = {
    nixwatch.heartbeatShim = {
      enable = true;
      script = dummyScript;
      forward = "http://127.0.0.1:9000";
    };
  };
  forwardCfg = evalShim forwardModule;
  forwardExec = forwardCfg.systemd.services.heartbeat-shim.serviceConfig.ExecStart;

  # IPv6 loopback also accepted
  ipv6Module = {
    nixwatch.heartbeatShim = {
      enable = true;
      script = dummyScript;
      listen = "::1:8481";
    };
  };
in
[
  # --- 1. Disabled by default ---------------------------------------------------
  (check "heartbeat-shim/disabled-by-default" (
    !(disabledCfg.systemd.services ? heartbeat-shim)
  ) "disabled module must not define systemd.services.heartbeat-shim")

  # --- 2. Enabled with defaults -------------------------------------------------
  (check "heartbeat-shim/enabled-defaults-build-cleanly" (
    !(buildFails defaultModule)
  ) "enabled module with default options and a script must pass assertions and evaluate toplevel")

  (check "heartbeat-shim/enabled-defaults-unit-and-hardening" (
    defaultCfg.systemd.services ? heartbeat-shim
    && defaultUnit.description == "Heartbeat shim: record each sender's success as a textfile metric"
    && defaultUnit.wantedBy == [ "multi-user.target" ]
    && defaultUnit.after == [ "systemd-tmpfiles-setup.service" ]
    && defaultUnit.unitConfig.ConditionPathIsDirectory == "/var/lib/node-exporter-textfile"
    && lib.hasInfix "--listen 127.0.0.1:8481" defaultUnit.serviceConfig.ExecStart
    && lib.hasInfix "--textfile /var/lib/node-exporter-textfile/heartbeat.prom" defaultUnit.serviceConfig.ExecStart
    && !(lib.hasInfix "--forward" defaultUnit.serviceConfig.ExecStart)
    && defaultUnit.serviceConfig.Restart == "always"
    && defaultUnit.serviceConfig.RestartSec == "5s"
    && defaultUnit.serviceConfig.ProtectSystem == "strict"
    && defaultUnit.serviceConfig.ReadWritePaths == [ "/var/lib/node-exporter-textfile" ]
    && defaultUnit.serviceConfig.ProtectHome == true
    && defaultUnit.serviceConfig.PrivateTmp == true
    && defaultUnit.serviceConfig.NoNewPrivileges == true
    &&
      defaultUnit.serviceConfig.RestrictAddressFamilies == [
        "AF_INET"
        "AF_INET6"
      ]
  ) "enabled unit must match expected ordering, ExecStart without --forward, and hardening fields")

  # --- 3. Enabled with forward --------------------------------------------------
  (check "heartbeat-shim/enabled-with-forward" (
    !(buildFails forwardModule) && lib.hasInfix "--forward http://127.0.0.1:9000" forwardExec
  ) "enabled module with forward must include --forward http://127.0.0.1:9000 in ExecStart")

  (check "heartbeat-shim/enabled-ipv6-loopback" (
    !(buildFails ipv6Module)
  ) "enabled module with ::1:8481 loopback listen address must evaluate cleanly")

  # --- 4. Negative assertions ---------------------------------------------------
  (check "heartbeat-shim/null-script-fails" (buildFails {
    nixwatch.heartbeatShim = {
      enable = true;
      script = null;
    };
  }) "enable = true with script = null must fail forcing system.build.toplevel.drvPath")

  (check "heartbeat-shim/non-loopback-listen-fails" (buildFails {
    nixwatch.heartbeatShim = {
      enable = true;
      script = dummyScript;
      listen = "0.0.0.0:8481";
    };
  }) "non-loopback listen = 0.0.0.0:8481 must fail forcing system.build.toplevel.drvPath")
]
