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
# 注入 base-overlay: ①运行时 depmod service(在 systemd-modules-load 前重建多层模块索引,
# 含功能层 updates/dkms 的 bcachefs/nvidia) ②eMMC 保护: journald volatile + /var/log tmpfs
# + mask rsyslog. 仅作用于 packstage, 不污染源 base.chroot。
if [ -d "$ROOT6/base-overlay" ]; then
  echo "[*] 注入 base-overlay (mynas-depmod + eMMC 日志保护)"
  cp -a "$ROOT6/base-overlay"/. "$BASE_STAGE"/
  # mynas-depmod 软链与脚本
  l="$BASE_STAGE/etc/systemd/system/multi-user.target.wants/mynas-depmod.service"
  tgt=$(readlink -f "$l"); [ -e "$tgt" ] || { echo "E: base-overlay mynas-depmod 软链悬空"; exit 1; }
  [ -x "$BASE_STAGE/usr/local/sbin/mynas-depmod.sh" ] || { echo "E: mynas-depmod.sh 不可执行"; exit 1; }
  # eMMC 日志保护硬断言(2026-12-12): 防止重建时漏掉
  grep -q 'Storage=volatile' "$BASE_STAGE/etc/systemd/journald.conf.d/volatile.conf"     || { echo "E: 缺 journald volatile.conf"; exit 1; }
  [ -f "$BASE_STAGE/usr/lib/systemd/system/var-log.mount" ]     || { echo "E: 缺 var-log.mount"; exit 1; }
  grep -q 'What=tmpfs' "$BASE_STAGE/usr/lib/systemd/system/var-log.mount"     || { echo "E: var-log.mount 未挂 tmpfs"; exit 1; }
  vl="$BASE_STAGE/etc/systemd/system/local-fs.target.wants/var-log.mount"
  [ "$(readlink "$vl")" = "/usr/lib/systemd/system/var-log.mount" ]     || { echo "E: var-log.mount 未 enable"; exit 1; }
  [ "$(readlink "$BASE_STAGE/etc/systemd/system/multi-user.target.wants/rsyslog.service")" = "/dev/null" ]     || { echo "E: rsyslog 未 mask"; exit 1; }
  [ "$(readlink "$BASE_STAGE/etc/systemd/system/rsyslog.service")" = "/dev/null" ]     || { echo "E: rsyslog.service 单元未 mask"; exit 1; }
  echo "[+] eMMC 日志保护断言通过 (volatile journald + tmpfs /var/log + rsyslog masked)"
fi
mksq "$BASE_STAGE" "$STAGE/01-base.squashfs"
for L in 02-fs-module 03-x-driver 04-x-org 05-virt 06-docker 07-kiosk 08-tbook-hw 09-audio; do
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
echo "01-base.squashfs 02-fs-module.squashfs 04-x-org.squashfs 07-kiosk.squashfs 08-tbook-hw.squashfs 09-audio.squashfs" > filesystem.kiosk.module
echo
echo "[+] squashfs:"; ls -lh "$STAGE"/*.squashfs
echo "[+] profiles:"; for m in "$STAGE"/filesystem.*.module; do echo "  $(basename "$m"): $(cat "$m"|tr '\n' ' ')"; done
echo "源 base 完整性: $(ls "$BASE/opt/local-debs/" 2>/dev/null | wc -l) 个 local-deb 保留"
