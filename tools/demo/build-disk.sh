#!/usr/bin/env bash
# Build the in-browser demo's files into OUT (default site/demo).
#
#   disk/     an ext4 image holding R, DBI, bit64 and doltliter for arm64, cut
#             into 1 MiB pieces and gzipped. The page fetches a piece the first
#             time R reads from it, so a visitor downloads only what is used.
#   unkernel/ the Linux kernel (WebAssembly) that runs it.
#
# R and its libraries are prebuilt conda-forge packages, pinned in the lock
# file. doltliter is compiled from this checkout inside unkernel itself, so no
# arm64 machine is needed. Takes about 5 minutes.
#
# Needs: node 24+, python3, readelf, mke2fs, curl, unzip, and micromamba
# ($MICROMAMBA).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../.." && pwd)
out=${1:-$repo/site/demo}; mkdir -p "$out"; out=$(cd "$out" && pwd)
work=${WORK:-$(mktemp -d)}; mkdir -p "$work"
mm=${MICROMAMBA:-micromamba}; node=${NODE:-node}
unkernel_version=$(cat "$here/unkernel-version.txt")
dolt=$(tr -d ' \n\r' < "$repo/tools/doltlite-version.txt"); dolt=${dolt#v}
export SOURCE_DATE_EPOCH=1767225600 E2FSPROGS_FAKE_TIME=1767225600
uuid=6d2b4c0e-7a51-4f5e-9c39-d01711730001

echo "== unkernel $unkernel_version"
(cd "$work" && npm init -y >/dev/null && npm install --silent --no-save --ignore-scripts "unkernel@$unkernel_version")
uk=$work/node_modules/unkernel

echo "== R for arm64"
# The prefix is written into the installed files, so it must be the path the
# guest mounts it at.
export MAMBA_ROOT_PREFIX=$work/mamba CONDA_OVERRIDE_GLIBC=2.39 CONDA_OVERRIDE_LINUX=6.12
prefix=/opt/doltliter-demo
if [ ! -e "$prefix/lib/R" ]; then
  mkdir -p "$prefix" && rmdir "$prefix"
  "$mm" create -y -q -p "$prefix" --platform linux-aarch64 -f "$here/conda-linux-aarch64.lock"
fi
rm -f "$work/full.img"
mke2fs -q -t ext4 -U "$uuid" -d "$prefix" "$work/full.img" 3G

echo "== compile doltliter in the guest"
io=$work/io; rm -rf "$io"; mkdir -p "$io/src" "$io/dl/include" "$io/dl/lib"
(cd "$repo" && tar cf - DESCRIPTION NAMESPACE LICENSE R src man configure cleanup tools inst) | tar xf - -C "$io/src"
lib=doltlite-lib-linux-arm64-$dolt
curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors -o "$work/lib.zip" \
  "https://github.com/dolthub/doltlite/releases/download/v$dolt/$lib.zip"
unzip -qo "$work/lib.zip" -d "$work/lib"
cp "$work/lib/$lib"/*.h "$io/dl/include/"; cp "$work/lib/$lib/libdoltlite.a" "$io/dl/lib/"
cp "$here/guest-install.sh" "$io/"
"$node" "$uk/dist/cli.mjs" --distro debian --no-net --mem 2048 --timeout 1200 \
  --disk "$work/full.img:ro" --mount "$io:/mnt/io" \
  --input "bash /mnt/io/guest-install.sh $prefix > /mnt/io/log 2>&1; sudo poweroff"$'\n' --input-delay 8 > "$work/console.log" 2>&1 || true
[ -s "$io/doltliter.tar" ] || { tail -40 "$io/log" "$work/console.log"; exit 1; }

echo "== slim root"
stage=$(mktemp -d /dev/shm/doltliter-demo.XXXXXX)/root
trap 'rm -rf "$(dirname "$stage")"' EXIT
python3 "$here/slim.py" "$prefix" "$io/doltliter.tar" "$work/root" "$stage"
size=$(( $(du -sm --apparent-size "$stage" | cut -f1) * 13 / 10 + 16 ))
rm -f "$work/demo.img"
mke2fs -q -t ext4 -O ^has_journal -m 0 -U "$uuid" -E "hash_seed=$uuid,root_owner=0:0" -d "$stage" "$work/demo.img" "${size}M"

echo "== pack"
python3 "$here/pack.py" "$work/demo.img" "$out/disk"
rm -rf "$out/unkernel"; mkdir -p "$out/unkernel/_chunks"
cp "$uk/dist/web.mjs" "$uk/dist/unkernel.wasm" "$out/unkernel/"
# .txt, so that litedown does not render them as pages.
cp "$uk/LICENSE" "$out/unkernel/LICENSE.txt"; cp "$uk/LICENSE-MIT" "$out/unkernel/LICENSE-MIT.txt"
cp "$uk/THIRD-PARTY.md" "$out/unkernel/THIRD-PARTY.txt"
cp "$uk"/dist/_chunks/*.mjs "$out/unkernel/_chunks/"

echo "== check"
"$node" "$here/check.mjs" "$uk/dist/node.mjs" "$out"
du -sh "$out/disk" "$out/unkernel"
