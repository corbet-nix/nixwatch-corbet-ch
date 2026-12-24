# nixwatch

`nixwatch` owns two kinds of knowledge about a fleet: the outside-in liveness verdict, and the
in-cluster observability data that explains a verdict afterwards. It is one of the `nix*`
repositories that each own one concern of a NixOS fleet.

The repository exposes three module classes, two libraries and one package:

| Output | Plane | What it is |
|---|---|---|
| `nixosModules.nixwatch` / `.default` | NixOS host | Named liveness checks (`probe` or `heartbeat`), alert-on-transition through a named nixpush channel, plus the per-host `nixwatch.liveness` survey. |
| `nixidyModules.nixwatch` / `.default` | nixidy cluster | Six workload groups (metrics, logs, traces, shippers, dashboards, probers) declared through nixk3s's app grammar. |
| `homeManagerModules.watch` / `.default` | home-manager | Runs the cksk watch feed as a graphical-session service and renders its per-host config. |
| `lib.parseDurationSeconds` | pure | `lib/duration.nix`'s duration parser as a standalone function. |
| `lib.observability` | pure | The cluster catalogue in `lib/observability.nix`. |
| `packages.<system>.otelcol-agent` | package | A minimal OpenTelemetry Collector: the released static binary of the `cotl` repository, fetched by version and checksum (binary `otelcol-corbet`); `version.nix` holds the image tag. |

Delivery is not part of this repository. Every alert and heartbeat shells out to the `nixpush`
CLI (`nixpush send --channel <name> ...`); nixwatch holds no provider logic and no credentials.
nixpush is never a flake input. The same convention applies to sibling `nix*` modules: nixwatch
reads their option surfaces by name at eval time and degrades gracefully when they are absent.

## The host alarm half

`modules/default.nix` defines one systemd service + timer pair per check
(`nixwatch-check-<name>`). A check is one of two shapes:

- **`kind = "probe"` (default).** The `probe` shell snippet runs every `interval`; its last
  command's exit status is the verdict. A persisted last-known-good timestamp measures real
  elapsed time. Once failure has persisted past `deadline`, the check flips DOWN and alerts
  once; the next success flips it UP and alerts RECOVERED once. A tick that only confirms the
  current state never alerts again.
- **`kind = "heartbeat"`.** No probe and no state machine. Every tick sends an unconditional
  ALIVE beacon, so a receiver outside this module can treat silence as a fault.

Additional behaviour:

- **`gatedBy`** freezes a dependent check's tick (no probe, no state write, no alert) while the
  named check reads DOWN, so one root cause pages once.
- **`reAlertAfter`** repeats a persistent DOWN as `STILL DOWN` on the same channel and priority.
  The marker is `<stateDir>/.alerted-<name>`; recovery removes it. The module-wide default is
  `nixwatch.reAlertAfter`, overridable per check. It does not apply to heartbeats.
- **`recoverAfter`** adds recovery hysteresis: after a DOWN, the probe must succeed continuously
  for that span before it flips UP and alerts RECOVERED. The default is immediate recovery. It
  does not apply to heartbeats.
- **`deadline` shorter than `interval`** is a build error. With ticks only every `interval`, such
  a deadline could never be observed as satisfied.
- A probe runs under `timeout -k 5s <timeout> bash -c '<probe>'` with `set -uo pipefail` and no
  `set -e`; the probe's own exit status is data, not an engine failure.

A heartbeat's `deadline` is only text folded into the beacon message ("expect one at least every
..."). The module cannot notice that its own timer stopped firing. Closing that loop requires a
receiver with a missed-heartbeat timeout, or a human watching the channel.

### is-it-live

`modules/liveness.nix` adds a per-host survey, independent of `nixwatch.enable`. For each
declared subject it reports one line in one of five states:

| State | Meaning |
|---|---|
| `FRESH` | Enabled; all declared units are active; the declared health artifact is current. |
| `DOWN` | Enabled, but a unit is not active, the health domain reports bad, or the verify unit failed. |
| `STALE` | The health document's `validUntil` has passed, or the verify unit last ran before this boot. |
| `UNKNOWN` | No artifact is declared or readable, or its freshness cannot be decided. |
| `DISABLED` | The subject's `moduleEnabled` is false; nothing else is queried. |

A subject proves freshness in exactly one of two ways:

