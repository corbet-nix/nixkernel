# nixkernel

One of the `nix*` repositories that each own one concern of a NixOS fleet. nixkernel owns the kernel
a host boots: it selects the CachyOS kernel package built for the CPU level the host can run, pairs
it with the matching `zfs_cachyos`, refuses at evaluation a level the declared CPU cannot run, keeps
a fallback boot entry on the generic kernel in every generation, and verifies the live CPU after
boot.

The kernel source is [xddxdd/nix-cachyos-kernel](https://github.com/xddxdd/nix-cachyos-kernel). It
is a flake input of the consumer, not of this repository; `nixkernel.source` (or the source's
overlay, which provides `pkgs.cachyosKernels`) hands its package sets to the module.

## How it works

A kernel built with `-march=x86-64-v3` or `-march=znver4` does not run slower on a CPU that lacks
the instructions: it faults in early boot, before any handler exists, and the machine does not come
back. That requirement lives in the tail of a package name
(`linuxPackages-cachyos-latest-lto-zen4`), which nothing checks against the CPU it is about to run
on. A virtual machine adds a second failure: the provider can move it to an older host after it was
deployed.

nixkernel addresses both with three guards:

| Guard | When | What |
|---|---|---|
| 1. Refusal | evaluation | A level the declared CPU cannot run is an assertion failure that names the missing items, however the level was chosen. |
| 2. Fallback entry | every boot | A specialisation `generic-kernel` (the same system on nixpkgs' kernel and its stock ZFS) stays in every generation's boot menu. |
| 3. `nixkernel-verify` | after boot | A oneshot unit reads `/proc/cpuinfo` and **fails**, naming the missing flags, when any processor lacks what the level needs. A deploy health gate should require it to be active. |

Selection falls back to `generic` when no preferred level is both runnable and offered. That is never
an error and never silent: a warning says whether the CPU facts are missing or the line offers
nothing usable.

## Levels

A level is named the way the kernel source suffixes its package sets:
`linuxPackages-cachyos-<line>[-lto][-<level>]`.

| Level | Package-set suffix | Needs |
|---|---|---|
| `generic` | none: nixpkgs' kernel, stock ZFS | nothing |
| `x86_64-v1` | (none) | nothing declared; the source publishes x86-64 builds only |
| `x86_64-v2` .. `x86_64-v4` | `-x86_64-vN` | `nixcpu.arch = "x86_64"` and `nixcpu.microarch` at that level; recorded `nixcpu.features`, when present, must contain every flag of the level |
| `zen4` | `-zen4` | AMD, `x86_64-v4`, and the recorded `-march=znver4` flags (AVX-512 VBMI2/BF16, GFNI, VAES, ...) |
| `znver5` | `-znver5` | as `zen4`, plus the Zen 5 flags |

`nixkernel.level` defaults to the first entry of `nixkernel.preference`
(`znver5`, `zen4`, `x86_64-v4`, `x86_64-v3`) that the declared CPU runs and the source offers, and
to `generic` when none does, with a warning that says why. A level the source does not offer is
skipped, so a later lock bump that brings it adopts it. Forcing a level is allowed; the refusal still
applies. The flag lists are `/proc/cpuinfo` names in [`lib/levels.nix`](lib/levels.nix), shared by
the evaluation and the post-boot unit so the two cannot disagree.

The declared `microarch` caps the choice: flags recorded beyond it do not raise the level. Flags are
checked per processor; every processor of the host must satisfy the level.

## Usage

The flake exposes `nixosModules.nixkernel` (also `nixosModules.default`), `nixosModules.pinned`
for an already-evaluated kernel and ZFS pair (see `nixkernel.pinned` below), and the level
catalogue as `lib.levels`. The modules evaluate against the `pkgs` and `lib` of the consumer's
system.

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixkernel.url = "git+https://git.corbet.ch/corbet-nix/nixkernel.git";
    nixkernel.inputs.nixpkgs.follows = "nixpkgs";
    nixcpu.url = "git+https://git.corbet.ch/corbet-nix/nixcpu-corbet-ch.git";
    # The kernel source. Its nixpkgs must NOT follow yours: the binary cache holds the kernels
    # only for the source's own pin.
    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/release";
  };

  outputs = { nixpkgs, nixkernel, nixcpu, nix-cachyos-kernel, ... }: {
    nixosConfigurations.example = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixcpu.nixosModules.nixcpu
        nixkernel.nixosModules.nixkernel
        ({ pkgs, ... }: {
          nixcpu = {
            enable = true;
            arch = "x86_64";
            vendor = "amd";
            microarch = "x86_64-v3";
          };
          nixkernel = {
            enable = true;
            source = nix-cachyos-kernel.legacyPackages.${pkgs.stdenv.hostPlatform.system};
            # The cache pair has no default and is required while cache.enable is true.
            # Take the real pair from the maintainer's announcement:
            # these two values are placeholders.
            cache = {
              substituter = "https://cache.example.org/kernels";
              publicKey = "cache-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
            };
          };
        })
      ];
    };
  };
}
```

This host gets `linuxPackages-cachyos-latest-lto-x86_64-v3` with `zfs_cachyos`, the
`generic-kernel` fallback entry, the `nixkernel-verify` unit, `aesni_intel` in
`boot.initrd.availableKernelModules`, and the declared cache in
`nix.settings.extra-substituters`/`extra-trusted-public-keys`. Forcing
`nixkernel.level = "zen4"` on it fails evaluation, naming what the declared CPU lacks.

## Options

All options live under `nixkernel`. Types and defaults are those of
[`modules/nixkernel.nix`](modules/nixkernel.nix).

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixkernel.enable` | bool | `false` | Enable the module. |
| `nixkernel.source` | attrs | `pkgs.cachyosKernels or { }` | The kernel source's package sets, `linuxPackages-cachyos-<line>[-lto][-<level>]`. |
| `nixkernel.line` | non-empty string | `"latest"` | The CachyOS kernel line (`latest`, `lts`, `bore`, `server`, `hardened`, ...). |
| `nixkernel.lto` | bool | `true` | Use the `-lto` (ThinLTO) package sets. |
| `nixkernel.preference` | list of level names | `[ "znver5" "zen4" "x86_64-v4" "x86_64-v3" ]` | Levels in order of preference for the automatic choice. |
| `nixkernel.level` | level name | first runnable and offered level of `preference`; `generic` if none | The level this system runs; set only to force one. |
| `nixkernel.fallback.enable` | bool | `true` | Keep the generic-kernel fallback specialisation in every generation. |
| `nixkernel.fallback.name` | string matching `[A-Za-z0-9_-]+` | `"generic-kernel"` | Name and boot-menu label of the fallback specialisation. |
| `nixkernel.fallback.kernelPackages` | null or attrs | `null` | Kernel package set for the fallback specialisation when nixpkgs' default is older than `nixkernel.floors` or unsuitable (for example `pkgs.linuxPackages_latest`). |
| `nixkernel.verify.enable` | bool | `true` | Enable the `nixkernel-verify` post-boot oneshot unit. |
| `nixkernel.cache.enable` | bool | `true` | Declare the source's binary cache in `nix.settings`. |
| `nixkernel.cache.substituter` | null or string | `null` | URL of the binary cache. |
| `nixkernel.cache.publicKey` | null or string | `null` | Signing key of that cache. |
| `nixkernel.zfs.cachyos` | bool | `true` | At CachyOS levels, use the source's matching `zfs_cachyos`. |
| `nixkernel.floors` | attrs of submodule | `{ }` | Minimum kernel versions required by other domains. |
| `nixkernel.floors.<name>.version` | string | (required) | The lowest kernel version that satisfies the requirement. |
| `nixkernel.floors.<name>.reason` | string | (required) | Who needs the floor and why, for the assertion message. |
| `nixkernel.transparentHugepage` | null, or `"always"`, `"madvise"`, `"never"` | `null` | Value of `transparent_hugepage=` on the kernel command line at CachyOS levels. |
| `nixkernel.initrdAesni` | bool | `true` | Add `aesni_intel` to `boot.initrd.availableKernelModules` at CachyOS levels. |
| `nixkernel.cpuCheck` | package (read-only, internal) | the generated `nixkernel-verify` script | The unit's script, exposed for the flake checks. |

