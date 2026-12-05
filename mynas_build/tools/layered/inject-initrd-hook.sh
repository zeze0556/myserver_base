#!/bin/bash
# =============================================================================
# inject-initrd-hook.sh — 向 Debian 多段 initrd 安全注入一个 live-bottom hook
#
# 为什么需要它(实证踩坑):
#   Debian initrd 是「未压缩 microcode cpio 段 + 压缩主 cpio 段」的多段拼接。
#   - 整体 `cpio -idm` 再重打包: 丢失多段结构 -> 内核 "VFS: Unable to mount root fs" panic。
#   - `unmkinitramfs` 解包能识别多段, 但会破坏 busybox 等硬链接(265 个名字各存一份),
#     重打包后 initrd 从 69M 膨胀到 113M。
#   - 直接在文件尾 `cat 追加 cpio 段`: 主段是 zstd 压缩流, 追加的裸 cpio 不会被内核
#     当作额外段解包, hook 静默不执行。
#
# 正确做法(本脚本): 只解包-注入-重压缩【主段】, microcode 段字节不动。
#   1. 定位第一个 TRAILER!!! 后的 512 对齐边界 = 主段起点
#   2. 主段按 magic 识别压缩格式(zstd/gzip/xz/lz4/bzip2)并解压为 cpio
#   3. cpio -idm 解包(单段内硬链接完整保留)
#   4. 注入 hook 到 scripts/live-bottom/ + 写 ORDER
#   5. cpio newc 重打(保留硬链接) + 同格式压缩
#   6. microcode 段 + 新主段 拼接, 校验 microcode 字节零修改
#
# 用法: inject-initrd-hook.sh <输入initrd> <hook脚本> <输出initrd> [hook安装名] [目标目录名]
#   目标目录名默认 live-bottom; 传 live-premount 可注入更早阶段的钩子(如 GPU 检测)
# =============================================================================
set -euo pipefail

SRC="${1:?输入 initrd}"
HOOK="${2:?待注入的 hook 脚本}"
DST="${3:?输出 initrd}"
HOOKNAME="${4:-zz-dpkg-merge}"
TARGETDIR="${5:-live-bottom}"

[ -f "$SRC" ]  || { echo "源 initrd 不存在: $SRC" >&2; exit 1; }
[ -f "$HOOK" ] || { echo "hook 不存在: $HOOK" >&2; exit 1; }
command -v cpio >/dev/null || { echo "缺 cpio" >&2; exit 1; }

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

# ---- 1. 探测段边界与主段压缩格式(用 python3 读 magic, 比手工偏移可靠) ----
read -r BOUND COMP < <(python3 - "$SRC" <<'PYEOF'
import sys, math
data=open(sys.argv[1],'rb').read()
t=data.find(b'TRAILER!!!')
if t<0:
    sys.exit("未找到 cpio TRAILER, 非标准 newc initrd")
# TRAILER 头 110 字节 + 名 "TRAILER!!!\0" 11 字节, 名按 4 对齐, 段按 512 对齐
end=t+110+11
end+=(4-(end%4))%4
bound=math.ceil(end/512)*512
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
echo "[inject] 段边界=$BOUND 主段压缩=$COMP"

# ---- 2. 切分: microcode 段(不动) + 压缩主段 ----
head -c "$BOUND" "$SRC" > "$W/01-microcode.cpio"
tail -c +$((BOUND+1)) "$SRC" > "$W/02-main.comp"
# 切分可逆性校验
cat "$W/01-microcode.cpio" "$W/02-main.comp" | cmp - "$SRC" \
  || { echo "切分不可逆, 中止" >&2; exit 1; }

# ---- 3. 解压主段 -> cpio ----
case "$COMP" in
  zstd)  zstd -d -q -f "$W/02-main.comp" -o "$W/main.cpio" ;;
  gzip)  gzip -dc "$W/02-main.comp" > "$W/main.cpio" ;;
  xz)    xz -dc "$W/02-main.comp" > "$W/main.cpio" ;;
  lz4)   lz4 -dc "$W/02-main.comp" > "$W/main.cpio" ;;
  bzip2) bzip2 -dc "$W/02-main.comp" > "$W/main.cpio" ;;
  none)  cp "$W/02-main.comp" "$W/main.cpio" ;;
esac

# ---- 4. 解包主 cpio(单段, 硬链接保留) ----
mkdir "$W/root"
( cd "$W/root" && cpio -idm --quiet < "$W/main.cpio" )

# ---- 5. 注入 hook + ORDER ----
LB="$W/root/scripts/$TARGETDIR"
mkdir -p "$LB"
cp -a "$HOOK" "$LB/$HOOKNAME"
chmod 0755 "$LB/$HOOKNAME"
# 幂等: 已含同名 hook 则不重复追加 ORDER
if ! grep -q "$HOOKNAME" "$LB/ORDER" 2>/dev/null; then
    if [ -f "$LB/ORDER" ]; then
        sed -i "1i /scripts/$TARGETDIR/$HOOKNAME \"\$@\"" "$LB/ORDER"
    else
        printf '%s\n' "/scripts/$TARGETDIR/$HOOKNAME \"\$@\"" \
                       '[ -e /conf/param.conf ] && . /conf/param.conf' > "$LB/ORDER"
    fi
fi

# ---- 6. 重打 cpio(保留硬链接) + 同格式压缩 ----
( cd "$W/root" && find . -print0 | cpio --null -o -H newc --quiet --reproducible > "$W/main-new.cpio" )
case "$COMP" in
  zstd)  zstd -q -6 -f "$W/main-new.cpio" -o "$W/main-new.comp" ;;
  gzip)  gzip -9 -c "$W/main-new.cpio" > "$W/main-new.comp" ;;
  xz)    xz -C crc32 -c "$W/main-new.cpio" > "$W/main-new.comp" ;;
  lz4)   lz4 -c "$W/main-new.cpio" > "$W/main-new.comp" ;;
  bzip2) bzip2 -c "$W/main-new.cpio" > "$W/main-new.comp" ;;
  none)  cp "$W/main-new.cpio" "$W/main-new.comp" ;;
esac

# ---- 7. 拼接 + 校验 ----
cat "$W/01-microcode.cpio" "$W/main-new.comp" > "$DST"
# microcode 段必须与源完全一致(零破坏保证)
head -c "$BOUND" "$DST" | cmp - "$W/01-microcode.cpio" \
  || { echo "microcode 段被修改, 中止" >&2; exit 1; }
# 回读校验: hook 能被 unmkinitramfs 解出
V="$(mktemp -d)"; ( cd "$V" && unmkinitramfs "$DST" . 2>/dev/null )
[ -f "$V/scripts/$TARGETDIR/$HOOKNAME" ] && [ -f "$V/init" ] \
  || { echo "回读校验失败: $TARGETDIR/$HOOKNAME 或 /init 缺失" >&2; rm -rf "$V"; exit 1; }
rm -rf "$V"
echo "[inject] 完成: $DST ($(du -h "$DST" | cut -f1)), hook=$TARGETDIR/$HOOKNAME, 压缩=$COMP, microcode 零修改"
