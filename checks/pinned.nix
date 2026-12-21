# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/pinned.nix -- nixkernel.pinned evaluated through nixpkgs' eval-config: what it accepts and
# what it refuses. Nothing is built. Each check names the mutation it catches.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  nixkernelModule,
  pinnedModule,
  fixtures,
}:
let
  inherit (fixtures) check;

  refusals =
    config:
    map (a: a.message) (
      lib.filter (a: !a.assertion && lib.hasPrefix "nixkernel.pinned:" a.message) config.assertions
    );
  refusedWith = config: text: lib.any (lib.hasInfix text) (refusals config);

  # A stand-in kernel package set: nixpkgs' own `linuxPackages` with the kernel's name and version
  # replaced, so a test can tell a CachyOS build from a generic one without building a kernel.
  # `boot.kernelPackages.apply` calls `super.kernel.override`, so wrap `override` to keep the stub.
  kernelStub =
    { version, name }:
    pkgs.linuxPackages.extend (
      _: prev:
      let
        wrap =
          drv:
          drv
          // {
            inherit version name;
            override = args: wrap (drv.override args);
          };
      in
      {
        kernel = wrap prev.kernel;
      }
    );

  cachyosKernel = kernelStub {
    version = "7.3.1";
    name = "linux-cachyos-latest-lto-7.3.1";
  };
  genericKernel = kernelStub {
    version = "7.3.1";
    name = "linux-7.3.1";
  };

  # A stand-in ZFS package: a text derivation carrying the two attributes the guards read.
  zfsStub =
    {
      kernelVersion ? null,
      cachyosVariant ? null,
    }:
    (pkgs.writeText "zfs-stub" "")
    // lib.optionalAttrs (kernelVersion != null) {
      kernel = {
        version = kernelVersion;
      };
    }
    // lib.optionalAttrs (cachyosVariant != null) { passthru = { inherit cachyosVariant; }; };

  matchingZfs = zfsStub {
    kernelVersion = "7.3.1";
    cachyosVariant = "x86_64-v3";
  };

  base = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  evalPinned =
    extra:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        pinnedModule
        base
        extra
      ];
    }).config;

  evalBoth =
    extra:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        nixkernelModule
        pinnedModule
        base
        extra
      ];
    }).config;

  pinnedWith =
    {
      kernelPackages ? cachyosKernel,
      zfsPackage ? matchingZfs,
      requireCachyos ? true,
      requireMatchingZfs ? true,
      floors ? { },
    }:
    evalPinned {
      nixkernel.pinned = {
        enable = true;
        inherit
          kernelPackages
          zfsPackage
          requireCachyos
          requireMatchingZfs
          floors
          ;
      };
    };