With `cache.enable = true` (the default), `cache.substituter` and `cache.publicKey` must both be
set; an evaluation without them is refused rather than left to compile the kernel. There is no
default pair on purpose: a signing key a host trusts is that host's decision. The pair that was
compromised upstream is refused by an assertion even when a host sets it explicitly.
`cache.enable = false` needs neither.

`nixkernel.zfs.cachyos = false` keeps nixpkgs' ZFS, which requires a kernel line under the OpenZFS
kernel cap (for example `lts`). `nixkernel.transparentHugepage` renders nothing by default because
transparent hugepages belong to nixram; set it only on a host without nixram.

## `nixkernel.pinned`: an already-evaluated kernel and ZFS

`nixosModules.pinned` ([`modules/pinned.nix`](modules/pinned.nix)) is for systems that must boot a
kernel package set that was already evaluated elsewhere — a rescue image, a live ISO, a netboot
image or an appliance handed a host's package set — so every output is already in the binary cache
and nothing is re-selected or compiled. It is the alternative to `nixosModules.nixkernel`:
enabling both on one configuration is refused.

```nix
nixkernel.pinned = {
  enable = true;
  kernelPackages = <the evaluated kernel package set>;
  zfsPackage = <the ZFS package built for that kernel>;  # optional
};
```

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixkernel.pinned.enable` | bool | `false` | Pin `kernelPackages` (and optionally `zfsPackage`) instead of selecting a kernel. |
| `nixkernel.pinned.kernelPackages` | null or attrs | `null` | The pre-evaluated kernel package set; becomes `boot.kernelPackages`. Required while enabled. |
| `nixkernel.pinned.zfsPackage` | null or package | `null` | The matching pre-evaluated ZFS package; becomes `boot.zfs.package`. `null` leaves nixpkgs' ZFS untouched. |
| `nixkernel.pinned.requireCachyos` | bool | `true` | Require a CachyOS kernel name and (with a paired ZFS) a CachyOS ZFS variant. |
| `nixkernel.pinned.requireMatchingZfs` | bool | `true` | Require the ZFS package to be built for the exact pinned kernel version. |
| `nixkernel.pinned.floors` | attrs of submodule | `{ }` | Minimum kernel versions, in the same shape as `nixkernel.floors`. |
| `nixkernel.pinned.floors.<name>.version` | string | (required) | The lowest kernel version that satisfies the requirement. |
| `nixkernel.pinned.floors.<name>.reason` | string | (required) | Who needs the floor and why, for the assertion message. |

Every refusal is an assertion whose message starts with `nixkernel.pinned:`. The ZFS variant and
version-match assertions apply only while a ZFS package is paired and `requireMatchingZfs` is true.

## Flake outputs

| Output | Contents |
|---|---|
| `nixosModules.nixkernel` | The NixOS module that selects the kernel. |
| `nixosModules.pinned` | The NixOS module that pins an already-evaluated kernel package set and its matching ZFS (`nixkernel.pinned`). |
| `nixosModules.default` | The `nixkernel` module. |
| `lib.levels` | The level catalogue and functions of [`lib/levels.nix`](lib/levels.nix): `levels`, `cpuinfoVendor`, `missing`, `select`, `kernelAttr`, `cpuinfoOf`. |
| `lib.compromisedCache` | The compromised upstream cache pair (`host`, `publicKey`) of [`lib/cache.nix`](lib/cache.nix); the one definition the module refuses and the checks below test for. |
| `lib.checks` | Parameterized fleet checks of [`lib/checks.nix`](lib/checks.nix) (see below). |
| `packages.<system>.kernel-ceiling` | The ceiling of the kernel choice, for whatever updates a lock: prints the newest revision of the kernel source whose kernels the paired ZFS supports (see [`lib/kernel-ceiling.sh`](lib/kernel-ceiling.sh)). |
| `checks.<system>` | `eval-tests`, `verify-unit`, `fleet-checks`, `kernel-ceiling`, `format` (see below). |
| `formatter.<system>` | `nixfmt`. |

The checks and the formatter are defined for `x86_64-linux` only.

## Checks and tests

`checks.x86_64-linux` contains five outputs:

| Check | What it verifies |
|---|---|
| `eval-tests` | Evaluation only, no build. Runs the checks in `checks/levels.nix` against the plain functions of `lib/levels.nix` (preference order, psABI cap, vendor requirement, recorded flags, the no-facts case, package-set names, cumulative flag lists), the checks in `checks/module.nix` against the module evaluated through nixpkgs' `eval-config` (selected kernel and ZFS, rendered settings, every refusal, the fallback specialisation, floors, and the level option type), and the checks in `checks/pinned.nix` against `nixkernel.pinned` (a valid CachyOS kernel and matching ZFS pair, every refusal in both directions, floors, no-ZFS, and mutual exclusion with `nixkernel`). Fails with the list of failing checks. |
| `verify-unit` | Builds the `nixkernel-verify` script as the module generates it for a tuned host and runs it against generated `/proc/cpuinfo` look-alikes: a matching CPU passes, a CPU with one processor missing a flag fails naming that flag, an empty file fails, another vendor fails, and the `generic` level passes on any processor. |
| `fleet-checks` | Builds the three exported `lib.checks` derivations against synthetic fixtures: the cache-trust, fleet-eval and fleet verify-unit checks all build and pass. |
| `kernel-ceiling` | `kernel-ceiling` against a made-up kernel source: the newest kernel unsupported (an older supported one is chosen, or the current one stays), supported, and a limit that cannot be read. |
| `format` | `nixfmt --check` over every `.nix` file. |

## Fleet checks for consumers (`lib.checks`)

[`lib/checks.nix`](lib/checks.nix) holds the fleet-wide verification a consumer runs over its own
configurations, parameterized so that no host name and no cache pair is baked in: the caller
supplies every value. Each `*Errors` function returns a list of messages (`[ ]` means pass), so
the rules can be tested at evaluation; each `mk*Check` wraps the same list in a derivation that
fails with the full list. The error text reaches that derivation through a `messages` file
(`pkgs.writeText`) rather than being inlined in the build script, so messages containing quotes
or shell syntax cannot break out of the script; the script prints the file to stderr on failure.

| Function | What it proves |
|---|---|
| `cacheTrustErrors { nixosConfigurations ?, systemConfigs ?, expectedCache, requireHosts ? [ ] }` | No NixOS host (`nix.settings`: `substituters`/`extra-substituters`, `trusted-public-keys`/`extra-trusted-public-keys`) and no system-manager host (`nix/nix.custom.conf`: the same four keys on their lines) trusts the compromised pair of `lib.compromisedCache`; the expected substituter and key come as a pair on every host; every host in `requireHosts` exists and carries both. |
| `mkCacheTrustCheck { pkgs, ... }` | The cache-trust derivation over the same arguments. |
| `fleetEvalErrors { nixosConfigurations, requireCpuFeatures ?, checkAvx512Degrade ? }` | On every configuration with `nixkernel.enable`: no failing `nixkernel:` assertion, the kernel and ZFS match the level, the fallback entry is present and generic, and (when `checkAvx512Degrade`) a CPU stripped of its AVX-512 flags drops to `x86_64-v3` while a forced `zen4` is refused. `requireCpuFeatures = true` additionally requires recorded `nixcpu.features` on each host. |
| `mkFleetEvalCheck { pkgs, ... }` | The fleet-evaluation derivation over the same arguments. |
| `mkFleetVerifyUnitCheck { pkgs, nixosConfigurations }` | Runs each host's `nixkernel-verify` script against generated cpuinfo look-alikes: the recorded CPU passes, a processor lacking a needed flag fails naming it, an empty cpuinfo fails, and another vendor fails. |

A consumer wires them into its own checks, for example:

```nix
checks.x86_64-linux.cache-trust = nixkernel.lib.checks.mkCacheTrustCheck {
  inherit pkgs;
  inherit (self) nixosConfigurations systemConfigs;
  expectedCache = { inherit (kernelCache) substituter publicKey; };
  requireHosts = [ "example" ];
};
```

The same checks run through `nix flake check`, or individually as
`nix build .#checks.x86_64-linux.<name>`. Continuous integration is selected in `.ci/ccid.toml`:
the `verify` job runs the `native` and `list` checks on pushes and pull requests, and the `heavy`
job runs the `all-systems` check manually (it needs more memory).

