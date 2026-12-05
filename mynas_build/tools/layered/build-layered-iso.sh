#!/bin/bash
# =============================================================================
# build-layered-iso.sh — mynas 分层 live ISO 生产化构建器
#
# 机制(均经 QEMU OVMF32 端到端实证):
#   1. 多个 squashfs 按数字前缀排序, live-boot overlay 自动叠加为 lowerdir
#   2. /live/filesystem.<module>.module 定义 module= 模式选择的 squashfs 集合
#      full=全部层, base=仅基础层; 默认菜单项不指定 module, 由 GPU 检测 hook 自动决策
#   3. initramfs 双 hook(均只重建 zstd 主段, microcode 段字节不动):
#      - live-premount/zz-gpu-detect: 扫 /sys/bus/pci 找 NVIDIA(10de) 显卡, 动态改写 MODULE
#      - live-bottom/zz-dpkg-merge:   switch_root 前合并各层 dpkg 元数据
#   4. 默认 toram: 介质复制进内存后可拔 U 盘; 设备有特殊要求可在菜单删 toram
#   5. 官方 efi-image 生成 bootia32.efi, 与 bootx64 共存实现双架构 32/64 位 UEFI
#   6. xorriso 单 FAT efi.img 双 El Torito(BIOS isolinux + UEFI) 混合 ISO
#
# 输入: 已完成 `lb build` 的 binary/ 目录 + 分层 rootfs 定义目录
# 输出: 分层混合 ISO + sha256
# =============================================================================
set -euo pipefail

# 工具集自包含: helper 脚本默认取本文件同目录, 可用环境变量覆盖
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- 可配置参数(环境变量覆盖) ----
BINARY_DIR="${BINARY_DIR:-/data/mynas_build/binary}"
LAYERS_SRC="${LAYERS_SRC:-/data/mynas_build/layer-poc/layers-src}"   # 每层一个子目录: 01-core/ 02-x/
OUT_DIR="${OUT_DIR:-/data/mynas_build/layer-poc/dist}"
KERNEL_VER="${KERNEL_VER:-6.18.66-rix}"
VOLID="${VOLID:-DEBIAN_LIVE}"
IMAGE_NAME="${IMAGE_NAME:-mynas-layered}"
SQUASH_COMP="${SQUASH_COMP:-xz}"
HOOK_SRC="${HOOK_SRC:-$SCRIPT_DIR/dpkg-merge-hook.sh}"
GPU_HOOK_SRC="${GPU_HOOK_SRC:-$SCRIPT_DIR/gpu-detect-hook.sh}"
DUAL_EFI_HELPER="${DUAL_EFI_HELPER:-$SCRIPT_DIR/build-dual-efi-img.sh}"
ISOHDPFX="${ISOHDPFX:-/usr/lib/ISOLINUX/isohdpfx.bin}"
OVMF32_CODE="${OVMF32_CODE:-/usr/share/OVMF/OVMF32_CODE_4M.fd}"

STAGE="$OUT_DIR/stage"
log(){ echo "[layered-iso] $*"; }
die(){ echo "[layered-iso][ERROR] $*" >&2; exit 1; }

[ -d "$BINARY_DIR" ] || die "binary 目录不存在: $BINARY_DIR"
[ -f "$HOOK_SRC" ]  || die "dpkg merge hook 不存在: $HOOK_SRC"
command -v mksquashfs >/dev/null || die "缺少 mksquashfs (squashfs-tools)"
command -v xorriso >/dev/null     || die "缺少 xorriso"
command -v mkfs.msdos >/dev/null   || die "缺少 mkfs.msdos (dosfstools)"

# ---- Phase 0: 准备 staging(硬链接复制, 省空间; 改文件前断开) ----
log "Phase 0: 准备 staging(硬链接)"
rm -rf "$STAGE"; mkdir -p "$OUT_DIR"
cp -al "$BINARY_DIR" "$STAGE"

