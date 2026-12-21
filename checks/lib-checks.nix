# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/lib-checks.nix -- the exported lib.checks helpers and lib.compromisedCache, evaluated
# against synthetic NixOS configurations and system-manager fixtures. Nothing of any real fleet
# appears here: host names, the cache pair and the kernel are all stand-ins.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  nixkernelModule,
  fixtures,
}:
let
  inherit (fixtures) check testCache compromisedCache;

  k = import ../lib/levels.nix { inherit lib; };
  checks = import ../lib/checks.nix { inherit lib; };
  cache = import ../lib/cache.nix;

  # A CachyOS-shaped stub kernel package set for one level: the kernel carries the name and version
  # the real source gives it, and the matching ZFS carries its variant marker. `boot.kernelPackages`
  # applies `kernel.override`, so wrap it to keep the stub name and version.
  stubSet =
    level:
    {
      kernelName ? "linux-cachyos-latest-lto-${level}-7.3.1",
    }:
    pkgs.linuxPackages.extend (
      _: prev:
      let
        wrap =
          drv:
          drv
          // {
            version = "7.3.1";
            name = kernelName;
            override = args: wrap (drv.override args);
          };
      in
      {
        kernel = wrap prev.kernel;
        zfs_cachyos = (pkgs.writeText "zfs-cachyos-${level}" "") // {
          passthru.cachyosVariant = level;
        };
      }
    );

  levelSuffix = level: if level == "x86_64-v1" then "" else "-${level}";
  offeredLevels = [
    "x86_64-v1"
    "x86_64-v3"
    "x86_64-v4"
    "zen4"
    "znver5"
  ];
  fullSource = lib.listToAttrs (
    map (level: {
      name = "linuxPackages-cachyos-latest-lto${levelSuffix level}";
      value = stubSet level { };
    }) offeredLevels
  );
  badKernelSource = fullSource // {
    "linuxPackages-cachyos-latest-lto-zen4" = stubSet "zen4" { kernelName = "linux-7.3.1"; };
  };
  # A ZFS package without the variant marker, for forcing over the module's own definition below.
  stockZfs = pkgs.writeText "zfs-stock" "";

  nixcpuShape =
    { lib, ... }:
    {
      options.nixcpu = {
        enable = lib.mkEnableOption "the nixcpu stand-in";
        arch = lib.mkOption { type = lib.types.str; };
        vendor = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        microarch = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        features = lib.mkOption {
          type = lib.types.nullOr (lib.types.listOf lib.types.str);
          default = null;
        };
      };
    };

  base = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  # Real nixosSystem evaluations, so extendModules behaves exactly as it does for a consumer.
  # `level = null` leaves the choice to the module's preference.
  mkHost =
    {
      level ? null,
      zfsCachyos ? true,
      withNixcpu ? true,
      nixcpuExtra ? { },
      source ? fullSource,
      extraModules ? [ ],
    }:
    lib.nixosSystem {
      inherit system;
      modules = [
        nixkernelModule
        base
        {
          nixkernel = {
            enable = true;
            inherit source;
            cache = {
              enable = false;
              substituter = lib.mkForce null;
              publicKey = lib.mkForce null;
            };
            zfs.cachyos = zfsCachyos;
          }
          // lib.optionalAttrs (level != null) { inherit level; };
        }
      ]
      ++ lib.optional withNixcpu nixcpuShape
      ++ lib.optional withNixcpu {
        nixcpu = {
          enable = true;
          arch = "x86_64";
          vendor = "amd";
          microarch = "x86_64-v4";
        }
        // nixcpuExtra;
      }
      ++ extraModules;
    };

  cacheHost =
    {
      substituters ? [ ],
      keys ? [ ],
    }:
    lib.nixosSystem {
      inherit system;
      modules = [
        nixkernelModule
        base
        {
          nixkernel.enable = false;
          nix.settings = {
            inherit substituters;
            trusted-public-keys = keys;
          };
        }
      ];
    };

  smHost =
    {
      substituters ? [ ],
      keys ? [ ],
    }:
    {
      config.environment.etc."nix/nix.custom.conf".text = ''
        extra-substituters = ${lib.concatStringsSep " " substituters}
        extra-trusted-public-keys = ${lib.concatStringsSep " " keys}
      '';
    };

  # Same content on the plain keys instead of the `extra-` ones.
  smPlainHost =
    {
      substituters ? [ ],
      keys ? [ ],
    }:
    {
      config.environment.etc."nix/nix.custom.conf".text = ''
        substituters = ${lib.concatStringsSep " " substituters}
        trusted-public-keys = ${lib.concatStringsSep " " keys}
      '';
    };

  cleanNixos = {
    alpha = cacheHost {
      substituters = [ testCache.substituter ];
      keys = [ testCache.publicKey ];
    };
  };
  cleanSM = {
    beta = smHost {
      substituters = [ testCache.substituter ];
      keys = [ testCache.publicKey ];
    };
  };

  zen5Features = [ "fpu" ] ++ k.levels.znver5.flags;
  # A Zen 5 host by declaration: the module's preference selects znver5 by itself.
  zen5Host = mkHost {
    nixcpuExtra = {
      features = zen5Features;
    };
  };
  plainHost = mkHost {
    level = "x86_64-v1";
    zfsCachyos = false;
    withNixcpu = false;
  };
  badKernelHost = mkHost {
    level = "zen4";
    source = badKernelSource;
    nixcpuExtra = {
      features = [ "fpu" ] ++ k.levels.zen4.flags;
    };
  };
  badZfsHost = mkHost {
    level = "zen4";
    nixcpuExtra = {
      features = [ "fpu" ] ++ k.levels.zen4.flags;
    };
    extraModules = [
      {
        boot.zfs.package = lib.mkForce stockZfs;
      }
    ];
  };
  noFeaturesHost = mkHost {
    level = "x86_64-v3";
  };

  hasInfixAny = text: errs: lib.any (lib.hasInfix text) errs;

  cacheTrustDrv = checks.mkCacheTrustCheck {
    inherit pkgs;
    nixosConfigurations = cleanNixos;
    systemConfigs = cleanSM;
    expectedCache = testCache;
    requireHosts = [
      "alpha"
      "beta"
    ];
  };
  fleetEvalDrv = checks.mkFleetEvalCheck {
    inherit pkgs;
    nixosConfigurations = {
      zen5alpha = zen5Host;
      plain = plainHost;
    };
    requireCpuFeatures = false;
  };
  fleetVerifyDrv = checks.mkFleetVerifyUnitCheck {
    inherit pkgs;
    nixosConfigurations = {
      zen5alpha = zen5Host;
    };
  };