## Integration with the other `nix*` repositories

- Flake inputs: `nixpkgs` only, and it is checks-only. The module uses the `pkgs` and `lib` that the
  consumer's evaluation passes in, so a consumer that follows or ignores this input pays no second
  nixpkgs.
- No other family repository is a flake input of nixkernel.
- `nixnas` lists nixkernel as a flake input.
- nixcpu: nixkernel reads `config.nixcpu.{arch,vendor,microarch,features}` by option value when
  nixcpu is composed and enabled, never through a flake input. Without nixcpu, only `generic` and
  `x86_64-v1` are allowed.
- nixboot: nixkernel writes no boot-loader configuration. The fallback is a specialisation that the
  boot loader lists by itself; it adds one more kernel and initrd per generation, so the number of
  generations kept on the boot partition (nixboot's concern) must allow for two kernels each.
- nixram: transparent hugepages belong to nixram. nixkernel renders `transparent_hugepage=` only
  when `nixkernel.transparentHugepage` is explicitly set.
- nixfs and other domains: a domain that needs a minimum kernel version supplies it as
  `nixkernel.floors.<name> = { version; reason; }`; nixkernel enforces it for the booted kernel and
  for the fallback entry.

## Non-goals

- No kernel is built here, and a combination the source does not publish is refused rather than
  compiled: a from-source kernel on the build host takes hours.
- No CPU facts are probed at evaluation. nixcpu states them; nixkernel only compares.
- No scheduler, preemption or power tuning. The CachyOS kernel is `PREEMPT_DYNAMIC`, so `preempt=`
  on the command line changes the model without another kernel; nixkernel does not set it.
- No memory (nixram), network (nixnet) or filesystem (nixfs) parameters: each belongs to its domain.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file
carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