- **`healthFile`** (plus optional `healthDomain`) reads a JSON document with a top-level
  `validUntil` and an optional `.subjects.<domain>.state`. Expired reads STALE; absent or
  unreadable reads UNKNOWN; a current document whose own domain is not `green`, `up`, or `ok`
  reads DOWN.
- **`verifyUnit`** reads a oneshot unit in the nixboot-verify shape. `ExecMainStartTimestamp` is
  compared with the manager's `UserspaceTimestamp`; a unit that last ran before this boot reads
  STALE.

A subject with only `units` proves unit activity and nothing more, so it reports UNKNOWN.

`nixwatch-is-it-live` exits `0` when every enabled subject is FRESH, `1` when any is DOWN or
STALE, and `2` when nothing is DOWN/STALE but something is UNKNOWN. The script is not an
alerting engine; wire it through an ordinary probe check, for example:

```nix
nixwatch.checks.is-it-live = {
  probe = "${config.nixwatch.liveness.package}/bin/nixwatch-is-it-live; [ $? -eq 0 ]";
  interval = "5m";
  deadline = "15m";
  severity = "critical";
  channel = "ops-page";
};
```

Referencing `nixwatch.liveness.package` by store path is deliberate: a systemd oneshot's default
PATH is not `/run/current-system/sw/bin`.

## The cluster observability half

`modules/cluster.nix` is composed into a nixidy environment beside nixk3s and configures
nixk3s's consumer factory at the `nixwatch.cluster` option path. It declares six groups:

| Group | Selector | What it is | `exposure` / `slot` |
|---|---|---|---|
| `metrics.<name>` | `store` | time-series store | no |
| `logs.<name>` | `store` | log store | no |
| `traces.<name>` | `store` | trace store | no |
| `shippers.<name>` | `shipper` | per-node log shipper; keeps no data | no |
| `dashboards.<name>` | `dashboard` | what a person reads the pillars through | yes |
| `probers.<name>` | `prober` | active black-box checks with a status page | yes |

The catalogue in `lib/observability.nix` records, per entry, whether the software is on the
`observability` path or the `alarm` path, how it is delivered (`image`, or a vendor `chart`), its
ports, its state directories, its credentials, and how its declared retention reaches it
(`argument` or `config`).

Image deliveries are rendered through the app grammar as a Deployment and Service. Chart or
manifest deliveries are rendered as whole objects below the grammar, and an empty `manifests`
list makes the declaration a reference to an Application delivered elsewhere. The split is
published as `renderedByGrammar`, `renderedDirectly`, and `notRendered`.

The three pillars each require one growth term that prices them:

| Group | Growth term | Unit |
|---|---|---|
| `metrics` | `activeSeries` | simultaneous active series |
| `logs` | `ingestMiBPerDay` | mebibytes per day |
| `traces` | `sampledPercent` | whole percentage, 1–100 |

A store's `retention` must carry a unit (`30d`, `12h`, `90m`, `3600s`). `nixwatch.cluster.retention`
publishes pillar, retention, growth, and `enforced` per store; `enforced` is true only when the
retention reaches the process as a rendered argument.

The alarm path is one-directional. A prober has no option that names a store, no `namespace`
option, and no `reads` or `ships`. Every free-text string a prober carries (`targets.*.url`,
`env`, `args`) is scanned against the derived in-cluster addresses of the observability path; a
hit fails evaluation. When both paths are declared, the alarm namespace and every resolved
observability namespace must differ.

Dashboard data-source addresses and shipper push addresses are derived, not rendered. They are
published at `nixwatch.cluster.dashboardSources` and `nixwatch.cluster.shipperTargets` for the
consumer's own configuration files. A dashboard or shipper naming a chart-delivered store is
refused, because the chart owns its Service names and this module cannot derive an address the
chart creates. Prober targets are published raw at `nixwatch.cluster.proberTargets`.

## The home-manager watch feed

`home/watch.nix` fills `nixwatch.kiosk` on the home-manager plane. It does not build cksk: the
`package` is supplied from outside. When enabled it:

- adds the package to `home.packages`;
- writes `~/.config/cksk/config.json` with `gatus_url`, and optionally `socket_path`,
  `host_feed`, `relay_user`, and `relay_password_file`;