in
{
  evalResults = [
    # Catches: the compromised pair export drifting from what the module refuses.
    (check "lib-checks/compromised-cache-exported" (
      lib.isString cache.compromisedCache.host
      && cache.compromisedCache.host != ""
      && lib.isString cache.compromisedCache.publicKey
      && cache.compromisedCache.publicKey != ""
      && lib.hasInfix cache.compromisedCache.host compromisedCache.substituter
      && cache.compromisedCache.publicKey == compromisedCache.publicKey
    ) "lib.compromisedCache must name the compromised host and key the module refuses")

    # Catches: a clean fleet (NixOS host and system-manager host, both required) reported dirty.
    (check "lib-checks/cache-trust-clean-pair-passes" (
      checks.cacheTrustErrors {
        nixosConfigurations = cleanNixos;
        systemConfigs = cleanSM;
        expectedCache = testCache;
        requireHosts = [
          "alpha"
          "beta"
        ];
      } == [ ]
    ) "hosts carrying the expected pair, both required, must pass the cache trust check")

    # Catches: a clean system-manager host carrying its pair on the plain keys (not `extra-`)
    # being reported dirty.
    (check "lib-checks/cache-trust-clean-plain-pair-passes" (
      checks.cacheTrustErrors {
        systemConfigs = {
          beta = smPlainHost {
            substituters = [ testCache.substituter ];
            keys = [ testCache.publicKey ];
          };
        };
        expectedCache = testCache;
        requireHosts = [ "beta" ];
      } == [ ]
    ) "a plain-key system-manager host carrying the expected pair, required, must pass")

    # Catches: a compromised, split or missing-required pair going unreported.
    (check "lib-checks/cache-trust-catches-compromised-and-split-and-missing" (
      let
        compUrl = cacheHost {
          substituters = [ compromisedCache.substituter ];
          keys = [ testCache.publicKey ];
        };
        compKeySM = smHost {
          substituters = [ testCache.substituter ];
          keys = [ compromisedCache.publicKey ];
        };
        splitUrl = cacheHost { substituters = [ testCache.substituter ]; };
        splitKey = cacheHost { keys = [ testCache.publicKey ]; };
        compPlainUrlSM = smPlainHost {
          substituters = [ compromisedCache.substituter ];
          keys = [ testCache.publicKey ];
        };
        compPlainKeySM = smPlainHost {
          substituters = [ testCache.substituter ];
          keys = [ compromisedCache.publicKey ];
        };
        splitPlainUrlSM = smPlainHost { substituters = [ testCache.substituter ]; };
        splitPlainKeySM = smPlainHost { keys = [ testCache.publicKey ]; };
        lacking = cacheHost { };
        e1 = checks.cacheTrustErrors {
          nixosConfigurations = {
            gamma = compUrl;
          };
          expectedCache = testCache;
        };
        e2 = checks.cacheTrustErrors {
          systemConfigs = {
            delta = compKeySM;
          };
          expectedCache = testCache;
        };
        e3 = checks.cacheTrustErrors {
          nixosConfigurations = {
            epsilon = splitUrl;
          };
          expectedCache = testCache;
        };
        e4 = checks.cacheTrustErrors {
          nixosConfigurations = {
            zeta = splitKey;
          };
          expectedCache = testCache;
        };
        e5 = checks.cacheTrustErrors {
          nixosConfigurations = {
            eta = lacking;
          };
          expectedCache = testCache;
          requireHosts = [ "missing-host" ];
        };
        e6 = checks.cacheTrustErrors {
          nixosConfigurations = {
            eta = lacking;
          };
          expectedCache = testCache;
          requireHosts = [ "eta" ];
        };
        e7 = checks.cacheTrustErrors {
          systemConfigs = {
            theta = compPlainUrlSM;
          };
          expectedCache = testCache;
        };
        e8 = checks.cacheTrustErrors {
          systemConfigs = {
            iota = compPlainKeySM;
          };
          expectedCache = testCache;
        };
        e9 = checks.cacheTrustErrors {
          systemConfigs = {
            mu = splitPlainUrlSM;
          };
          expectedCache = testCache;
          requireHosts = [ "mu" ];
        };
        e10 = checks.cacheTrustErrors {
          systemConfigs = {
            nu = splitPlainKeySM;
          };
          expectedCache = testCache;
        };
      in
      e1 != [ ]
      && hasInfixAny "gamma" e1
      && e2 != [ ]
      && hasInfixAny "delta" e2
      && e3 != [ ]
      && e4 != [ ]
      && e5 != [ ]
      && e6 != [ ]
      && e7 != [ ]
      && hasInfixAny "theta" e7
      && e8 != [ ]
      && hasInfixAny "iota" e8
      && e9 != [ ]
      && e10 != [ ]
    ) "compromised URL/key, a split pair, and missing or lacking required hosts must each be reported")

    # Catches: a clean tuned host and a clean non-ZFS host reported dirty.
    (check "lib-checks/fleet-eval-clean-zen5-and-non-zfs-pass" (
      checks.fleetEvalErrors {
        nixosConfigurations = {
          zen5alpha = zen5Host;
        };
        requireCpuFeatures = true;
      } == [ ]
      &&
        checks.fleetEvalErrors {
          nixosConfigurations = {
            plain = plainHost;
          };
          requireCpuFeatures = false;
        } == [ ]
    ) "a clean znver5 host with fallback and a clean non-ZFS host must pass the fleet evaluation")

    # Catches: a non-CachyOS kernel at a CachyOS level, ZFS without its variant, and missing
    # recorded CPU features going unreported.
    (check "lib-checks/fleet-eval-catches-bad-kernel-zfs-and-missing-features"
      (
        let
          eKernel = checks.fleetEvalErrors {
            nixosConfigurations = {
              badkernel = badKernelHost;
            };
            checkAvx512Degrade = false;
          };
          eZfs = checks.fleetEvalErrors {
            nixosConfigurations = {
              badzfs = badZfsHost;
            };
            checkAvx512Degrade = false;
          };
          eFeatures = checks.fleetEvalErrors {
            nixosConfigurations = {
              nofeatures = noFeaturesHost;
            };
            requireCpuFeatures = true;
            checkAvx512Degrade = false;
          };
        in
        eKernel != [ ] && eZfs != [ ] && eFeatures != [ ]
      )
      (
        let
          eKernel = checks.fleetEvalErrors {
            nixosConfigurations = {
              badkernel = badKernelHost;
            };
            checkAvx512Degrade = false;
          };
          eZfs = checks.fleetEvalErrors {
            nixosConfigurations = {
              badzfs = badZfsHost;
            };
            checkAvx512Degrade = false;
          };
          eFeatures = checks.fleetEvalErrors {
            nixosConfigurations = {
              nofeatures = noFeaturesHost;
            };
            requireCpuFeatures = true;
            checkAvx512Degrade = false;
          };
        in
        "a non-CachyOS kernel, ZFS without the CachyOS variant, and missing features must each be reported (kernel: ${toString eKernel}; zfs: ${toString eZfs}; features: ${toString eFeatures})"
      )
    )
  ];

  # Building this derivation builds (and thereby runs) all three exported checks against the
  # clean fixtures above.
  buildCheck =
    pkgs.runCommand "nixkernel-fleet-checks"
      {
        inherit cacheTrustDrv fleetEvalDrv fleetVerifyDrv;
      }
      ''
        echo "cache trust: $cacheTrustDrv"
        echo "fleet eval: $fleetEvalDrv"
        echo "fleet verify unit: $fleetVerifyDrv"
        touch $out
      '';
}
