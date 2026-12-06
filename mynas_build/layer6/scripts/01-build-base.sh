#!/bin/bash
# 阶段1: 在 minbase 上安装 base 白名单 + 自定义内核, 形成 01-base 层根
set -euo pipefail
ROOT6=/data/mynas_build/layer6
BASE=$ROOT6/build/base.chroot
LOG=$ROOT6/logs/01-build-base.log
export DEBIAN_FRONTEND=noninteractive

echo "[*] 挂载虚拟文件系统"
mountpoint -q "$BASE/proc" || mount --bind /proc "$BASE/proc"
mountpoint -q "$BASE/sys"  || mount --bind /sys  "$BASE/sys"
mountpoint -q "$BASE/dev"  || mount --bind /dev  "$BASE/dev"
mountpoint -q "$BASE/dev/pts" || mount --bind /dev/pts "$BASE/dev/pts"

cleanup(){ umount -l "$BASE/dev/pts" "$BASE/dev" "$BASE/sys" "$BASE/proc" 2>/dev/null || true; }
trap cleanup EXIT

echo "[*] apt update"
chroot "$BASE" apt-get update

echo "[*] 安装 base 功能白名单"
PKGS=$(grep -vE '^\s*#|^\s*$' "$ROOT6/build/base-packages.list" | tr '\n' ' ')
chroot "$BASE" apt-get install -y --no-install-recommends $PKGS

echo "[*] 安装自定义内核 deb"
KDEB=$(cd "$BASE/opt/local-debs" && ls linux-image-6.18.66-rix_*.deb | head -1)
[ -n "$KDEB" ] || { echo "E: 未找到内核 deb"; exit 1; }
# 必须经 chroot 内 shell 展开/定位; 用完整相对路径避免字面 glob
chroot "$BASE" bash -c "apt-get install -y --no-install-recommends ./opt/local-debs/$KDEB"

echo "[*] 生成 locale (C.UTF-8 + en_US)"
chroot "$BASE" bash -c 'sed -i "s/^# *\(en_US.UTF-8\)/\1/; s/^# *\(C.UTF-8\)/\1/" /etc/locale.gen 2>/dev/null; locale-gen C.UTF-8 en_US.UTF-8 || true'
chroot "$BASE" update-locale LANG=C.UTF-8 || true

echo "[+] base 构建完成, 包数:"
chroot "$BASE" dpkg-query -W | wc -l