- runs `cksk` as the systemd user service `cksk-watch`, ordered after
  `graphical-session.target` and restarted on failure.

It is not the lock command. The locker owns idle/lock; this service only streams boards to a
kiosk display socket.

## Usage

### Host

```nix
# flake.nix
{
  inputs.nixwatch.url = "git+https://git.corbet.ch/corbet-nix/nixwatch-corbet-ch.git?allRefs=1";
  # nixpush is a separate import; nixwatch never pulls it in as an input.
  inputs.nixpush.url = "git+https://git.corbet.ch/corbet-nix/nixpush-corbet-ch.git?allRefs=1";

  outputs = { self, nixpkgs, nixwatch, nixpush, ... }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      modules = [
        nixwatch.nixosModules.default
        nixpush.nixosModules.default
        ./configuration.nix
      ];
    };
  };
}
```

```nix
# configuration.nix
nixwatch.enable = true;

nixwatch.checks.example-api = {
  probe = "curl -sf -o /dev/null --max-time 10 https://example.org/healthz";
  interval = "1m";
  deadline = "5m";
  severity = "critical";
  channel = "ops-page";
  title = "example API";
};

nixwatch.checks.example-watchdog-alive = {
  kind = "heartbeat";
  interval = "5m";
  deadline = "15m";
  severity = "info";
  channel = "ops-noise";
};

nixwatch.liveness.enable = true;
nixwatch.liveness.interval = "5m";
nixwatch.liveness.subjects.example-net = {
  moduleEnabled = true;
  units = [ "example-netd.service" ];
  healthFile = "/run/example-net/health.json";
  healthDomain = "firewall";
  title = "example network daemon";
};
```

Each check creates `nixwatch-check-<name>.service` and `.timer`; its state file is
`<stateDir>/<name>` (default state directory `/var/lib/nixwatch`):

```console
$ systemctl list-timers 'nixwatch-check-*'
$ cat /var/lib/nixwatch/example-api
UP 1785412860
```

### Cluster

```nix
nixidy.lib.mkEnv {
  inherit pkgs;
  modules = [
    nixk3s.nixidyModules.apps
    nixk3s.nixidyModules.addressing
    nixwatch.nixidyModules.default
    ./values.nix
  ];
}
```

```nix
# values.nix
nixidy.target.repository = "https://example.com/example-org/example-gitops.git";
nixidy.target.branch = "main";

nixk3s.appPlatform.hostPathNodeSelector."kubernetes.io/hostname" = "host-a";

nixwatch.cluster.platform = {
  namespace = "example-observability";
  alarmNamespace = "example-status";
  clusterDomain = "cluster.local";
  project = "example";
  origin = "nixwatch";        # only when the band model is in the render
};

nixwatch.cluster.metrics.example-metrics = {
  store = "victoria-metrics";
  version = "0.0.0";
  createNamespace = true;
  retention = "30d";
  activeSeries = 500000;
  state.data.hostPath = "/example/state/metrics";
};

nixwatch.cluster.dashboards.example-dashboard = {
  dashboard = "grafana";
  version = "0.0.0";
  slot = 96;
  exposure = "nb";
  reads = [ "example-metrics" ];
  state.data.hostPath = "/example/state/dashboard";
  credentials.adminPassword = {
    secret = "example-dashboard-admin";
    key = "password";
  };
};

nixwatch.cluster.probers.example-status = {
  prober = "gatus";
  version = "0.0.0";
  slot = 97;
  exposure = "nb";
  createNamespace = true;
  state.data.hostPath = "/example/state/status";
  targets.example-site.url = "https://example.org/healthz";
};
```

### Home-manager

```nix
{
  imports = [ nixwatch.homeManagerModules.default ];

  nixwatch.kiosk = {
    enable = true;
    package = pkgs.cksk;
    gatusUrl = "https://status.example.org";
  };
}
```

## Options reference

The cluster option surface is composed by nixk3s's `mkConsumerModule`. Options marked
*(factory)* are declared there and are the ones this module configures or consumes; all other
options are declared in this repository.

### `nixwatch.*` — `modules/default.nix`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixwatch.enable` | bool | `false` | Install and activate every declared check's service and timer. |
| `nixwatch.stateDir` | str | `"/var/lib/nixwatch"` | Directory for per-check state and re-alert pacing markers. Created `0700 root root`. |
| `nixwatch.reAlertAfter` | null or str | `"6h"` | Module-wide repeat interval for a check that stays DOWN; `null` disables repeats. |
| `nixwatch.checks` | attrs of submodule | `{ }` | Named checks; each name becomes `nixwatch-check-<name>`. |

