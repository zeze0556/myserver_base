#!/bin/bash
# =============================================================================
# 06-reextract-layers.sh — 复用现有 snap 仅重提取(应用 multiarch + usrmerge 修复)
# 跳过耗时 apt; 适用于 snap/newpkgs 仍完整的功能层。
# 用法: 06-reextract-layers.sh <层名> [层名...]
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
for NAME in "$@"; do
  SNAP=$ROOT6/build/snap-$NAME
  NEWP=$ROOT6/build/$NAME.newpkgs
  OUT=$ROOT6/layers-src/$NAME
  [ -d "$SNAP" ] || { echo "E: snap 缺失 $NAME"; exit 1; }
  [ -f "$NEWP" ] || { echo "E: newpkgs 缺失 $NAME"; exit 1; }
  echo "===== 重提取 $NAME (newpkgs $(wc -l <"$NEWP") 包) ====="
  rm -rf "$OUT"; mkdir -p "$OUT/var/lib/dpkg/info"

  while read -r p; do
    [ -z "$p" ] && continue
    # multiarch 回退: $p.list 或 $p:amd64.list
    listf="$SNAP/var/lib/dpkg/info/$p.list"
    [ -f "$listf" ] || listf=$(ls "$SNAP/var/lib/dpkg/info/$p":*.list 2>/dev/null | head -1)
    if [ ! -f "$listf" ]; then echo "  [warn] 无 .list 跳过 $p"; continue; fi
    while IFS= read -r f; do
      src="$SNAP$f"
      [ -e "$src" ] || [ -L "$src" ] || continue
      # usrmerge: 顶层合并符号链接归 base 跳过; 子路径重映射 /usr
      case "$f" in
        /lib|/bin|/sbin) continue ;;
        /lib/*|/bin/*|/sbin/*) realf="/usr$f" ;;
        *) realf="$f" ;;
      esac
      dst="$OUT$realf"
      if [ -d "$src" ] && [ ! -L "$src" ]; then
        mkdir -p "$dst"
      else
        mkdir -p "$(dirname "$dst")"
        ln -f "$src" "$dst" 2>/dev/null || cp -a "$src" "$dst"
      fi
    done < "$listf"
  done < "$NEWP"

  # dpkg 元数据: status 段落 + info 控制文件(glob 含架构后缀)
  awk 'BEGIN{RS="";ORS="\n\n"} {print}' "$SNAP/var/lib/dpkg/status" > /tmp/dstatus.para
  : > "$OUT/var/lib/dpkg/status"
  while read -r p; do
    [ -z "$p" ] && continue
    awk -v P="$p" 'BEGIN{RS="";ORS="\n\n"} $0 ~ "^Package: "P"\\n"{print}' /tmp/dstatus.para >> "$OUT/var/lib/dpkg/status"
    cp -a "$SNAP"/var/lib/dpkg/info/$p.* "$OUT/var/lib/dpkg/info/" 2>/dev/null || true
  done < "$NEWP"
  rm -f /tmp/dstatus.para
  echo "  [+] $NAME: $(find "$OUT" -type f|wc -l) 文件, $(du -sh "$OUT"|cut -f1)"
done
