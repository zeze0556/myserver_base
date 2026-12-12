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
# KVER 优先取 auto_build export; 单跑回退到老链路 chroot 实际模块目录(唯一事实来源,
# 确定性, 不依赖文件 mtime), 保证内核升级后自动跟随且多 deb 共存也不会选错。
if [ -z "${KVER:-}" ]; then
  KVER=$(ls -d /data/mynas_build/chroot/lib/modules/*/ 2>/dev/null | head -1 | xargs -r basename)
fi
[ -n "$KVER" ] || { echo "E: 无法确定 KVER (无 export 且 chroot/lib/modules 为空)"; exit 1; }
KDEB=$(cd "$BASE/opt/local-debs" && ls linux-image-${KVER}_*.deb 2>/dev/null | head -1)
[ -n "$KDEB" ] || { echo "E: 未找到内核 deb linux-image-${KVER}_*.deb"; exit 1; }
# 升级自清: 复用 base.chroot 时可能残留旧版本 linux-image, 先 purge 非目标内核,
# 保证 base 层只含当前 KVER(否则双内核会一起被打进 squashfs)。
OLD_KERS=$(chroot "$BASE" dpkg-query -W -f='${Package}\n' 'linux-image-*-rix' 2>/dev/null \
            | grep -vx "linux-image-$KVER" || true)
if [ -n "$OLD_KERS" ]; then
  echo "[*] 移除残留旧内核: $OLD_KERS"
  chroot "$BASE" apt-get purge -y --no-install-recommends $OLD_KERS 2>/dev/null \
    || chroot "$BASE" dpkg --purge $OLD_KERS || echo "[warn] 旧内核 purge 未完全成功: $OLD_KERS"
fi
# 必须经 chroot 内 shell 展开/定位; 用完整相对路径避免字面 glob
chroot "$BASE" bash -c "apt-get install -y --no-install-recommends ./opt/local-debs/$KDEB"

echo "[*] 生成 locale (C.UTF-8 + en_US)"
chroot "$BASE" bash -c 'sed -i "s/^# *\(en_US.UTF-8\)/\1/; s/^# *\(C.UTF-8\)/\1/" /etc/locale.gen 2>/dev/null; locale-gen C.UTF-8 en_US.UTF-8 || true'
chroot "$BASE" update-locale LANG=C.UTF-8 || true

echo "[+] base 构建完成, 包数:"
chroot "$BASE" dpkg-query -W | wc -l