### `nixwatch.checks.<name>.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `kind` | `"probe"` or `"heartbeat"` | `"probe"` | Selects the check shape. |
| `probe` | null or lines | `null` | Shell snippet; last command's exit status is the verdict. Required for probes, forbidden for heartbeats. |
| `interval` | str | required | Timer interval, as a duration (`30s`, `5m`, `2h`, `1d`, or bare seconds). |
| `deadline` | str | required | Failure/staleness span; must be at least `interval`. |
| `reAlertAfter` | null or str | `null` | Per-check repeat interval; `null` uses `nixwatch.reAlertAfter`. Forbidden for heartbeats. |
| `recoverAfter` | null or str | `null` | Continuous success span required before flipping UP; `null` recovers immediately. Forbidden for heartbeats. |
| `timeout` | str | `"30s"` | Limit on one probe run, enforced with a 5 s kill-after grace. Parsed but unused for heartbeats. |
| `severity` | `"info"`, `"warning"`, `"critical"` | `"warning"` | Maps to nixpush priority `low`, `default`, `urgent`. |
| `channel` | str | required | Name of a `nixpush.channels.<name>`; asserted to exist when nixpush is enabled. |
| `gatedBy` | null or str | `null` | Name of another check whose DOWN state freezes this check's tick. Self-reference and unknown names fail the build. |
| `title` | null or str | `null` | Label used in alert titles instead of the check name. |

### `nixwatch.liveness.*` — `modules/liveness.nix`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixwatch.liveness.enable` | bool | `false` | Install `nixwatch-is-it-live.service`, its timer, and the report script. |
| `nixwatch.liveness.interval` | str | `"5m"` | Survey interval; the service also runs at boot. |
| `nixwatch.liveness.subjects` | attrs of submodule | `{ }` | Named subjects to survey. |
| `nixwatch.liveness.package` | package | read-only | Built `nixwatch-is-it-live` script; reference it by store path from a probe. |

### `nixwatch.liveness.subjects.<name>.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `moduleEnabled` | bool | required | Whether the subject's own module is enabled; false reports DISABLED without querying anything. |
| `title` | null or str | `null` | Label used in report lines instead of the subject name. |
| `units` | list of str | `[ ]` | Unit names expected to be `active`. |
| `healthFile` | null or str | `null` | Path to a JSON document with a top-level `validUntil`. Mutually exclusive with `verifyUnit`. |
| `healthDomain` | null or str | `null` | Key under `.subjects` to read when the document reports several domains. Requires `healthFile`. |
| `verifyUnit` | null or str | `null` | Oneshot verify unit; freshness means it ran and passed this boot. Mutually exclusive with `healthFile`. |

A subject must declare at least one of `units`, `healthFile`, or `verifyUnit`; otherwise the
build fails.

### `nixwatch.cluster.platform.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `namespace` *(factory)* | str | required | Default namespace for observability-path workloads. |
| `alarmNamespace` | str | required | Namespace for every alarm-path workload; must differ from all resolved observability namespaces. |
| `clusterDomain` | str | `"cluster.local"` | Internal DNS suffix used to derive in-cluster addresses. |
| `project` *(factory)* | str | `"default"` (set here via `mkOptionDefault`) | Delivery project for workload Applications. |
| `origin` *(factory)* | null or str | `null` | Declaring-origin name handed to the band model when it is part of the render. |

### Workload options

These apply to all six groups at `<group>.<name>.<option>`. The selector option differs by
group and is listed under "Group-specific options".

