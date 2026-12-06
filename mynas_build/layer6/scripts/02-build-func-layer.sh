#!/bin/bash
# 通用功能层构建: base 硬链接快照 -> apt install -> dpkg 差集提取
# 用法: 02-build-func-layer.sh <层名如04-x-org> <apt包...>
set -euo pipefail
ROOT6=/data/mynas_build/layer6
BASE=$ROOT6/build/base.chroot
NAME="${1:?layer name}"; shift
APTPKGS="$*"
SNAP=$ROOT6/build/snap-$NAME
OUT=$ROOT6/layers-src/$NAME
LOG=$ROOT6/logs/02-$NAME.log
export DEBIAN_FRONTEND=noninteractive

echo "[*] $NAME: 硬链接快照 base -> snap"
rm -rf "$SNAP"; cp -al "$BASE" "$SNAP"

mountpoint -q "$SNAP/proc" || mount --bind /proc "$SNAP/proc"
mountpoint -q "$SNAP/sys"  || mount --bind /sys  "$SNAP/sys"
mountpoint -q "$SNAP/dev"  || mount --bind /dev  "$SNAP/dev"
mountpoint -q "$SNAP/dev/pts" || mount --bind /dev/pts "$SNAP/dev/pts"
cleanup(){ umount -l "$SNAP/dev/pts" "$SNAP/dev" "$SNAP/sys" "$SNAP/proc" 2>/dev/null||true; }
trap cleanup EXIT

# 安装前包清单
chroot "$SNAP" dpkg-query -W -f='${Package}\n' | sort > /tmp/before.txt
echo "[*] $NAME: apt install $APTPKGS"
# mynas-initramfs-noop: 容器内 chroot 无设备, update-initramfs 会 do_wait 挂起; 层构建不需要 initrd(由20脚本专建)
		chroot "$SNAP" bash -c 'printf "#!/bin/sh\\nexit 0\\n" > /usr/sbin/update-initramfs; chmod +x /usr/sbin/update-initramfs' 2>/dev/null || true
	chroot "$SNAP" apt-get update >>"$LOG" 2>&1
chroot "$SNAP" apt-get install -y --no-install-recommends $APTPKGS >>"$LOG" 2>&1
# 安装后包清单 + 差集
chroot "$SNAP" dpkg-query -W -f='${Package}\n' | sort > /tmp/after.txt
comm -13 /tmp/before.txt /tmp/after.txt > "$ROOT6/build/$NAME.newpkgs"
echo "[*] $NAME 新增包 $(wc -l <$ROOT6/build/$NAME.newpkgs) 个:"
cat "$ROOT6/build/$NAME.newpkgs"

echo "[*] 提取差集文件到 $OUT"
rm -rf "$OUT"; mkdir -p "$OUT/var/lib/dpkg/info"
# 按新增包的 .list 提取实体文件(硬链接, 省空间)
while read -r p; do
  [ -z "$p" ] && continue
  # multiarch: dpkg info 可能是 $p.list 或 $p:amd64.list, 需架构回退
  listf="$SNAP/var/lib/dpkg/info/$p.list"
  [ -f "$listf" ] || listf=$(ls "$SNAP/var/lib/dpkg/info/$p":*.list 2>/dev/null | head -1)
  [ -f "$listf" ] || { echo "  [warn] 无 .list 跳过 $p"; continue; }
  while IFS= read -r f; do
    src="$SNAP$f"
    [ -e "$src" ] || [ -L "$src" ] || continue
    # usrmerge 防护: 顶层 /lib|/bin|/sbin 是符号链接(归base), 功能层跳过; 子路径重映射到 /usr
    case "$f" in
      /lib|/bin|/sbin) continue ;;
      /lib/*|/bin/*|/sbin/*) realf="/usr$f" ;;
      *) realf="$f" ;;
    esac
    dst="$OUT$realf"
    if [ -d "$src" ] && [ ! -L "$src" ]; then
      mkdir -p "$dst"                       # 目录只建空壳, 绝不 cp -a 递归
    else
      mkdir -p "$(dirname "$dst")"
      ln -f "$src" "$dst" 2>/dev/null || cp -a "$src" "$dst"   # 仅文件/软链
    fi
  done < "$listf"
done < "$ROOT6/build/$NAME.newpkgs"

# dpkg 元数据片段: status 段落 + info 控制文件
awk 'BEGIN{RS="";ORS="\n\n"} {print}' "$SNAP/var/lib/dpkg/status" > /tmp/snap-status.para
: > "$OUT/var/lib/dpkg/status"
while read -r p; do
  [ -z "$p" ] && continue
  awk -v P="$p" 'BEGIN{RS="";ORS="\n\n"} $0 ~ "^Package: "P"\\n"{print}' /tmp/snap-status.para >> "$OUT/var/lib/dpkg/status"
  for cf in "$SNAP/var/lib/dpkg/info/$p."*; do
    [ -e "$cf" ] || continue
    bn=$(basename "$cf"); dst="$OUT/var/lib/dpkg/info/$bn"
    mkdir -p "$(dirname "$dst")"; cp -a "$cf" "$dst"
  done
done < "$ROOT6/build/$NAME.newpkgs"
echo "[+] $NAME 层文件数: $(find "$OUT" -type f | wc -l), 体积: $(du -sh "$OUT"|cut -f1)"
