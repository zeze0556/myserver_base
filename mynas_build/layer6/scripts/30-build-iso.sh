#!/bin/bash
# =============================================================================
# 30-build-iso.sh — 6 层 live ISO 组装器
# 复用已验证 binary/ 引导资产(双 EFI/grub/isolinux), 替换 live/ 为 6 个 squashfs,
# initrd 用 20-inject-initrd.sh 综合注入(layer-detect + dpkg-merge + depmod + overlay patch),
# 菜单改用 layers= 机制(独立开关)。
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
SCRIPT_DIR=/data/mynas_build/tools/layered
BINARY_DIR=/data/mynas_build/binary
STAGE=$ROOT6/stage-iso
DIST=$ROOT6/dist
# KVER 以实际引导内核 binary/live/vmlinuz-<ver> 为唯一事实来源(可用环境变量 KVER 覆盖),
# 使 ISO 文件名与 grub 菜单随内核升级自动跟随, 杜绝文件名版本与真实引导内核脱节。
KVER="${KVER:-$(basename "$(ls "$BINARY_DIR"/live/vmlinuz-* 2>/dev/null | head -1)" | sed 's/^vmlinuz-//')}"
[ -n "$KVER" ] || { echo "无法从 $BINARY_DIR/live/vmlinuz-* 提取内核版本"; exit 1; }
VOLID=MYNAS_6LAYER
# 分层 ISO 命名规范: mynas-layert6-<kernel_ver>-amd64.hybrid.iso (sha256 随 $ISO 同名)
IMAGE_NAME="mynas-layert6-${KVER}-amd64.hybrid"
ISOHDPFX=/usr/lib/ISOLINUX/isohdpfx.bin
DUAL_EFI=$SCRIPT_DIR/build-dual-efi-img.sh
log(){ echo "[iso] $*"; }

command -v mksquashfs xorriso mkfs.msdos >/dev/null || { echo "缺 squashfs-tools/xorriso/dosfstools"; exit 1; }
[ -d "$BINARY_DIR" ] || { echo "binary 缺失"; exit 1; }

# ---- Phase 0: 硬链接 staging ----
log "Phase0 staging"
rm -rf "$STAGE"; mkdir -p "$DIST"
cp -al "$BINARY_DIR" "$STAGE"

# ---- Phase 1: 6 层 squashfs ----
log "Phase1 6 层 squashfs"
mkdir -p "$STAGE/live"
rm -f "$STAGE/live/filesystem.squashfs" "$STAGE/live/"*.module "$STAGE/live/"*.squashfs
# 01-base 直接打 base.chroot(打包前清理), 其余打 layers-src
bash "$ROOT6/scripts/10-pack-squashfs.sh"
cp -a "$ROOT6/stage/live/"*.squashfs "$STAGE/live/"
cp -a "$ROOT6/stage/live/"*.module "$STAGE/live/"
log "层: $(ls "$STAGE/live/"*.squashfs | xargs -n1 basename | tr '\n' ' ')"

# ---- Phase 2: 综合 initrd 注入 ----
log "Phase2 initrd 综合注入"
INITRD_SRC=$(ls "$BINARY_DIR"/live/initrd.img-* | head -1)
NEW_INITRD="$DIST/initrd-6layer.img"
bash "$ROOT6/scripts/20-inject-initrd.sh" "$INITRD_SRC" "$NEW_INITRD"
cp -a "$NEW_INITRD" "$STAGE/live/initrd.img"
ln -f "$NEW_INITRD" "$STAGE/live/initrd.img-$KVER"

# ---- Phase 3: GRUB/isolinux 菜单(layers= 独立开关) ----
log "Phase3 引导菜单"
[ "$(stat -c %h "$STAGE/boot/grub/grub.cfg")" -gt 1 ] && { rm -f "$STAGE/boot/grub/grub.cfg"; cp -a "$BINARY_DIR/boot/grub/grub.cfg" "$STAGE/boot/grub/grub.cfg"; }
python3 - "$STAGE/boot/grub/grub.cfg" "$KVER" <<'PYEOF'
import sys
p,kver=sys.argv[1],sys.argv[2]
s=open(p).read()
anchor='source /boot/grub/config.cfg\n'
block=f'''source /boot/grub/config.cfg

menuentry "mynas 6layer - auto (default)" --hotkey=a {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas 6layer - all layers" --hotkey=l {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram layers=all console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas 6layer - base only" --hotkey=b {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram layers=base console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas 6layer - desktop (fs+nvidia+xorg)" --hotkey=d {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram layers=fs,nvidia,xorg console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas 6layer - virt+docker" --hotkey=v {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram layers=fs,virt,docker console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
menuentry "mynas 6layer - kiosk (Tbook 10S HA panel)" --hotkey=k {{
\tlinux\t/live/vmlinuz-{kver} boot=live components persistence persistence-label=mynas nox11autologin toram layers=fs,xorg,hw,audio,kiosk console=tty0 pci=noaer pcie_aspm=off
\tinitrd\t/live/initrd.img-{kver}
}}
'''
assert anchor in s
open(p,"w").write(s.replace(anchor,block,1))
PYEOF
python3 - "$STAGE/boot/grub/config.cfg" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
if "set timeout=" not in s:
    s=s.replace("set default=0","set default=0\nset timeout=5\nset timeout_style=menu",1)
