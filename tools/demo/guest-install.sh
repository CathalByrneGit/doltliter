# Runs inside the guest: compile doltliter and hand the installed package back.
set -ex
prefix=$1
sudo mkdir -p "$prefix"; sudo mount -o ro /dev/wdb "$prefix"
export PATH=$prefix/bin:$PATH
export DOLTLITE_HOME=/tmp/dl DOLTLITER_STRATEGY=system
cp -r /mnt/io/dl /tmp/dl; cp -r /mnt/io/src /tmp/doltliter; mkdir -p /tmp/lib
R CMD INSTALL --no-docs --no-test-load --built-timestamp='2026-01-01 00:00:00 UTC' -l /tmp/lib /tmp/doltliter
aarch64-conda-linux-gnu-strip --strip-unneeded /tmp/lib/doltliter/libs/doltliter.so
tar cf /tmp/doltliter.tar -C /tmp/lib doltliter
cp /tmp/doltliter.tar /mnt/io/doltliter.tar.part
sync; mv /mnt/io/doltliter.tar.part /mnt/io/doltliter.tar