| Option | Type | Default | Purpose |
|---|---|---|---|
| `enable` | bool | `true` | Whether to render this workload. |
| `project` | str | `platform.project` | Delivery project for this workload's Application. |
| `createNamespace` | bool | `false` | Whether this workload anchors its path's namespace. |
| `version` | null or str | `null` | Image tag for an image delivery; refused on chart deliveries. |
| `image` | null or str | `null` | Full image reference replacing the catalogue repository plus version; refused on chart deliveries. |
| `state` | attrs of submodule | `{ }` | Backing for each catalogue state directory. Keys must match the catalogue entry's directories exactly. |
| `state.<dir>.claim` | null or str | `null` | Existing PersistentVolumeClaim name. Exactly one of `claim` and `hostPath` is required. |
| `state.<dir>.hostPath` | null or str | `null` | Node path backing the directory. Exactly one of `claim` and `hostPath` is required. |
| `state.<dir>.hostPathType` | `"Directory"` or `"DirectoryOrCreate"` | `"Directory"` | Whether a missing node path fails or is created. |
| `credentials` | attrs of submodule | `{ }` | Secret references keyed by catalogue credential role. |
| `credentials.<role>.secret` | str | required | Secret name. |
| `credentials.<role>.key` | str | required | Key inside the Secret. |
| `env` | attrs of str | `{ }` | Extra plain environment merged over catalogue values. |
| `args` | list of str | `[ ]` | Arguments appended to catalogue arguments. |
| `manifests` | list of str | `[ ]` | Whole YAML objects for a chart or manifest delivery. Empty means a reference to another Application. |
| `adopt` *(factory)* | bool | `false` | Adopt existing objects; image deliveries only, refused on chart/manifest deliveries. |
| `namespace` *(factory)* | str | `platform.namespace` | Private namespace for an image-delivered observability workload; refused for chart/manifest deliveries and absent on probers. |
| `exposure` | `"internal"`, `"nb"`, `"public"` | `"internal"` | Reachability class. Only on dashboards and probers. |
| `slot` | null or unsigned int | `null` | Ordered fleet identity position. Only on dashboards and probers. |

### Group-specific options

| Option | Type | Default | Purpose |
|---|---|---|---|
| `metrics.<name>.store` *(factory)* | enum (catalogue key) | required | Selects a metrics catalogue entry. |
| `metrics.<name>.retention` | str | required | Retention with an explicit unit. |
| `metrics.<name>.activeSeries` | positive int | required | Expected simultaneously active series. |
| `logs.<name>.store` *(factory)* | enum (catalogue key) | required | Selects a logs catalogue entry. |
| `logs.<name>.retention` | str | required | Retention with an explicit unit. |
| `logs.<name>.ingestMiBPerDay` | positive int | required | Expected daily log ingest in MiB. |
| `traces.<name>.store` *(factory)* | enum (catalogue key) | required | Selects a traces catalogue entry. |
| `traces.<name>.retention` | str | required | Retention with an explicit unit. |
| `traces.<name>.sampledPercent` | int 1–100 | required | Percentage of traces the store is sized to keep. |
| `shippers.<name>.shipper` *(factory)* | enum (catalogue key) | required | Selects a shipper catalogue entry. |
| `shippers.<name>.ships` | str | required | Name of a declared, enabled, image-delivered log store. |
| `dashboards.<name>.dashboard` *(factory)* | enum (catalogue key) | required | Selects a dashboard catalogue entry. |
| `dashboards.<name>.authentication` | `"credentials"` or `"anonymous-admin"` | `"credentials"` | Access mode; `anonymous-admin` is refused on a public front and with credentials set. |
| `dashboards.<name>.reads` | list of str | `[ ]` | Declared store names; must be non-empty and must not name a chart-delivered store. |
| `probers.<name>.prober` *(factory)* | enum (catalogue key) | required | Selects a prober catalogue entry. |
| `probers.<name>.targets` | attrs of submodule | `{ }` | Black-box targets; must be non-empty. |
| `probers.<name>.targets.<target>.url` | str | required | Whole URL the prober dials. |

### Read-only cluster reports

| Option | Type | Purpose |
|---|---|---|
| `nixwatch.cluster.observabilityPath` | list of str | Workloads on the observability path. |
| `nixwatch.cluster.alarmPath` | list of str | Workloads on the alarm path. |
| `nixwatch.cluster.retention` | attrs of submodule | Per store: `pillar`, `retention`, `retentionSeconds`, `growth`, `enforced`. |
| `nixwatch.cluster.dashboardSources` | attrs of attrs of attrs of str | Dashboard → store → `{ pillar, url }`. |
| `nixwatch.cluster.shipperTargets` | attrs of attrs of str | Shipper → `{ store, url }`. |
| `nixwatch.cluster.proberTargets` | attrs of attrs of str | Prober → target → URL. |
| `nixwatch.cluster.unaddressed` | list of str | Workloads with no `slot` option at all. |
| `nixwatch.cluster.slots` | attrs of unsigned int | Workload → claimed slot. |
| `nixwatch.cluster.renderedByGrammar` *(factory)* | list of str | Workloads rendered as apps by the grammar. |
| `nixwatch.cluster.renderedDirectly` *(factory)* | list of str | Workloads rendered as whole objects below the grammar. |
| `nixwatch.cluster.clusterSlots` *(factory)* | attrs of unsigned int | The factory's slot report. |
| `nixwatch.cluster.notRendered` *(factory)* | list of str | Chart declarations delivered as a reference to another Application. |

