# SPDX-License-Identifier: MIT OR Apache-2.0
# kernel-ceiling against a made-up kernel source (git repository, ZFS tarballs and release METAs on file://): the newest kernel unsupported (the
# older supported one is chosen, or the current one stays), the newest supported, and a limit that cannot be read.
{ pkgs, kernelCeiling }:
pkgs.runCommand "nixkernel-kernel-ceiling"
  {
    nativeBuildInputs = [
      kernelCeiling
      pkgs.git
      pkgs.gnutar
      pkgs.gzip
      pkgs.jq
    ];
  }
  ''
    export HOME=$PWD GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    fail() { echo "FAIL: $*" >&2; exit 1; }

    # the OpenZFS releases: 2.4.5 supports up to 7.3, 2.5.0 up to 7.4; the fork's tarball of 2.4.5 claims 7.4 itself
    meta() { printf 'Version: %s\nLinux-Maximum: %s\nLinux-Minimum: 4.18\n' "$1" "$2"; }
    meta 2.4.5 7.3 > META-2.4.5
    meta 2.5.0 7.4 > META-2.5.0
    for v in 2.4.5 2.5.0; do mkdir -p t/zfs-$v/sub; meta $v 7.4 > t/zfs-$v/META; echo 'Linux-Maximum: 1.0' > t/zfs-$v/sub/META; tar -C t -czf zfs-$v.tar.gz zfs-$v; done

    git init -q -b release src
    rev() { # KERNEL ZFS: one commit of the source
      mkdir -p src/kernel-cachyos src/zfs-cachyos
      jq -n --arg k "$1" '{"linux-cachyos": {version: $k}}' > src/kernel-cachyos/version.json
      jq -n --arg z "$2" --arg u "file://$PWD/zfs-$2.tar.gz" '{"linux-cachyos": {version: $z, url: $u}}' > src/zfs-cachyos/version.json
      git -C src add -A && git -C src commit -q --allow-empty -m "$1 $2" && git -C src rev-parse HEAD
    }
    run() { kernel-ceiling --source "file://$PWD/src" --openzfs "file://$PWD/META-@V@" --current "$1" linux-cachyos 2> err; }

    old=$(rev 7.3.1 2.4.5)
    good=$(rev 7.3.10 2.4.5)
    new=$(rev 7.4.0 2.4.5)

    [ "$(run "$old")" = "$good" ] || fail "newest unsupported: the newest supported revision must be chosen"
    grep -q 'linux-cachyos is Linux 7.4.0, ZFS 2.4.5 supports up to 7.3' err || { cat err >&2; fail "the refusal must name kernel, ZFS and limit"; }
    [ "$(run "$good")" = "$good" ] || fail "newest unsupported: the current kernel must stay"
    grep -q 'the kernel stays' err || fail "a kernel that stays must be said"

    # a release without a third number, or a candidate of one, is of its series too
    for short in 7.4 7.4-rc2; do
      rev "$short" 2.4.5 > /dev/null
      [ "$(run "$good")" = "$good" ] || fail "$short must be refused under a limit of 7.3"
    done
    rev 7 2.4.5 > /dev/null
    if run "$good" > out; then fail "a version without a minor number must fail"; fi
    [ ! -s out ] || fail "a version without a minor number must print no revision"

    newest=$(rev 7.4.0 2.5.0)
    [ "$(run "$good")" = "$newest" ] || fail "newest supported: it must be chosen"

    KERNEL_CEILING_CACHE=$PWD/cache run "$good" > /dev/null
    mv META-2.5.0 gone
    [ "$(KERNEL_CEILING_CACHE=$PWD/cache run "$good")" = "$newest" ] || fail "a limit read before must come from the cache"
    if run "$good" >out; then fail "an unreadable limit must fail"; fi
    [ ! -s out ] || fail "an unreadable limit must print no revision"
    touch $out
  ''
