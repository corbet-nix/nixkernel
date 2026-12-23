# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix
#
# Five checks, each proving its claims in both directions (a check that cannot fail is worthless):
#
#   eval-tests    lib/levels.nix as plain functions (levels.nix), the module through nixpkgs'
#                 eval-config (module.nix), the pinned module (pinned.nix) and the exported
#                 lib.checks helpers (lib-checks.nix). Evaluation only.
#   verify-unit   the post-boot script as the module builds it, run against cpuinfo look-alikes
#                 (unit.nix). Builds one small shell script; no kernel is built or downloaded.
#   fleet-checks  the exported lib.checks derivations (cache trust, fleet evaluation, fleet unit
#                 verification) built and run against synthetic fixtures (lib-checks.nix).
#   kernel-ceiling  the revision an updater may lock, against a made-up kernel source (kernel-ceiling.nix).
#   format        nixfmt leaves every .nix file unchanged.
{
  pkgs,
  lib,
  nixpkgs,
  system,
  nixkernelModule,
  pinnedModule,
  kernelCeiling,
}:
let
  fixtures = import ./fixtures.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      nixkernelModule
      ;
  };

  libChecks = import ./lib-checks.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      nixkernelModule
      fixtures
      ;
  };

  results =
    import ./levels.nix { inherit lib fixtures; }
    ++ import ./module.nix { inherit lib fixtures; }
    ++ import ./pinned.nix {
      inherit
        pkgs
        lib
        nixpkgs
        system
        nixkernelModule
        pinnedModule
        fixtures
        ;
    }
    ++ libChecks.evalResults;
  failed = lib.filter (r: !r.ok) results;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;
in
{
  eval-tests =
    if failed == [ ] then
      pkgs.runCommand "nixkernel-eval-tests" { } ''
        echo "${toString (lib.length results)} eval tests passed" > $out
      ''
    else
      throw "nixkernel eval tests failed:\n${report}";

  verify-unit = import ./unit.nix { inherit pkgs lib fixtures; };

  fleet-checks = libChecks.buildCheck;

  kernel-ceiling = import ./kernel-ceiling.nix { inherit pkgs kernelCeiling; };

  format = pkgs.runCommand "nixkernel-format" { nativeBuildInputs = [ pkgs.nixfmt ]; } ''
    cd ${../.}
    find . -name '*.nix' -print0 | xargs -0 nixfmt --check
    touch $out
  '';
}
