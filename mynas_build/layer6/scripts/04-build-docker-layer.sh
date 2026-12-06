#!/bin/bash
# 06-docker 层: 配置 docker 源后 apt 安装, 再差集提取(逻辑同通用脚本 + 源配置)
set -euo pipefail
ROOT6=/data/mynas_build/layer6
SRC=/data/mynas_build/chroot
BASE=$ROOT6/build/base.chroot
NAME=06-docker
SNAP=$ROOT6/build/snap-$NAME
OUT=$ROOT6/layers-src/$NAME
LOG=$ROOT6/logs/04-docker.log
export DEBIAN_FRONTEND=noninteractive
PKGS=$(grep -v '^$' $ROOT6/build/layer-defs/06-docker.pkgs | tr '\n' ' ')

rm -rf "$SNAP"; cp -al "$BASE" "$SNAP"
# 复刻已验证的 docker 源与 keyring
install -d "$SNAP/etc/apt/keyrings" "$SNAP/etc/apt/sources.list.d"
cp -a "$SRC/etc/apt/keyrings/docker.asc" "$SNAP/etc/apt/keyrings/"
cp -a "$SRC/etc/apt/sources.list.d/docker.list" "$SNAP/etc/apt/sources.list.d/"

for m in proc sys dev; do mountpoint -q "$SNAP/$m" || mount --bind /$m "$SNAP/$m"; done
mountpoint -q "$SNAP/dev/pts" || mount --bind /dev/pts "$SNAP/dev/pts"
cleanup(){ umount -l "$SNAP/dev/pts" "$SNAP/dev" "$SNAP/sys" "$SNAP/proc" 2>/dev/null||true; }
trap cleanup EXIT

chroot "$SNAP" dpkg-query -W -f='${Package}\n' | sort > /tmp/dbefore.txt
# mynas-initramfs-noop: 容器内 chroot 无设备, update-initramfs 会 do_wait 挂起; 层构建不需要 initrd(由20脚本专建)
		chroot "$SNAP" bash -c 'printf "#!/bin/sh\\nexit 0\\n" > /usr/sbin/update-initramfs; chmod +x /usr/sbin/update-initramfs' 2>/dev/null || true
	chroot "$SNAP" apt-get update >>"$LOG" 2>&1
chroot "$SNAP" apt-get install -y --no-install-recommends $PKGS >>"$LOG" 2>&1
chroot "$SNAP" dpkg-query -W -f='${Package}\n' | sort > /tmp/dafter.txt
comm -13 /tmp/dbefore.txt /tmp/dafter.txt > "$ROOT6/build/$NAME.newpkgs"
echo "[*] docker 新增包: $(wc -l <$ROOT6/build/$NAME.newpkgs)"; cat "$ROOT6/build/$NAME.newpkgs"

rm -rf "$OUT"; mkdir -p "$OUT/var/lib/dpkg/info"
while read -r p; do
  [ -z "$p" ] && continue
  lf="$SNAP/var/lib/dpkg/info/$p.list"; [ -f "$lf" ] || lf=$(ls "$SNAP/var/lib/dpkg/info/$p":*.list 2>/dev/null | head -1)
  [ -f "$lf" ] || { echo "  [warn] 无 .list 跳过 $p"; continue; }
  while IFS= read -r f; do
    s="$SNAP$f"; [ -e "$s" ] || [ -L "$s" ] || continue
    case "$f" in /lib|/bin|/sbin) continue ;; /lib/*|/bin/*|/sbin/*) realf="/usr$f" ;; *) realf="$f" ;; esac
    d="$OUT$realf"
    if [ -d "$s" ] && [ ! -L "$s" ]; then mkdir -p "$d"
    else mkdir -p "$(dirname "$d")"; ln -f "$s" "$d" 2>/dev/null || cp -a "$s" "$d"; fi
  done < "$lf"
done < "$ROOT6/build/$NAME.newpkgs"
# dpkg 元数据片段
awk 'BEGIN{RS="";ORS="\n\n"} {print}' "$SNAP/var/lib/dpkg/status" > /tmp/dstatus.para
: > "$OUT/var/lib/dpkg/status"
while read -r p; do
  [ -z "$p" ] && continue
  awk -v P="$p" 'BEGIN{RS="";ORS="\n\n"} $0 ~ "^Package: "P"\\n"{print}' /tmp/dstatus.para >> "$OUT/var/lib/dpkg/status"
  cp -a "$SNAP"/var/lib/dpkg/info/$p.* "$OUT/var/lib/dpkg/info/" 2>/dev/null || true
done < "$ROOT6/build/$NAME.newpkgs"
echo "[+] docker 层文件 $(find "$OUT" -type f|wc -l), 体积 $(du -sh "$OUT"|cut -f1)"
