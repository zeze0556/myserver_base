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
#   1. 探测段边界: 解析首个未压缩 cpio 段到 TRAILER 真实结束, 向后探测压缩流(带解压验证)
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
import sys, subprocess, zlib

data = open(sys.argv[1], 'rb').read()

t = data.find(b'TRAILER!!!')
if t < 0:
    sys.exit("未找到 cpio TRAILER, 非标准 newc initrd")

# TRAILER 条目结束: t 是 "TRAILER!!!" 名字起点(条目头在 t-110), 名字含 NUL 共 11 字节, 再 4 对齐
end = t + len(b'TRAILER!!!') + 1
end += (4 - (end % 4)) % 4

MAGICS = [(b'\x28\xb5\x2f\xfd', 'zstd'), (b'\x1f\x8b', 'gzip'),
          (b'\xfd7zXZ\x00', 'xz'), (b'\x02\x21\x4c\x18', 'lz4'),
          (b'\x04\x22\x4d\x18', 'lz4'), (b'BZh', 'bzip2')]
NEWC = (b'070701', b'070702')


def verify(p, comp):
    """解压验证: 输出必须以 newc magic 开头(部分输出也算, 压缩流可能大于探测窗口)。"""
    buf = data[p:p + (1 << 20)]  # 探测窗口 1MB
    if not buf:
        return False
    try:
        if comp == 'zstd':
            r = subprocess.run(['zstd', '-d', '-q', '-c'], input=buf,
                               capture_output=True, timeout=30)
            return r.stdout[:6] in NEWC
        if comp == 'gzip':
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            return d.decompress(buf)[:6] in NEWC
        if comp == 'xz':
            r = subprocess.run(['xz', '-dc', '-q'], input=buf,
                               capture_output=True, timeout=30)
            return r.stdout[:6] in NEWC
        if comp == 'lz4':
            r = subprocess.run(['lz4', '-dc', '-q'], input=buf,
                               capture_output=True, timeout=30)
            return r.stdout[:6] in NEWC
        if comp == 'bzip2':
            r = subprocess.run(['bzip2', '-dc', '-q'], input=buf,
                               capture_output=True, timeout=30)
            return r.stdout[:6] in NEWC
    except Exception:
        return False
    return False


# 收集段结束后的压缩流候选(find 批量, C 实现快; 压缩流内部随机字节也可能命中 magic, 交给 verify 过滤)
cands = []
for m, n in MAGICS:
    pos = end
    while True:
        i = data.find(m, pos)
        if i < 0:
            break
        cands.append((i, n))
        pos = i + 1

# 512 对齐优先, 再按偏移升序(首个通过验证者即主段)
cands.sort(key=lambda x: (0 if x[0] % 512 == 0 else 1, x[0]))

for p, n in cands:
    if verify(p, n):
        print(p, n)
        sys.exit(0)

# 无压缩流: 回退未压缩单段(COMPRESS=none), 段结束后的 070701 即主段
p = data.find(b'070701', end)
if p >= 0 and p % 4 == 0:
    print(p, 'none')
    sys.exit(0)

sys.exit(f"TRAILER 段结束(end={end}, 0x{end:x})后未找到可验证主段: "
         f"共 {len(cands)} 个压缩候选全部解压验证失败")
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
