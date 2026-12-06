#!/bin/bash
# 阶段0: debootstrap 最小 trixie base 根(minbase 变体)
set -euo pipefail
ROOT6=/data/mynas_build/layer6
MIRROR=https://mirrors.ustc.edu.cn/debian
REL=trixie
BASE=$ROOT6/build/base.chroot
LOG=$ROOT6/logs/00-debootstrap.log

mkdir -p "$ROOT6/build" "$ROOT6/logs"
if [ -x "$BASE/usr/bin/apt-get" ]; then
  echo "[skip] base.chroot 已存在 debootstrap 产物"
  exit 0
fi
echo "[*] debootstrap $REL minbase -> $BASE"
debootstrap --variant=minbase --arch=amd64 \
  --include=apt-utils,ca-certificates,gnupg,systemd,systemd-sysv,dbus \
  "$REL" "$BASE" "$MIRROR" 2>&1 | tee "$LOG"
echo "[+] debootstrap 完成"
ls "$BASE" | tr '\n' ' '; echo