in
[
  # Catches: the pinned pair not reaching boot.kernelPackages / boot.zfs.package, or a valid pair refused.
  (check "pinned/valid-cachyos-kernel-and-matching-zfs" (
    let
      valid = pinnedWith {
        floors = {
          image = {
            version = "7.2";
            reason = "the image test floor";
          };
        };
      };
    in
    valid.boot.kernelPackages.kernel.version == "7.3.1"
    && valid.boot.kernelPackages.kernel.name == "linux-cachyos-latest-lto-7.3.1"
    && valid.boot.zfs.package.kernel.version == "7.3.1"
    && refusals valid == [ ]
  ) "a CachyOS kernel at 7.3.1 with its matching CachyOS ZFS and floor 7.2 must pass with no refusal")

  # Catches: enabling the module without a kernel package set being accepted.
  (check "pinned/null-kernel-packages-is-refused" (
    let
      noKernel = pinnedWith { kernelPackages = null; };
    in
    refusedWith noKernel "nixkernel.pinned:" && refusedWith noKernel "kernelPackages"
  ) "enable with kernelPackages = null must be refused naming kernelPackages")

  # Catches: the CachyOS kernel guard dropped, or kept while requireCachyos = false.
  (check "pinned/non-cachyos-kernel-refused-unless-opted-out" (
    let
      refused = pinnedWith {
        kernelPackages = genericKernel;
        zfsPackage = null;
      };
      optedOut = pinnedWith {
        kernelPackages = genericKernel;
        zfsPackage = null;
        requireCachyos = false;
      };
    in
    refusedWith refused "config.boot.kernelPackages.kernel.name" && refusals optedOut == [ ]
  ) "a kernel whose name lacks cachyos must be refused unless requireCachyos = false")

  # Catches: the CachyOS ZFS variant guard dropped, or kept while requireCachyos = false.
  (check "pinned/zfs-without-cachyos-variant-refused-when-cachyos-required"
    (
      let
        noVariant = zfsStub { kernelVersion = "7.3.1"; };
        refused = pinnedWith { zfsPackage = noVariant; };
        optedOut = pinnedWith {
          zfsPackage = noVariant;
          requireCachyos = false;
        };
      in
      refusedWith refused "passthru.cachyosVariant" && refusals optedOut == [ ]
    )
    "ZFS without passthru.cachyosVariant must be refused while requireCachyos, accepted when opted out"
  )

  # Catches: the ZFS-to-kernel version match guard dropped, or kept while requireMatchingZfs = false.
  (check "pinned/zfs-kernel-version-mismatch-refused-unless-opted-out" (
    let
      oldZfs = zfsStub {
        kernelVersion = "7.2.0";
        cachyosVariant = "x86_64-v3";
      };
      refused = pinnedWith { zfsPackage = oldZfs; };
      optedOut = pinnedWith {
        zfsPackage = oldZfs;
        requireMatchingZfs = false;
      };
    in
    refusedWith refused "config.boot.zfs.package.kernel.version"
    && refusedWith refused "config.boot.kernelPackages.kernel.version"
    && refusals optedOut == [ ]
  ) "ZFS built for 7.2.0 against kernel 7.3.1 must be refused unless requireMatchingZfs = false")

  # Catches: floors not enforced, or enforced when satisfied.
  (check "pinned/floors-enforced-both-ways" (
    let
      floor = version: {
        testfloor = {
          inherit version;
          reason = "the test floor reason";
        };
      };
      refused = pinnedWith { floors = floor "99.0"; };
      accepted = pinnedWith { floors = floor "7.0"; };
    in
    refusedWith refused "testfloor"
    && refusedWith refused "99.0"
    && refusedWith refused "the test floor reason"
    && refusals accepted == [ ]
  ) "floor 99.0 must be refused naming the floor and its reason; floor 7.0 must pass")

  # Catches: ZFS assertions firing, or boot.zfs.package being replaced, when no ZFS is paired.
  (check "pinned/without-zfs-package-passes" (
    let
      noZfs = pinnedWith { zfsPackage = null; };
    in
    refusals noZfs == [ ] && noZfs.boot.zfs.package.name != "zfs-stub"
  ) "zfsPackage = null must skip the ZFS assertions and leave boot.zfs.package untouched")

  # Catches: both kernel modules enabled at once being accepted, or the pinned module alone refused
  # merely because the selecting module is also imported.
  (check "pinned/mutual-exclusion-with-nixkernel" (
    let
      both = evalBoth {
        nixkernel = {
          enable = true;
          cache.enable = false;
        };
        nixkernel.pinned = {
          enable = true;
          kernelPackages = cachyosKernel;
          zfsPackage = matchingZfs;
        };
      };
      onlyPinned = evalBoth {
        nixkernel.pinned = {
          enable = true;
          kernelPackages = cachyosKernel;
          zfsPackage = matchingZfs;
        };
      };
    in
    refusedWith both "nixkernel.pinned:" && refusals onlyPinned == [ ]
  ) "nixkernel.enable and nixkernel.pinned.enable together must be refused; pinned alone must pass")
]
