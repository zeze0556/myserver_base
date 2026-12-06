#!/bin/bash
# 对已完成 apt 的 docker snap 重新提取, 修复 usrmerge /lib->usr/lib 符号链接冲突。
# 规则: /lib/* /bin/* /sbin/* 重映射到 /usr/...; 顶层合并符号链接本身跳过(归 base)。
set -euo pipefail
ROOT6=/data/mynas_build/layer6
SNAP=$ROOT6/build/snap-06-docker
OUT=$ROOT6/layers-src/06-docker
NAME=06-docker
rm -rf "$OUT"; mkdir -p "$OUT/var/lib/dpkg/info"

remap(){  # /lib/x -> /usr/lib/x ; 顶层 /lib|/bin|/sbin 输出空(跳过标记 SKIP)
  case "$1" in
    /lib|/bin|/sbin) echo "SKIP";;
    /lib/*|/bin/*|/sbin/*) echo "/usr$1";;
    *) echo "$1";;
  esac
}

while read -r p; do
  [ -z "$p" ] && continue
  # multiarch: $p.list 或 $p:amd64.list 架构回退
  lf="$SNAP/var/lib/dpkg/info/$p.list"; [ -f "$lf" ] || lf=$(ls "$SNAP/var/lib/dpkg/info/$p":*.list 2>/dev/null | head -1)
  [ -f "$lf" ] || { echo "  [warn] no .list skip $p"; continue; }
  while IFS= read -r f; do
    src="$SNAP$f"
    [ -e "$src" ] || [ -L "$src" ] || continue
    real=$(remap "$f")
    [ "$real" = "SKIP" ] && continue
    dst="$OUT$real"
    if [ -d "$src" ] && [ ! -L "$src" ]; then
      mkdir -p "$dst"
    else
      mkdir -p "$(dirname "$dst")"
      ln -f "$src" "$dst" 2>/dev/null || cp -a "$src" "$dst"
    fi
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
