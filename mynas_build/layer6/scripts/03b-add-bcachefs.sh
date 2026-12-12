#!/bin/bash
# 02 层追加 bcachefs: 内核模块 + bcachefs-tools(本地 deb 解包) + depmod 元数据
set -euo pipefail
ROOT6=/data/mynas_build/layer6
SRC=/data/mynas_build/chroot
OUT=$ROOT6/layers-src/02-fs-module
KVER="${KVER:-$(ls -d /data/mynas_build/chroot/lib/modules/*/ 2>/dev/null | head -1 | xargs -r basename)}"
[ -n "$KVER" ] || { echo "E: 无法从 chroot/lib/modules 发现 KVER"; exit 1; }
DEB=$(ls $ROOT6/build/debs-fs/bcachefs-tools_*.deb | head -1)

# 1) bcachefs.ko
mkdir -p "$OUT/usr/lib/modules/$KVER/updates/dkms"
cp -a "$SRC/lib/modules/$KVER/updates/dkms/bcachefs.ko.zst" "$OUT/usr/lib/modules/$KVER/updates/dkms/"

# 2) bcachefs-tools: 从本地 deb 解包提取(保证文件清单与包一致)
TMP=$(mktemp -d)
dpkg-deb -x "$DEB" "$TMP"
( cd "$TMP" && tar cf - . ) | ( cd "$OUT" && tar xf - )
# dpkg 元数据(供 bottom 合并)
mkdir -p "$OUT/var/lib/dpkg/info"
dpkg-deb -e "$DEB" "$TMP/DEBIAN"
cp -a "$TMP/DEBIAN"/* "$OUT/var/lib/dpkg/info/" 2>/dev/null || true
# status 段落
VER=$(dpkg-deb -f "$DEB" Version); ARCH=$(dpkg-deb -f "$DEB" Architecture)
cat >> "$OUT/var/lib/dpkg/status" <<ST
Package: bcachefs-tools
Status: install ok installed
Priority: optional
Version: $VER
Architecture: $ARCH
Description: bcachefs filesystem tools (layer 02)
ST
rm -rf "$TMP"
echo "[+] bcachefs 已叠加到 02 层: $(find "$OUT" -name '*bcachefs*' | wc -l) 个相关路径"
