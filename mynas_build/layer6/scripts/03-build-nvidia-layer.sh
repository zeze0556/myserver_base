#!/bin/bash
# 03-x-driver 手工层: 复用已为同版本内核验证的 NVIDIA ground-truth 文件
set -euo pipefail
ROOT6=/data/mynas_build/layer6
SRC=/data/mynas_build/chroot          # 已验证的同源完整 rootfs
OUT=$ROOT6/layers-src/03-x-driver
KVER="${KVER:-$(ls -d /data/mynas_build/chroot/lib/modules/*/ 2>/dev/null | head -1 | xargs -r basename)}"
[ -n "$KVER" ] || { echo "E: 无法从 chroot/lib/modules 发现 KVER"; exit 1; }
# 升级自清: OUT 不经过 reextract 重建, 旧版本 ko 目录会残留并混入 squashfs, 先清空模块树。
rm -rf "$OUT/usr/lib/modules"
LOG=$ROOT6/logs/03-nvidia.log
mkdir -p "$OUT"
echo "[*] 构建 03-x-driver 层 -> $OUT"

# 1) 5 个专有内核模块(已 zst 压缩, 同内核 ABI)
for ko in nvidia nvidia-drm nvidia-modeset nvidia-uvm nvidia-peermem; do
  s="$SRC/lib/modules/$KVER/updates/dkms/$ko.ko.zst"
  [ -f "$s" ] || { echo "E: 缺 $s"; exit 1; }
  mkdir -p "$OUT/usr/lib/modules/$KVER/updates/dkms"
  cp -a "$s" "$OUT/usr/lib/modules/$KVER/updates/dkms/"
done

# 2) 用户态库(libnvidia-*, 含版本号与 sonma 软链)
mkdir -p "$OUT/usr/lib/x86_64-linux-gnu"
find "$SRC/usr/lib/x86_64-linux-gnu" -maxdepth 1 -name "libnvidia*" -print0 \
  | while IFS= read -r -d '' f; do cp -a "$f" "$OUT/usr/lib/x86_64-linux-gnu/"; done

# 3) nvidia-smi
mkdir -p "$OUT/usr/local/bin"; cp -a "$SRC/usr/local/bin/nvidia-smi" "$OUT/usr/local/bin/"

# 4) GSP firmware
mkdir -p "$OUT/usr/lib/firmware/nvidia"
cp -a "$SRC/usr/lib/firmware/nvidia/$KVER"* "$OUT/usr/lib/firmware/nvidia/" 2>/dev/null || \
  cp -a "$SRC/usr/lib/firmware/nvidia/." "$OUT/usr/lib/firmware/nvidia/"

# 5) xorg 驱动配置
mkdir -p "$OUT/usr/share/live/config/xserver-xorg"
cp -a "$SRC/usr/share/live/config/xserver-xorg/nvidia.conf" "$OUT/usr/share/live/config/xserver-xorg/"

# 6) 层标记(供 verify 识别手工层加载)
mkdir -p "$OUT/etc/mynas-layers"
echo "layer=03-x-driver nvidia=580.178.04 kernel=$KVER" > "$OUT/etc/mynas-layers/03-x-driver.conf"

echo "[+] 03 层文件数 $(find "$OUT" -type f | wc -l), 体积 $(du -sh "$OUT"|cut -f1)"
find "$OUT" -type f | sed "s#$OUT##" | sort