### `nixwatch.kiosk.*` — `home/watch.nix`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixwatch.kiosk.enable` | bool | `false` | Install the package, write the config, and run `cksk-watch`. |
| `nixwatch.kiosk.package` | package | required | The cksk package; supplied from outside this repository. |
| `nixwatch.kiosk.gatusUrl` | str | required | Statuses API URL polled by the kiosk. |
| `nixwatch.kiosk.relayUser` | null or str | `null` | Login for a `ws://` or `wss://` relay. |
| `nixwatch.kiosk.relayPasswordFile` | null or str | `null` | File whose first line is the relay password; a path, never the value. |
| `nixwatch.kiosk.socketPath` | null or str | `null` | Display-server kiosk socket; `null` uses the binary's default under `$XDG_RUNTIME_DIR`. |
| `nixwatch.kiosk.hostFeedPath` | null or str | `null` | Host collector JSON input; `null` leaves network and pool rows as placeholders. |

## Integration with sibling repositories

Flake inputs:

| Input | Kind | Use |
|---|---|---|
| `nixpkgs` | external | Nixpkgs and NixOS library. |
| `nixidy` | external | Used by the cluster checks only. |
| `nixk3s` | family (`nix*`) | Supplies the app grammar used by the cluster checks and `mkConsumerModule`, which builds the exported cluster module. |

No sibling `nix*` repository lists `nixwatch` as a flake input. The host modules import neither
`nixidy` nor `nixk3s`.

`nixpush` is intentionally not an input. `modules/default.nix` reads
`config.nixpush.enable or false`, `config.nixpush.channels or { }`, and
`config.nixpush.package or null` at eval time. When nixpush is absent, channels are unvalidated
and `nixpush` is resolved from `$PATH`; when it is present, a check naming an undeclared channel
fails the build. The cluster half names no sibling module input. The cksk binary used by
`nixwatch.kiosk` is supplied by the consumer; this repository does not build it.

## Checks and tests

`checks = forAllSystems` exports these attributes. `nix flake check` evaluates and builds them
for the current system; `nix flake check --all-systems` additionally evaluates the other system.

`timer-reboot-proof` starts a virtual machine and is not in `checks`: it is in
`lib.checkSets.on-demand.<system>`, which neither `nix flake check` nor a CI job builds. By hand:
`nix build .#lib.checkSets.on-demand.x86_64-linux.timer-reboot-proof`.

| Check | Systems | What it verifies |
|---|---|---|
| `eval-tests` | `x86_64-linux`, `aarch64-linux` | Runs `checks/duration.nix`, `checks/assertions.nix`, and `checks/liveness-assertions.nix`; throws with the failed case names instead of producing an output. |
| `modules-evaluate` | both | Forces the composed host from `examples/host/configuration.nix` (no nixpush imported) to a toplevel derivation path. |
| `behavior-proof` | both | Runs the generated check scripts in the build sandbox against a fake `nixpush`: transition-only alerts, deadline crossing, heartbeat beacons, gate freeze/resume, `recoverAfter`, `reAlertAfter`, and probe timeout behaviour. |
| `liveness-behavior-proof` | both | Runs `nixwatch-is-it-live` against a fake `systemctl` and real JSON fixtures, covering all five states and the three-way exit code. |
| `timer-reboot-proof` | `x86_64-linux` | Boots a VM twice with `/var` preserved and delays `timers.target` past the check interval, proving the timer still fires in the second boot. |
| `cluster-eval` | `x86_64-linux` | Renders the cluster module through the real nixidy environment and asserts every refinement guard in both directions, including the separations that are unknown-option errors. |
| `cluster-render` | `x86_64-linux` | Parses the rendered manifests and asserts the rendered objects, the two namespaces, the published-not-rendered addresses, retention arguments, state mounts, and the shipper DaemonSet. |

