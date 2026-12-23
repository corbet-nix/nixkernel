# SPDX-License-Identifier: MIT OR Apache-2.0
# kernel-ceiling: the newest revision of the kernel source whose kernels our out-of-tree modules support. The twin of nixkernel.floors: a floor
# refuses a kernel that is too old, this picks none that is too new. Prints one revision on stdout; why newer ones were passed over, on stderr.
#
#   kernel-ceiling [--source GIT] [--ref release] [--openzfs URL-with-@V@] --current REV VARIANT...
#
# VARIANT is a key of the source's version.json files (linux-cachyos = the `latest` line, linux-cachyos-server, ...). No version number is kept
# by hand: the limit is read from the ZFS the source pairs with the revision, as the LOWER of two Linux-Maximum values: the META of that very
# tarball, and the META of the OpenZFS release of the same version (the source's fork raises its own before upstream has a release that does).
# ZFS is the one module that declares a maximum. DRBD declares none, evdi only a minimum: their gate is their own build.
# KERNEL_CEILING_CACHE: a directory that keeps each limit read (both METAs belong to one release and never change), so an hourly caller fetches a tarball once.
# The answer is never older than REV: with nothing newer that is supported, REV itself. Status 2 when a limit cannot be read (unknown, not "yes").
source=https://github.com/xddxdd/nix-cachyos-kernel.git
ref=release
openzfs=https://raw.githubusercontent.com/openzfs/zfs/zfs-@V@/META
current=
while [ $# -gt 0 ]; do
  case $1 in
    --source) source=$2; shift 2 ;;
    --ref) ref=$2; shift 2 ;;
    --openzfs) openzfs=$2; shift 2 ;;
    --current) current=$2; shift 2 ;;
    -*) echo "kernel-ceiling: unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
[ -n "$current" ] && [ $# -gt 0 ] || { echo "usage: kernel-ceiling --current REV VARIANT..." >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git clone -q --single-branch --branch "$ref" --no-checkout "$source" "$work/src"

unknown() { echo "kernel-ceiling: $*" >&2; exit 2; }
linux_maximum() { sed -n 's/^Linux-Maximum:[[:space:]]*//p'; }

declare -A limits
# limit ZFS_TARBALL_URL ZFS_VERSION: sets $max
limit() {
  local fork upstream cached=''
  [ -z "${KERNEL_CEILING_CACHE:-}" ] || cached=$KERNEL_CEILING_CACHE/$(printf '%s %s' "$1" "$2" | sha256sum | cut -d' ' -f1)
  if [ -z "${limits[$1]:-}" ] && [ -n "$cached" ] && [ -s "$cached" ]; then limits[$1]=$(cat "$cached"); fi
  if [ -z "${limits[$1]:-}" ]; then
    fork=$(curl -fsSL --max-time 300 "$1" | tar -xzO --wildcards --no-wildcards-match-slash '*/META' | linux_maximum) || unknown "no META in $1"
    upstream=$(curl -fsSL --max-time 60 "${openzfs//@V@/$2}" | linux_maximum) || unknown "no META of the OpenZFS release $2"
    [ -n "$fork" ] && [ -n "$upstream" ] || unknown "a META of ZFS $2 names no Linux-Maximum"
    limits[$1]=$(printf '%s\n' "$fork" "$upstream" | sort -V | head -n 1)
    if [ -n "$cached" ]; then mkdir -p "$KERNEL_CEILING_CACHE" && printf '%s\n' "${limits[$1]}" > "$cached"; fi
  fi
  max=${limits[$1]}
}

# supported REV VARIANT...: 0 when every variant's kernel is within its ZFS; else $why
supported() {
  local rev=$1 v kernel url version series
  shift
  git -C "$work/src" show "$rev:kernel-cachyos/version.json" > "$work/kernel.json" || unknown "$rev: no kernel-cachyos/version.json"
  git -C "$work/src" show "$rev:zfs-cachyos/version.json" > "$work/zfs.json" || unknown "$rev: no zfs-cachyos/version.json"
  for v in "$@"; do
    kernel=$(jq -er --arg v "$v" '.[$v].version' "$work/kernel.json") || unknown "$rev: no kernel $v"
    url=$(jq -er --arg v "$v" '.[$v].url' "$work/zfs.json") || unknown "$rev: no ZFS for $v"
    version=$(jq -er --arg v "$v" '.[$v].version' "$work/zfs.json") || unknown "$rev: no ZFS version for $v"
    limit "$url" "$version"
    # major.minor, also of "7.4" and "7.4-rc2"; a version without both is unknown, never "supported"
    [[ $kernel =~ ^([0-9]+\.[0-9]+)($|[^0-9]) ]] || unknown "$rev: $v version $kernel has no major.minor"
    series=${BASH_REMATCH[1]}
    if [ "$(printf '%s\n' "$series" "$max" | sort -V | tail -n 1)" != "$max" ]; then
      why="$v is Linux $kernel, ZFS $version supports up to $max"
      return 1
    fi
  done
}

git -C "$work/src" rev-list --max-count=400 HEAD > "$work/revs"
passed=0
while read -r rev; do
  [ "$rev" != "$current" ] || break
  if supported "$rev" "$@"; then
    echo "$rev"
    exit 0
  fi
  [ "$passed" -gt 0 ] || echo "kernel-ceiling: newest revision ${rev:0:12} passed over: $why" >&2
  passed=$((passed + 1))
done < "$work/revs"
[ "$passed" -eq 0 ] || echo "kernel-ceiling: no newer revision is supported ($passed passed over): the kernel stays at ${current:0:12}" >&2
echo "$current"
