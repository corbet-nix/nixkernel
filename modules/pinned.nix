# SPDX-License-Identifier: MIT OR Apache-2.0
# nixkernel.pinned: boot an already-evaluated kernel package set (and its matching ZFS package)
# instead of selecting one here.
#
# This is for systems that must share the exact kernel and ZFS of a host that was already evaluated
# somewhere else, so every output is already in the binary cache: a rescue image, a live ISO, a
# netboot UKI or an appliance handed the host's package set. Nothing is re-selected from the kernel
# source and nothing is compiled; the pair arrives as values and is checked, at evaluation, to be
# the pair it claims to be (a CachyOS kernel at or above every declared floor, and a ZFS package
# built for that exact kernel).
#
# `nixkernel.pinned` and the selecting module `nixkernel` are alternatives, not layers: enabling
# both on one configuration is refused, because two modules picking `boot.kernelPackages` would
# silently fight over it and the winner would depend on definition priorities nobody intended.
{
  config,
  lib,
  options,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  cfg = config.nixkernel.pinned;

  hasKernel = cfg.kernelPackages != null;
  hasZfs = cfg.zfsPackage != null;
in
{
  options.nixkernel.pinned = {
    enable = mkEnableOption "pinning a pre-evaluated kernel package set and optional matching ZFS";

    kernelPackages = mkOption {
      type = types.nullOr types.attrs;
      default = null;
      description = ''
        A pre-evaluated kernel package set, for example taken from another evaluated NixOS host so
        a rescue image or appliance shares the exact cached store path. When set, it becomes
        `boot.kernelPackages` unchanged: no level is selected and nothing is rebuilt.
      '';
    };

    zfsPackage = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = ''
        An optional pre-evaluated ZFS package paired with `kernelPackages`. When set, it becomes
        `boot.zfs.package`; when `null`, `boot.zfs.package` is left to nixpkgs' default and no ZFS
        assertion applies.
      '';
    };

    requireCachyos = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Require the pinned kernel to be a CachyOS build (`config.boot.kernelPackages.kernel.name`
        contains `cachyos`) and, when a ZFS package is paired and `requireMatchingZfs` is true, to
        come from the CachyOS fork (`passthru.cachyosVariant` present). Set to `false` to pin a
        kernel that is not a CachyOS build.
      '';
    };

    requireMatchingZfs = mkOption {
      type = types.bool;
      default = true;
      description = ''
        When `zfsPackage` is set, require ZFS built for the exact booted kernel
        (`config.boot.zfs.package.kernel.version` equals
        `config.boot.kernelPackages.kernel.version`); with `requireCachyos`, also require
        `passthru.cachyosVariant`. Set to `false` to pair ZFS built for another kernel, knowing
        the module would load but the userspace would not match.
      '';
    };

    floors = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            version = mkOption {
              type = types.str;
              example = "6.12";
              description = "The lowest kernel version that satisfies the requirement.";
            };
            reason = mkOption {
              type = types.str;
              description = "Who needs the floor and why, for the assertion message.";
            };
          };
        }
      );
      default = { };
      description = ''
        Minimum kernel versions, in the same shape as `nixkernel.floors`. The pinned kernel must
        satisfy every floor, or evaluation fails with the floor's reason.
      '';
    };
  };

  config = mkIf cfg.enable {
    boot.kernelPackages = mkIf hasKernel cfg.kernelPackages;
    boot.zfs.package = mkIf hasZfs cfg.zfsPackage;

    assertions = [
      {
        assertion = !(options ? nixkernel && options.nixkernel ? enable && config.nixkernel.enable);
        message = ''
          nixkernel.pinned: nixkernel.enable and nixkernel.pinned.enable cannot both be enabled on
          one NixOS configuration: both would set boot.kernelPackages and boot.zfs.package and the
          winner would depend on definition priorities. Enable only one of them.
        '';
      }
      {
        assertion = hasKernel;
        message = ''
          nixkernel.pinned: nixkernel.pinned.enable requires nixkernel.pinned.kernelPackages to be
          set to a pre-evaluated kernel package set. There is nothing to pin while it is null.
        '';
      }
      {
        assertion =
          !hasKernel || !cfg.requireCachyos || lib.hasInfix "cachyos" config.boot.kernelPackages.kernel.name;
        message = ''
          nixkernel.pinned: config.boot.kernelPackages.kernel.name is
          "${config.boot.kernelPackages.kernel.name}", which is not a CachyOS kernel. Pin the
          CachyOS kernel package set this system must share, or set
          nixkernel.pinned.requireCachyos = false to opt out.
        '';
      }
      {
        assertion =
          !(hasKernel && hasZfs && cfg.requireMatchingZfs && cfg.requireCachyos)
          || (config.boot.zfs.package.passthru.cachyosVariant or null) != null;
        message = ''
          nixkernel.pinned: boot.zfs.package is not the kernel's matching CachyOS ZFS
          (passthru.cachyosVariant is missing on config.boot.zfs.package). Pair the pinned kernel
          with the matching CachyOS ZFS, or set nixkernel.pinned.requireCachyos = false (or
          nixkernel.pinned.requireMatchingZfs = false) to opt out.
        '';
      }
      {
        assertion =
          !(hasKernel && hasZfs && cfg.requireMatchingZfs)
          || (config.boot.zfs.package.kernel.version or "") == config.boot.kernelPackages.kernel.version;
        message = ''
          nixkernel.pinned: the ZFS package was built for kernel
          ${config.boot.zfs.package.kernel.version or "unknown"}, but the system boots
          ${config.boot.kernelPackages.kernel.version}
          (config.boot.zfs.package.kernel.version or "unknown" must equal
          config.boot.kernelPackages.kernel.version). Pair the kernel with the ZFS built for it, or
          set nixkernel.pinned.requireMatchingZfs = false to opt out.
        '';
      }
    ]
    ++ lib.mapAttrsToList (name: floor: {
      assertion =
        !hasKernel || lib.versionAtLeast config.boot.kernelPackages.kernel.version floor.version;
      message = ''
        nixkernel.pinned: the kernel ${config.boot.kernelPackages.kernel.version}
        (config.boot.kernelPackages.kernel.version) is below the floor `${name}` = ${floor.version}:
        ${floor.reason}. Pin a newer kernel package set, or drop the requirement.
      '';
    }) cfg.floors;
  };
}