The cluster checks exist only on `x86_64-linux` because their renderer parses schemas through
import-from-derivation, which cannot cross architectures without emulation. The host checks are
declared for both systems.

CI selects checks through `.ci/ccid.toml`: the `verify` job runs `native` and `list`, and the
manual `heavy` job runs `all-systems`. Both invoke `bash .ci/run-cached.sh`.

## Repository layout

| Path | Contents |
|---|---|
| `flake.nix` | `nixosModules`, `nixidyModules`, `homeManagerModules`, `lib.parseDurationSeconds`, `lib.observability`, `packages`, `checks`, `formatter`. |
| `modules/default.nix` | `nixwatch.*` check schema, assertions, systemd services and timers; imports `modules/liveness.nix`. |
| `modules/liveness.nix` | `nixwatch.liveness.*` subject schema, assertions, survey service and timer. |
| `modules/cluster.nix` | Configures nixk3s's consumer factory at `nixwatch.cluster.*`; adds path, cost, relationship, credential, and report adapters. |
| `lib/duration.nix` | Duration parser supporting `s`, `m`, `h`, `d`, and bare seconds. |
| `lib/runner.nix` | `mkCheckRunner`, the generated per-check shell script. |
| `lib/liveness.nix` | `mkLivenessReport`, the generated `nixwatch-is-it-live` script. |
| `lib/observability.nix` | The cluster catalogue: paths, delivery, ports, state, credentials, retention delivery. |
| `pkgs/otelcol-agent/` | The agent build: `default.nix` (the fetch of the `cotl` release by version and checksum), `version.nix` (the image tag; the ocb manifest lives in `cotl`). |
| `home/watch.nix` | `nixwatch.kiosk.*` home-manager module for the cksk watch feed. |
| `examples/host/configuration.nix` | Composed host used by `modules-evaluate`. |
| `examples/cluster/values.nix` | Cluster declaration rendered and asserted by the cluster checks. |
| `checks/` | The check expressions listed above. |
| `experiments/` | Open questions and `verify-upstream-coordinates.sh`, which checks catalogue coordinates against their registries. |
| `studies/` | Four write-ups: the one-directional rule, the three pillar groups, an unforced option, and timer seeding across a long initrd. |
| `LICENSE-MIT`, `LICENSE-APACHE` | Licence texts. |

## Status

Pre-alpha. Both halves are implemented and checked in:

- `nixosModules.nixwatch` / `.default`: probe and heartbeat checks, alert-on-transition,
  time-based `deadline`, `gatedBy`, `recoverAfter`, `reAlertAfter`, and `nixwatch.liveness`.
- `nixidyModules.nixwatch` / `.default`: the six workload groups, the three pillars with their
  growth terms, typed dashboard and shipper relationships, and the structural alarm-path
  separation.
- `homeManagerModules.watch` / `.default`: the cksk watch feed service and config.

Not yet established:

- No declaration written against the cluster half has run in a real cluster; growth terms are
  estimates and a config-file retention is published rather than reconciled
  (`experiments/README.md` #005 and #006).
- `gatedBy` cycle detection beyond direct self-reference is not implemented (#002).
- The jitter formula and the timeout backstop margin are unmeasured defaults (#003 and #004).
- `healthFile`/`verifyUnit` are proven against test fixtures, not against a real sibling module's
  writer.

## Related projects

`nixwatch` shares a design system with other small, independently usable projects:

- [nixpush](https://git.corbet.ch/corbet-nix/nixpush-corbet-ch) — the notification transport every
  alert and heartbeat is dispatched through. Referenced by channel name, never as a flake input.
- [nixk3s](https://git.corbet.ch/corbet-nix/nixk3s-corbet-ch) — the app grammar, consumer factory,
  and band model used by the cluster half.
- [nixstorage](https://git.corbet.ch/corbet-nix/nixstorage-corbet-ch) — a sibling using the same
  "enforced modules over documentation" and defensive sibling-read conventions.
- [nixpower](https://git.corbet.ch/corbet-nix/nixpower-corbet-ch) — another sibling in the same
  family.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
