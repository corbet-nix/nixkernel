# SPDX-License-Identifier: MIT OR Apache-2.0
# Fleet verification helpers for consumers: no host name and no cache pair is baked in, the caller
# supplies every value. Each `*Errors` function returns a list of messages ([ ] means pass) so the
# rules can be tested at evaluation; each `mk*Check` wraps the same list in a derivation that fails
# with the full list.
{ lib }:
let
  k = import ./levels.nix { inherit lib; };
  inherit (import ./cache.nix) compromisedCache;

  fromErrors =
    name:
    {
      pkgs,
      errs,
    }:
    pkgs.runCommand name
      { messages = pkgs.writeText "${name}-errors" (lib.concatStringsSep "\n" errs + "\n"); }
      (
        if errs == [ ] then
          "touch $out"
        else
          ''
            echo "${name} failed:" >&2
            sed 's/^/  - /' "$messages" >&2
            exit 1
          ''
      );

  # --- cache trust -------------------------------------------------------------

  asList = x: if builtins.isList x then x else lib.optional (x != null) x;
  settingsOf = config: names: lib.concatMap (n: asList (config.nix.settings.${n} or [ ])) names;
  nixosSubstituters =
    config:
    settingsOf config [
      "substituters"
      "extra-substituters"
    ];
  nixosKeys =
    config:
    settingsOf config [
      "trusted-public-keys"
      "extra-trusted-public-keys"
    ];
  # the system-manager hosts write one file; the words of its lines are what Nix reads.
  # Both the plain keys and their `extra-` counterparts count, as on the NixOS path.
  customConf = config: config.environment.etc."nix/nix.custom.conf".text or null;
  smWords =
    config: keys:
    let
      text = customConf config;
    in
    if text == null then
      [ ]
    else
      lib.concatMap (
        line:
        lib.concatMap (
          key:
          lib.optionals (lib.hasPrefix "${key} = " line) (
            lib.splitString " " (lib.removePrefix "${key} = " line)
          )
        ) keys
      ) (lib.splitString "\n" text);
  smSubstituters =
    config:
    smWords config [
      "substituters"
      "extra-substituters"
    ];
  smKeys =
    config:
    smWords config [
      "trusted-public-keys"
      "extra-trusted-public-keys"
    ];

  cacheTrustErrors =
    {
      nixosConfigurations ? { },
      systemConfigs ? { },
      expectedCache,
      requireHosts ? [ ],
    }:
    let
      nixosHosts = lib.mapAttrs (_: c: {
        substituters = nixosSubstituters c.config;
        keys = nixosKeys c.config;
      }) nixosConfigurations;
      smHosts = lib.mapAttrs (_: c: {
        substituters = smSubstituters c.config;
        keys = smKeys c.config;
      }) systemConfigs;
      hosts = nixosHosts // smHosts;
      names = builtins.attrNames hosts;
      hasCompromised =
        h:
        lib.any (lib.hasInfix compromisedCache.host) h.substituters
        || builtins.elem compromisedCache.publicKey h.keys;
      hasUrl = h: builtins.elem expectedCache.substituter h.substituters;
      hasKey = h: builtins.elem expectedCache.publicKey h.keys;
    in
    lib.concatMap (
      n:
      lib.optional (hasCompromised
        hosts.${n}
      ) "${n}: trusts the compromised kernel cache pair (${compromisedCache.host})"
      ++
        lib.optional (hasUrl hosts.${n} != hasKey hosts.${n})
          "${n}: the expected cache URL and key are not a pair (substituter present: ${toString (hasUrl hosts.${n})}, key present: ${toString (hasKey hosts.${n})})"
    ) names
    ++ lib.concatMap (
      n:
      lib.optional (!(hosts ? ${n})) "${n}: a required host is missing"
      ++ lib.optional (
        hosts ? ${n} && !(hasUrl hosts.${n})
      ) "${n}: a required host lacks the expected cache substituter"
      ++ lib.optional (
        hosts ? ${n} && !(hasKey hosts.${n})
      ) "${n}: a required host lacks the expected cache public key"
    ) requireHosts;

  mkCacheTrustCheck =
    {
      pkgs,
      nixosConfigurations ? { },
      systemConfigs ? { },
      expectedCache,
      requireHosts ? [ ],
    }:
    fromErrors "nixkernel-cache-trust" {
      inherit pkgs;
      errs = cacheTrustErrors {
        inherit
          nixosConfigurations
          systemConfigs
          expectedCache
          requireHosts
          ;
      };
    };

  # --- fleet evaluation --------------------------------------------------------

  isCachyos = cfg: lib.hasInfix "cachyos" cfg.boot.kernelPackages.kernel.name;
  hasCachyosZfs = cfg: (cfg.boot.zfs.package.passthru.cachyosVariant or null) != null;
  withoutAvx512 = lib.filter (f: !(lib.hasPrefix "avx512" f));

  fleetEvalErrors =
    {
      nixosConfigurations,
      requireCpuFeatures ? false,
      checkAvx512Degrade ? true,
    }:
    let
      kernelMachines = lib.filterAttrs (
        _: c: (c.config.nixkernel or { }).enable or false
      ) nixosConfigurations;
    in
    lib.concatLists (
      lib.mapAttrsToList (
        name: c:
        let
          nk = c.config.nixkernel;
          cpuDeclared = (c.config.nixcpu or { }).enable or false;
          cpuFeatures = if cpuDeclared then (c.config.nixcpu.features or null) else null;
          fallback = c.config.specialisation.${nk.fallback.name}.configuration or null;
          failing = lib.filter (a: !a.assertion && lib.hasPrefix "nixkernel:" a.message) c.config.assertions;
          degrade =
            if checkAvx512Degrade && cpuFeatures != null then
              let
                old = c.extendModules {
                  modules = [
                    { nixcpu.features = lib.mkForce (withoutAvx512 cpuFeatures); }
                  ];
                };
                forced = c.extendModules {
                  modules = [
                    {
                      nixcpu.features = lib.mkForce (withoutAvx512 cpuFeatures);
                      nixkernel.level = lib.mkForce "zen4";
                    }
                  ];
                };
                refused = lib.filter (
                  a: !a.assertion && lib.hasInfix "cannot run on this host" a.message
                ) forced.config.assertions;
                levelForced = (c.options.nixkernel.level.highestPrio or 1500) < 1500;
              in
              lib.optional (
                !levelForced && lib.elem "x86_64-v3" nk.preference && old.config.nixkernel.level != "x86_64-v3"
              ) "${name}: without AVX-512 the level is ${old.config.nixkernel.level}, not x86_64-v3"
              ++ lib.optional (
                refused == [ ]
              ) "${name}: zen4 forced on a CPU without AVX-512 is not refused at evaluation"
            else
              [ ];
        in
        lib.optional (
          requireCpuFeatures && cpuFeatures == null
        ) "${name}: no recorded CPU flags reach nixcpu.features"
        ++ map (a: "${name}: ${a.message}") failing
        ++
          lib.optional ((nk.level != "generic") != isCachyos c.config)
            "${name}: the kernel ${c.config.boot.kernelPackages.kernel.name} does not match the level ${nk.level}"
        ++ lib.optional (
          nk.zfs.cachyos && ((nk.level != "generic") != hasCachyosZfs c.config)
        ) "${name}: the ZFS package does not match the level ${nk.level}"
        ++ lib.optional (
          nk.fallback.enable && fallback == null
        ) "${name}: the fallback boot entry ${nk.fallback.name} is missing"
        ++ lib.optionals (nk.fallback.enable && fallback != null) (
          lib.optional (isCachyos fallback || hasCachyosZfs fallback || fallback.nixkernel.level != "generic")
            "${name}: the fallback boot entry ${nk.fallback.name} does not run the generic kernel with the stock ZFS"
        )
        ++ degrade
      ) kernelMachines
    );

  mkFleetEvalCheck =
    {
      pkgs,
      nixosConfigurations,
      requireCpuFeatures ? false,
      checkAvx512Degrade ? true,
    }:
    fromErrors "nixkernel-fleet-eval" {
      inherit pkgs;
      errs = fleetEvalErrors {
        inherit
          nixosConfigurations
          requireCpuFeatures
          checkAvx512Degrade
          ;
      };
    };

  # --- fleet post-boot unit ----------------------------------------------------

  mkFleetVerifyUnitCheck =
    { pkgs, nixosConfigurations }:
    let
      kernelMachines = lib.filterAttrs (
        _: c: (c.config.nixkernel or { }).enable or false
      ) nixosConfigurations;
    in
    pkgs.runCommand "nixkernel-fleet-verify-unit" { } (
      lib.concatStrings (
        lib.mapAttrsToList (
          name: c:
          let
            nk = c.config.nixkernel;
            need = k.levels.${nk.level};
            vendorName =
              if (c.config.nixcpu.vendor or null) != null then
                k.cpuinfoVendor.${c.config.nixcpu.vendor}
              else
                k.cpuinfoVendor.amd;
            cpuFeatures = (c.config.nixcpu or { }).features or null;
            otherVendor = if need.vendor == "amd" then k.cpuinfoVendor.intel else k.cpuinfoVendor.amd;
            cpu = fs: {
              vendor = vendorName;
              features = fs;
            };
            file = label: cpus: pkgs.writeText "cpuinfo-${name}-${label}" (k.cpuinfoOf cpus);
            script = lib.getExe nk.cpuCheck;
            refuses = label: cpus: pattern: ''
              if ${script} ${file label cpus} 2> err; then echo "${name}: ${label} was accepted" >&2; exit 1; fi
              grep -qF ${lib.escapeShellArg pattern} err || { echo "${name}: ${label}: the message does not say '${pattern}':" >&2; cat err >&2; exit 1; }
            '';
            lacking = lib.last need.flags;
          in
          lib.optionalString (need.flags != [ ] && cpuFeatures != null) (
            ''
              ${script} ${file "recorded" (lib.replicate 4 (cpu cpuFeatures))} > /dev/null
            ''
            + refuses "a second processor without ${lacking}" [
              (cpu cpuFeatures)
              (cpu (lib.remove lacking cpuFeatures))
            ] "1 of 2 processors (first: 1) lack: ${lacking}"
            + refuses "an empty cpuinfo" [ ] "no processor in the cpuinfo"
            + lib.optionalString (need ? vendor) (
              refuses "another vendor" [
                ((cpu cpuFeatures) // { vendor = otherVendor; })
              ] "vendor=${otherVendor}(need ${k.cpuinfoVendor.${need.vendor}})"
            )
          )
        ) kernelMachines
      )
      + "touch $out\n"
    );
in
{
  inherit
    cacheTrustErrors
    mkCacheTrustCheck
    fleetEvalErrors
    mkFleetEvalCheck
    mkFleetVerifyUnitCheck
    ;
}
