#!/bin/bash
# =============================================================================
# 10-pack-squashfs.sh — 6 层 squashfs 打包 + .module profile
# base 用硬链接 stage 清理后打包, 不污染源 base.chroot(保护可重建性)。压缩 zstd-19。
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
BASE=$ROOT6/build/base.chroot
SRC=$ROOT6/layers-src
STAGE=$ROOT6/stage/live
LOG=$ROOT6/logs/10-pack.log
mkdir -p "$STAGE"; : > "$LOG"
EXCLUDE=(-no-progress -wildcards -e 'proc/*' 'sys/*' 'dev/pts/*' 'run/*' 'tmp/*'
  'var/cache/apt/archives/*.deb' 'var/tmp/*' 'root/.bash_history' 'opt/local-debs/*')
mksq(){ mksquashfs "$1" "$2" -noappend -comp zstd -Xcompression-level 19 "${EXCLUDE[@]}" >>"$LOG" 2>&1; }

echo "[*] base 硬链接 stage + 清理(不污染源)"
BASE_STAGE=$ROOT6/build/base.packstage
rm -rf "$BASE_STAGE"; cp -al "$BASE" "$BASE_STAGE"
chroot "$BASE_STAGE" apt-get clean 2>/dev/null || true
rm -rf "$BASE_STAGE/opt/local-debs"
find "$BASE_STAGE/var/log" -type f \( -name "*.log" -o -name "*.gz" \) -truncate -s 0 2>/dev/null || true
mksq "$BASE_STAGE" "$STAGE/01-base.squashfs"
for L in 02-fs-module 03-x-driver 04-x-org 05-virt 06-docker; do
  [ -d "$SRC/$L" ] && { echo "[*] mksquashfs $L"; mksq "$SRC/$L" "$STAGE/$L.squashfs"; }
done
rm -rf "$BASE_STAGE"

cd "$STAGE"
ls -1 *.squashfs | sort > filesystem.full.module
echo "01-base.squashfs" > filesystem.base.module
cp filesystem.base.module filesystem.core.module
echo "01-base.squashfs 02-fs-module.squashfs" > filesystem.fs.module
echo "01-base.squashfs 02-fs-module.squashfs 03-x-driver.squashfs 04-x-org.squashfs" > filesystem.desktop.module
echo "01-base.squashfs 05-virt.squashfs" > filesystem.virt.module
echo "01-base.squashfs 06-docker.squashfs" > filesystem.docker.module
echo
echo "[+] squashfs:"; ls -lh "$STAGE"/*.squashfs
echo "[+] profiles:"; for m in "$STAGE"/filesystem.*.module; do echo "  $(basename "$m"): $(cat "$m"|tr '\n' ' ')"; done
echo "源 base 完整性: $(ls "$BASE/opt/local-debs/" 2>/dev/null | wc -l) 个 local-deb 保留"
