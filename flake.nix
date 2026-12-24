# SPDX-License-Identifier: MIT OR Apache-2.0
{
  description = "Both halves of knowing whether a host is healthy: the outside-in alarm half -- named liveness checks (probe or heartbeat), a staleness deadline per check, gate relationships so one shared root cause pages once instead of fanning out, dispatched through a named nixpush channel -- and the in-cluster observability half, metrics and dashboards and traces, which explains afterwards what the alarm only announced. Never a notification transport (delivery is nixpush's job, no API keys here), and never any one operator's monitoring policy -- see README.md.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Deliberately NO nixpush input. nixwatch names a nixpush channel and reads
    # `config.nixpush.{enable,channels,package}` defensively at eval time (see
    # modules/default.nix's own header) -- the same "read a sibling by name, never as a flake
    # input" convention this design-system family uses between PEER repos, reserved for
    # genuinely lower layers instead (this family's own examples: nixvps, nixtest).

    # nixidy remains checks-only. nixk3s supplies both the real grammar used by those checks and
    # the shared consumer factory that constructs the exported cluster module. The host modules
    # still reach into neither input.
    nixidy = {
      url = "github:arnarg/nixidy";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixk3s = {
      url = "git+https://git.corbet.ch/corbet-nix/nixk3s-corbet-ch.git";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixidy.follows = "nixidy";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixidy,
      nixk3s,
    }:
    let
      lib = nixpkgs.lib;
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs supportedSystems;
      pkgsFor = system: import nixpkgs { inherit system; };

      # THE CLUSTER CHECKS EXIST ON ONE SYSTEM, DELIBERATELY, and it is worth being precise about
      # why rather than letting it look like an oversight.
      #
      # The renderer parses schemas through import-from-derivation: EVALUATING the cluster checks
      # requires BUILDING a YAML parser for the system they are declared under. A machine cannot
      # build for another architecture without emulation, so declaring them for both would not check
      # anything twice -- it would make `nix flake check --all-systems` fail on whichever
      # architecture CI is not running, with a platform mismatch that says nothing about this
      # repository.
      #
      # And there is nothing to gain from the second copy: what these checks assert is rendered
      # YAML, whose content does not vary by architecture at all. That is exactly NOT true of the
      # host half, which composes a real NixOS system, so those checks stay on both.
      clusterCheckSystem = "x86_64-linux";

      allChecks = forAllSystems (
        system:
        import ./checks {
          pkgs = pkgsFor system;
          inherit
            lib
            nixpkgs
            system
            nixidy
            ;
          withCluster = system == clusterCheckSystem;
          nixwatchModule = self.nixosModules.nixwatch;
          otelcolAgentModule = self.nixosModules.otelcolAgent;
          storeModule = self.nixosModules.store;
          boxModule = self.nixosModules.box;
          s4QuotaModule = self.nixosModules.s4Quota;
          heartbeatShimModule = self.nixosModules.heartbeatShim;
          textfilesModule = self.nixosModules.textfiles;
          cgroupCpuModule = self.nixosModules.cgroupCpuMetrics;
          conductorModule = self.nixosModules.conductorMetrics;
          trainModule = self.nixosModules.trainMetrics;
          publishedStateModule = self.nixosModules.publishedState;
          cotkModule = self.nixosModules.cotk;
          batteryLogModule = self.nixosModules.batteryLog;
          nfsLatencyModule = self.nixosModules.nfsLatency;
          clusterModule = self.nixidyModules.nixwatch;
          appsModule = nixk3s.nixidyModules.apps;
          addressingModule = nixk3s.nixidyModules.addressing;
        }
      );
    in
    {
      # The ALARM half: each host's own timers, outside everything they watch.
      nixosModules.nixwatch = ./modules/default.nix;
      nixosModules.default = self.nixosModules.nixwatch;

      # Opt-in plain-host OpenTelemetry Collector module (usable on NixOS and system-manager).
      nixosModules.otelcolAgent = ./modules/otelcol-agent.nix;
      systemManagerModules.otelcolAgent = ./modules/otelcol-agent.nix;

      # Opt-in observability store module (loopback VictoriaMetrics, vmalert,
      # Alertmanager to ntfy, and node_exporter).
      nixosModules.store = ./modules/store.nix;

      # Opt-in generic observability box runtime (sealed datagram intake,
      # board generation, tiles server, optional VictoriaLogs, egress quota,
      # read-only query account), composed alongside the store module.
      nixosModules.box = ./modules/box.nix;

      # Opt-in generic object-storage quota ledger and alert rules,
      # composed alongside the store (and optionally the box).
      nixosModules.s4Quota = ./modules/s4-quota.nix;

      # Opt-in loopback HTTP heartbeat shim writing Prometheus textfile metrics.
      nixosModules.heartbeatShim = ./modules/heartbeat-shim.nix;

      # Opt-in host metric textfile writer module (usable on NixOS and system-manager).
      nixosModules.textfiles = ./modules/textfiles.nix;
      systemManagerModules.textfiles = ./modules/textfiles.nix;

      # Opt-in cotk key trust-state metrics (caller supplies the release package and inventory file).
      nixosModules.cotk = ./modules/cotk.nix;

      # Opt-in D9 metric writer modules (caller supplies each writer script).
      nixosModules.cgroupCpuMetrics = ./modules/cgroup-cpu-metrics.nix;
      nixosModules.conductorMetrics = ./modules/fra-conductor-metrics.nix;
      nixosModules.trainMetrics = ./modules/train-metrics.nix;
      nixosModules.publishedState = ./modules/published-state-metrics.nix;

      # Opt-in battery discharge session logger (caller supplies the script;
      # usable on NixOS and system-manager).
      nixosModules.batteryLog = ./modules/battery-log.nix;
      systemManagerModules.batteryLog = ./modules/battery-log.nix;

      # Opt-in per-minute NFS client latency logger (caller supplies the
      # script; usable on NixOS and system-manager).
      nixosModules.nfsLatency = ./modules/nfs-latency.nix;
      systemManagerModules.nfsLatency = ./modules/nfs-latency.nix;

      # The OBSERVABILITY half, plus the one piece of the alarm path that lives in a cluster.
      # Composed into a nixidy environment ALONGSIDE the app grammar, which declares the options
      # this module defines into -- see modules/cluster.nix's own header. The two halves share no
      # evaluation, which is the strongest possible form of "the alarm path does not depend on the
      # observability path": there is no import between them in either direction.
      nixidyModules.nixwatch = import ./modules/cluster.nix {
        mkConsumerModule = nixk3s.lib.mkConsumerModule;
      };
      nixidyModules.default = self.nixidyModules.nixwatch;

      # The cluster catalogue, for inspection without re-reading the file.
      lib.observability = import ./lib/observability.nix { };

      # The home-manager plane: runs the cksk watch feed (built and released from its
      # own product repository, corbet-labs/cksk -- this repo does not build cksk)
      # as an ordinary graphical-session service that streams to whatever display server
      # (nixlock today, clck tomorrow) runs in the same session -- NOT a lock command;
      # the locker only ever receives frames. See home/watch.nix's own header.
      homeManagerModules.watch = ./home/watch.nix;
      homeManagerModules.default = self.homeManagerModules.watch;

      # The agent: the released minimal OpenTelemetry Collector (the cotl release, fetched by version and
      # checksum) for hosts and node images. Its recipe takes nothing but nixpkgs, so a caller can also use it
      # with its own package set from "${nixwatch}/pkgs/otelcol-agent" (and read the image tag from its version.nix).
      packages = forAllSystems (system: {
        otelcol-agent = (pkgsFor system).callPackage ./pkgs/otelcol-agent { };
      });

      # The pure duration parser, exposed standalone -- the same "expose the builder function
      # for anyone who wants it without the module system" reasoning nixstorage uses for its
      # own `lib.buildLayoutImage`/`lib.partitionRoles`.
      lib.parseDurationSeconds = (import ./lib/duration.nix { inherit lib; }).toSeconds;

      # Container image builder for otelcol-agent, callable with any nixpkgs and otelcol derivation.
      lib.otelcolImage = import ./lib/otelcol-image.nix;

      # Pure outside-probe generator (probesOf, render -> toml + alert rules).
      lib.watchOutside = import ./lib/watch-outside.nix { inherit lib; };

      # Pure alert-rule generator for backup arrival proofs.
      lib.backupProofsRules = import ./lib/backup-proofs-rules.nix { inherit lib; };

      # Pure credential-expiry notification rule renderer (`toEpoch` and `rulesFor`).
      lib.certExpiryNotify = import ./lib/cert-expiry-notify.nix { inherit lib; };

      # Pure OpenTelemetry Collector config builder for foveal telemetry collection.
      lib.fovealCollection = import ./lib/foveal-collection.nix { inherit lib; };

      # The tests that start a machine. No CI job starts them; a CI run names them as NOT run (.ci/not-run.sh).
      # By hand, on a machine with /dev/kvm: nix build -L .#NAME
      lib.checkSets.on-demand = [
        "timer-reboot-proof"
      ];

      # What `nix flake check` builds, here and in CI: every test except those on demand.
      checks = forAllSystems (system: removeAttrs self.legacyPackages.${system} self.lib.checkSets.on-demand);

      # Every test by its name. Not under `checks`, because `nix flake check` builds all there is; of this output it
      # builds nothing.
      legacyPackages = allChecks;

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
    };
}
