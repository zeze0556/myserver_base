#!/bin/bash
# 构建包含 x64+ia32 双架构 EFI 引导的 FAT 镜像(El Torito EFI boot 项)
# 封装为脚本: mkfs 在脚本内部调用(同官方 live-build efi-image 做法), 仅操作普通文件镜像
set -e
OUT="$1"          # 目标 efi.img
EFI64="$2"        # bootx64.efi
GRUB64="$3"       # grubx64.efi
EFI32="$4"        # bootia32.efi
MINCFG="$5"       # minimal grub.cfg
SIZE_KB="${6:-8192}"

rm -f "$OUT"
# -C 创建普通文件镜像(非块设备), 大小 KB
mkfs.msdos -C "$OUT" "$SIZE_KB" >/dev/null
mmd -i "$OUT" ::EFI ::EFI/boot ::boot ::boot/grub
mcopy -m -o -i "$OUT" "$EFI64"  ::EFI/boot/bootx64.efi
mcopy -m -o -i "$OUT" "$GRUB64" ::EFI/boot/grubx64.efi
mcopy -m -o -i "$OUT" "$EFI32"  ::EFI/boot/bootia32.efi
mcopy -m -o -i "$OUT" "$MINCFG" ::boot/grub/grub.cfg
echo "built dual-arch EFI FAT: $OUT"
mdir -i "$OUT" ::EFI/boot