# ---- Phase 1: 构建分层 squashfs + .module ----
log "Phase 1: 构建分层 squashfs"
mkdir -p "$STAGE/live"
rm -f "$STAGE/live/filesystem.squashfs" "$STAGE/live/filesystem.packages"*
LAYER_NAMES=()
for layer_dir in "$LAYERS_SRC"/*/; do
    name="$(basename "$layer_dir")"                 # 01-core, 02-x ...
    sq="${name}.squashfs"
    log "  mksquashfs $name -> $sq"
    mksquashfs "$layer_dir" "$STAGE/live/$sq" -noappend -comp "$SQUASH_COMP" \
        -no-progress -root-owned >/dev/null
    LAYER_NAMES+=("$sq")
done
[ ${#LAYER_NAMES[@]} -gt 0 ] || die "LAYERS_SRC 无任何层目录: $LAYERS_SRC"
# full = 全部层; base = 仅首个(基础)层。命名与 gpu-detect-hook 的 GPU_*_MODULE 对齐:
# 未检出 NVIDIA -> base, 检出 -> full。其余场景模式可在此追加更多 .module。
printf '%s\n' "${LAYER_NAMES[*]}" > "$STAGE/live/filesystem.full.module"
printf '%s\n' "${LAYER_NAMES[0]}"  > "$STAGE/live/filesystem.base.module"
# 向后兼容: 旧文档/菜单可能引用 core, 建立 core=base 同内容别名
printf '%s\n' "${LAYER_NAMES[0]}"  > "$STAGE/live/filesystem.core.module"
log "  层顺序: ${LAYER_NAMES[*]}"
log "  模块: full=全部层, base=基础层($(basename ${LAYER_NAMES[0]}))"

# ---- Phase 2: initramfs 注入 dpkg-merge live-bottom hook ----
# 必须用 inject-initrd-hook.sh(只重建压缩主段, 保留 microcode 段与硬链接)。
# 切勿用 unmkinitramfs 整体解包重打: 会破坏 busybox 硬链接使 initrd 69M->113M;
# 也切勿裸 cpio 重打(丢多段结构致 panic)或文件尾 cat 追加(hook 不执行)。详见该脚本头注释。
log "Phase 2: 注入 initramfs 双 hook(zstd 主段重建, microcode 零修改)"
INITRD="$(ls "$STAGE"/live/initrd.img-* | head -1)"
INJECT_HELPER="${INJECT_HELPER:-$SCRIPT_DIR/inject-initrd-hook.sh}"
[ -x "$INJECT_HELPER" ] || die "initrd 注入脚本缺失或不可执行: $INJECT_HELPER"
[ -f "$GPU_HOOK_SRC" ] || die "GPU 检测 hook 不存在: $GPU_HOOK_SRC"
# 链式注入: 每注入一个 hook 重建一次压缩主段, microcode 段始终字节不动。
# 顺序无关紧要(premount/bottom 是不同 ORDER), 先 GPU 检测(live-premount)再 dpkg 合并(live-bottom)。
TMP_INITRD1="$OUT_DIR/.initrd-hook1.img"
NEW_INITRD="$OUT_DIR/initrd-layered.img"
"$INJECT_HELPER" "$INITRD"      "$GPU_HOOK_SRC" "$TMP_INITRD1" zz-gpu-detect live-premount
"$INJECT_HELPER" "$TMP_INITRD1" "$HOOK_SRC"     "$NEW_INITRD"  zz-dpkg-merge live-bottom
rm -f "$TMP_INITRD1"
cp -a "$NEW_INITRD" "$STAGE/live/initrd.img"
ln -f "$NEW_INITRD" "$STAGE/live/initrd.img-$KERNEL_VER"

# ---- Phase 3: GRUB/isolinux 双模式菜单 ----
log "Phase 3: 注入 GRUB/isolinux 双模式菜单"
# 断开 grub.cfg 硬链接
[ "$(stat -c %h "$STAGE/boot/grub/grub.cfg")" -gt 1 ] && { rm -f "$STAGE/boot/grub/grub.cfg"; cp -a "$BINARY_DIR/boot/grub/grub.cfg" "$STAGE/boot/grub/grub.cfg"; }
python3 - "$STAGE/boot/grub/grub.cfg" "$KERNEL_VER" <<'PYEOF'
import sys
p,kver=sys.argv[1],sys.argv[2]
s=open(p).read()
anchor='source /boot/grub/config.cfg\n'
# 默认 toram: 介质复制进内存后可拔 U 盘; 设备有特殊要求可删除 toram。
# auto 项不显式给 module=, 由 live-premount 的 gpu-detect hook 按显卡自动选 base/full。
# 显式 module= 项覆盖自动检测, 供硬件定制/排障。
block=f'''source /boot/grub/config.cfg

menuentry "mynas - auto detect GPU (default)" --hotkey=a {{
\tlinux\t/live/vmlinuz-{kver} boot=live components toram console=ttyS0,115200 pci=noaer pcie_aspm=off findiso=${{iso_path}}
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas - FULL (all layers, NVIDIA)" --hotkey=f {{
\tlinux\t/live/vmlinuz-{kver} boot=live components toram module=full console=ttyS0,115200 pci=noaer pcie_aspm=off findiso=${{iso_path}}
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas - BASE only (no GPU layer)" --hotkey=b {{
\tlinux\t/live/vmlinuz-{kver} boot=live components toram module=base console=ttyS0,115200 pci=noaer pcie_aspm=off findiso=${{iso_path}}
\tinitrd\t/live/initrd.img-{kver}
}}
'''
assert anchor in s, "grub.cfg 锚点 source config.cfg 未找到"
open(p,"w").write(s.replace(anchor,block,1))
PYEOF
# grub 超时(自动化/可重复)
python3 - "$STAGE/boot/grub/config.cfg" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
s=s.replace("set default=0","set default=0\nset timeout=5\nset timeout_style=menu",1) if "set timeout=" not in s else s
open(p,"w").write(s)
PYEOF
# isolinux 双 label
[ "$(stat -c %h "$STAGE/isolinux/live.cfg")" -gt 1 ] && { rm -f "$STAGE/isolinux/live.cfg"; cp -a "$BINARY_DIR/isolinux/live.cfg" "$STAGE/isolinux/live.cfg"; }
python3 - "$STAGE/isolinux/live.cfg" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
# 默认 toram; auto 不显式 module=, 交给 gpu-detect hook; full/base 显式覆盖。
ins=("label layered-auto\n menu label ^mynas auto detect GPU (default)\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components toram pci=noaer pcie_aspm=off\n\n"
     "label layered-full\n menu label mynas ^FULL (all layers, NVIDIA)\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components toram module=full pci=noaer pcie_aspm=off\n\n"
     "label layered-base\n menu label mynas ^BASE (no GPU layer)\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components toram module=base pci=noaer pcie_aspm=off\n\n")
open(p,"w").write(ins+s)
PYEOF
# 字体兼容(部分 grub 主题默认查 fonts/unicode.pf2)
mkdir -p "$STAGE/boot/grub/fonts"
[ -f "$STAGE/boot/grub/unicode.pf2" ] && cp -a "$STAGE/boot/grub/unicode.pf2" "$STAGE/boot/grub/fonts/unicode.pf2"

# ---- Phase 4: ia32 EFI + 双架构 El Torito efi.img ----
log "Phase 4: 构建 ia32 EFI 与双架构 efi.img"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(date +%s)}"
EFI_TMP="$(mktemp -d)"
PATH="$PATH:/usr/lib/live/build" /usr/lib/live/build/efi-image "$EFI_TMP/ia32" i386-efi ia32 debian-live/i386
mkdir -p "$STAGE/EFI/boot"
mcopy -n -i "$EFI_TMP/ia32/efi.img" ::EFI/boot/bootia32.efi "$STAGE/EFI/boot/bootia32.efi"
cp -a "$EFI_TMP/ia32/boot/grub/i386-efi" "$STAGE/boot/grub/i386-efi"
# 提取原 efi.img 的 minimal grub.cfg 供双架构 FAT 复用
MINCFG="$EFI_TMP/minimal-grub.cfg"
mcopy -n -i "$BINARY_DIR/boot/grub/efi.img" ::boot/grub/grub.cfg "$MINCFG"
# 断开两个 efi.img 硬链接并重建为双架构 FAT
for img in "$STAGE/boot/grub/efi.img" "$STAGE/efi.img"; do
    [ "$(stat -c %h "$img")" -gt 1 ] && rm -f "$img"
    "$DUAL_EFI_HELPER" "$img" "$STAGE/EFI/boot/bootx64.efi" "$STAGE/EFI/boot/grubx64.efi" \
        "$STAGE/EFI/boot/bootia32.efi" "$MINCFG" 8192 >/dev/null
done
rm -rf "$EFI_TMP"

# ---- Phase 5: xorriso 混合 ISO + sha256 ----
log "Phase 5: xorriso 打包混合 ISO"
rm -f "$STAGE/isolinux/boot.cat"
ISO="$OUT_DIR/$IMAGE_NAME.iso"
rm -f "$ISO"
xorriso -as mkisofs -R -r -J -joliet-long -l -iso-level 3 \
  -isohybrid-mbr "$ISOHDPFX" -partition_offset 16 \
  -A "$IMAGE_NAME" -V "$VOLID" \
  -b isolinux/isolinux.bin -c isolinux/boot.cat \
  -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot \
  -isohybrid-gpt-basdat -isohybrid-apm-hfsplus \
  -o "$ISO" "$STAGE" 2>&1 | tail -3
( cd "$OUT_DIR" && sha256sum "$(basename "$ISO")" > "$(basename "$ISO").sha256" )
log "完成: $ISO"
log "sha256: $(cat "$ISO.sha256")"
log "QEMU 验证: qemu-system-x86_64 -enable-kvm -M q35 -m 2048 \\"
log "  -drive if=pflash,readonly=on,file=$OVMF32_CODE -drive if=pflash,file=<vars副本> \\"
log "  -cdrom $ISO -boot d -nographic"
