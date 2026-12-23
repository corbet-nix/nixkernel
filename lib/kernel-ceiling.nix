# SPDX-License-Identifier: MIT OR Apache-2.0
# The command of kernel-ceiling.sh (see its header).
{ pkgs }:
pkgs.writeShellApplication {
  name = "kernel-ceiling";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.curl
    pkgs.git
    pkgs.gnused
    pkgs.gnutar
    pkgs.gzip
    pkgs.jq
  ];
  text = builtins.readFile ./kernel-ceiling.sh;
}
