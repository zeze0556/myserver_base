#!/bin/bash
# =============================================================================
# 20-inject-initrd.sh — 6 层 ISO 综合 initrd 注入(段解析完全复用已验证 inject 脚本)
# 一次解包主段, 注入:
#   live-premount/zz-layer-detect (+ORDER 后 source param.conf)
#   live-bottom/zz-dpkg-merge + zz-depmod-layers
#   9990-overlay.sh 的 MYNAS_LAYERS 优先分支 patch
# 硬约束: microcode 段字节不动; 只重建压缩主段; 保留 busybox 硬链接。
# 用法: 20-inject-initrd.sh <源initrd> <输出initrd>
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
HOOKDIR=$ROOT6/initrd-hooks
DPKG_MERGE=/data/mynas_build/tools/layered/dpkg-merge-hook.sh
SRC="${1:?源initrd}"; DST="${2:?输出initrd}"
command -v cpio zstd >/dev/null || { echo "缺 cpio/zstd"; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

# ---- 1. 段边界 + 主段压缩格式(与 inject-initrd-hook.sh 完全一致的 ceil 算法) ----
read -r BOUND COMP < <(python3 - "$SRC" <<'PYEOF'
import sys, math
data=open(sys.argv[1],'rb').read()
t=data.find(b'TRAILER!!!')
if t<0: sys.exit("未找到 cpio TRAILER, 非标准 newc initrd")
end=t+110+11                      # cpio 头 110 + 名 "TRAILER!!!\0" 11
end+=(4-(end%4))%4               # 名按 4 对齐
bound=math.ceil(end/512)*512     # 段按 512 对齐
magic_map=[(b'\x28\xb5\x2f\xfd','zstd'),(b'\x1f\x8b','gzip'),(b'\xfd7zXZ\x00','xz'),
           (b'\x02\x21\x4c\x18','lz4'),(b'BZh','bzip2'),
           (b'\x04\x22\x4d\x18','lz4'),(b'070701','none')]
comp=None
for m,n in magic_map:
    if data[bound:bound+len(m)]==m: comp=n; break
if comp is None:
    sys.exit(f"主段偏移 {bound} 处 magic 无法识别: {data[bound:bound+8].hex()}")
print(bound, comp)
PYEOF
)
echo "[*] 段边界=$BOUND 主段压缩=$COMP"

# ---- 2. 切分 + 可逆性校验(关键安全门) ----
head -c "$BOUND" "$SRC" > "$W/01-microcode.cpio"
tail -c +$((BOUND+1)) "$SRC" > "$W/02-main.comp"
cat "$W/01-microcode.cpio" "$W/02-main.comp" | cmp - "$SRC" || { echo "切分不可逆, 中止" >&2; exit 1; }
case "$COMP" in
  zstd) zstd -d -q -f "$W/02-main.comp" -o "$W/main.cpio";;
  gzip) gzip -dc "$W/02-main.comp" > "$W/main.cpio";;
  xz) xz -dc "$W/02-main.comp" > "$W/main.cpio";;
  none) cp "$W/02-main.comp" "$W/main.cpio";;
  *) echo "不支持压缩 $COMP"; exit 1;;
esac

# ---- 3. 解包主 cpio(单段, 硬链接保留) ----
mkdir "$W/root"; ( cd "$W/root" && cpio -idm --quiet < "$W/main.cpio" )

# ---- 4. 注入 hook + ORDER ----
install_hook(){  # install_hook <源> <名> <阶段>
  local src="$1"
  local name="$2"
  local stg="$3"
  local d="$W/root/scripts/$stg"
  mkdir -p "$d"; cp -a "$src" "$d/$name"; chmod 0755 "$d/$name"
  if ! grep -q "$name" "$d/ORDER" 2>/dev/null; then
    if [ -f "$d/ORDER" ]; then sed -i "1i /scripts/$stg/$name \"\$@\"" "$d/ORDER"
    else printf '%s\n' "/scripts/$stg/$name \"\$@\"" > "$d/ORDER"; fi
  fi
  echo "  [+] $stg/$name"
}
echo "[*] 注入 hooks"
install_hook "$HOOKDIR/zz-layer-detect" zz-layer-detect live-premount
PM="$W/root/scripts/live-premount/ORDER"
grep -q 'conf/param.conf' "$PM" || echo '[ -e /conf/param.conf ] && . /conf/param.conf' >> "$PM"
# 顺序关键: install_hook 用 sed 1i 把新 hook 顶到 ORDER 首行, 故先装 depmod
# 再装 dpkg-merge, 最终 ORDER = dpkg-merge(先) -> depmod(后)。
# dpkg-merge 执行时 /root 已是 overlay union 根(可写 /root/var/lib/dpkg),
# 紧随其后的 depmod 才能看到 /root/lib/modules(否则报"不存在, 跳过")。
install_hook "$HOOKDIR/zz-depmod-layers" zz-depmod-layers live-bottom
install_hook "$DPKG_MERGE" zz-dpkg-merge live-bottom

# ---- 5. overlay MYNAS_LAYERS patch ----
OV="$W/root/usr/lib/live/boot/9990-overlay.sh"
[ -f "$OV" ] || { echo "initrd 内无 9990-overlay.sh"; exit 1; }
python3 "$HOOKDIR/apply-overlay-patch.py" "$OV"
bash -n "$OV"

# ---- 6. 重打 cpio(保留硬链接) + 同格式压缩 ----
( cd "$W/root" && find . -print0 | cpio --null -o -H newc --quiet --reproducible > "$W/main-new.cpio" )
case "$COMP" in
  zstd) zstd -q -19 -f "$W/main-new.cpio" -o "$W/main-new.comp";;
  gzip) gzip -9 -c "$W/main-new.cpio" > "$W/main-new.comp";;
  xz) xz -C crc32 -c "$W/main-new.cpio" > "$W/main-new.comp";;
  none) cp "$W/main-new.cpio" "$W/main-new.comp";;
esac
cat "$W/01-microcode.cpio" "$W/main-new.comp" > "$DST"
head -c "$BOUND" "$DST" | cmp - "$W/01-microcode.cpio" && echo "[✓] microcode 段零修改"
echo "[+] 输出 $DST ($(du -h "$DST"|cut -f1))"