open(p,"w").write(s)
PYEOF
[ "$(stat -c %h "$STAGE/isolinux/live.cfg")" -gt 1 ] && { rm -f "$STAGE/isolinux/live.cfg"; cp -a "$BINARY_DIR/isolinux/live.cfg" "$STAGE/isolinux/live.cfg"; }
python3 - "$STAGE/isolinux/live.cfg" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
ins=("label auto\n menu label mynas 6layer auto (default)\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components persistence persistence-label=mynas nox11autologin toram pci=noaer pcie_aspm=off\n\n"
     "label all\n menu label all layers\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components persistence persistence-label=mynas nox11autologin toram layers=all pci=noaer pcie_aspm=off\n\n"
     "label base\n menu label base only\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components persistence persistence-label=mynas nox11autologin toram layers=base pci=noaer pcie_aspm=off\n\n"
     "label kiosk\n menu label kiosk (Tbook 10S HA panel)\n linux /live/vmlinuz\n initrd /live/initrd.img\n"
     " append boot=live components persistence persistence-label=mynas nox11autologin toram layers=fs,xorg,hw,audio,kiosk pci=noaer pcie_aspm=off\n\n")
open(p,"w").write(ins+s)
PYEOF
mkdir -p "$STAGE/boot/grub/fonts"
[ -f "$STAGE/boot/grub/unicode.pf2" ] && cp -a "$STAGE/boot/grub/unicode.pf2" "$STAGE/boot/grub/fonts/unicode.pf2"

# ---- Phase 4: 双架构 EFI ----
log "Phase4 双 EFI"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(date +%s)}"
EFI_TMP=$(mktemp -d)
PATH="$PATH:/usr/lib/live/build" /usr/lib/live/build/efi-image "$EFI_TMP/ia32" i386-efi ia32 debian-live/i386
mkdir -p "$STAGE/EFI/boot"
mcopy -n -i "$EFI_TMP/ia32/efi.img" ::EFI/boot/bootia32.efi "$STAGE/EFI/boot/bootia32.efi"
cp -a "$EFI_TMP/ia32/boot/grub/i386-efi" "$STAGE/boot/grub/i386-efi"
MINCFG="$EFI_TMP/minimal-grub.cfg"
mcopy -n -i "$BINARY_DIR/boot/grub/efi.img" ::boot/grub/grub.cfg "$MINCFG"
for img in "$STAGE/boot/grub/efi.img" "$STAGE/efi.img"; do
  [ "$(stat -c %h "$img")" -gt 1 ] && rm -f "$img"
  "$DUAL_EFI" "$img" "$STAGE/EFI/boot/bootx64.efi" "$STAGE/EFI/boot/grubx64.efi" \
    "$STAGE/EFI/boot/bootia32.efi" "$MINCFG" 8192 >/dev/null
done
rm -rf "$EFI_TMP"

# ---- Phase 5: xorriso 混合 ISO + sha256 ----
log "Phase5 xorriso 打包"
rm -f "$STAGE/isolinux/boot.cat"
ISO="$DIST/$IMAGE_NAME.iso"
rm -f "$ISO"
xorriso -as mkisofs -R -r -J -joliet-long -l -iso-level 3 \
  -isohybrid-mbr "$ISOHDPFX" -partition_offset 16 \
  -A "$IMAGE_NAME" -V "$VOLID" \
  -b isolinux/isolinux.bin -c isolinux/boot.cat \
  -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot -isohybrid-gpt-basdat \
  -o "$ISO" "$STAGE" 2>&1 | tail -3
sha256sum "$ISO" | tee "$ISO.sha256"
log "完成: $ISO ($(du -h "$ISO"|cut -f1))"
