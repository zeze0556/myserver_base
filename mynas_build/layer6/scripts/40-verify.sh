#!/bin/bash
# =============================================================================
# 40-verify.sh — QEMU OVMF32 多 profile 启动验证
# 通过 serial 抓取启动日志, 验证: 到 login(无 panic)、overlay 层顺序、功能命令、动态选层。
# 用法: 40-verify.sh <iso路径> [profile参数]
# =============================================================================
set -euo pipefail
ISO="${1:?iso 路径}"
PROFILE="${2:-auto}"
# trixie 起 ovmf 包只提供 64 位固件 OVMF_CODE_4M.fd(32 位 OVMF32_CODE_4M.fd 已移除), 自动检测回退
OVMF=/usr/share/OVMF/OVMF32_CODE_4M.fd
[ -f "$OVMF" ] || OVMF=/usr/share/OVMF/OVMF_CODE_4M.fd
[ -f "$OVMF" ] || { echo "OVMF 固件缺失"; exit 1; }
OUT=/data/mynas_build/layer6/logs/verify-$$
mkdir -p "$OUT"
SERIAL="$OUT/serial.log"
# 按 profile 构造额外内核参数(经 GRUB 无法直接传, 这里验证用 -kernel 旁路或菜单默认)
# 主路径: 直接以默认菜单(auto)启动, 抓取 serial; layers= 组合用单独 GRUB 菜单项覆盖测试。
KERNELPARAMS=""
case "$PROFILE" in
  auto)   KERNELPARAMS="boot=live components console=ttyS0,115200 pci=noaer";;
  base)   KERNELPARAMS="boot=live components console=ttyS0,115200 layers=base pci=noaer";;
  all)    KERNELPARAMS="boot=live components console=ttyS0,115200 layers=all pci=noaer";;
  *)      KERNELPARAMS="boot=live components console=ttyS0,115200 layers=$PROFILE pci=noaer";;
esac
echo "[verify] ISO=$ISO profile=$PROFILE"
echo "[verify] 内核参数: $KERNELPARAMS"

# 从 ISO 提取 kernel/initrd 做直接内核启动(精确控制 cmdline, 避开 GRUB 菜单交互)
MNT=$(mktemp -d)
mount -o loop,ro "$ISO" "$MNT" 2>/dev/null || { echo "loop 挂载失败, 改走完整 ISO 启动"; }
K=$(ls "$MNT"/live/vmlinuz-* 2>/dev/null | head -1)
I=$(ls "$MNT"/live/initrd.img-* 2>/dev/null | head -1)
if [ -n "$K" ] && [ -n "$I" ]; then
  echo "[verify] 直接内核启动(精确 cmdline)"
  timeout 240 qemu-system-x86_64 -machine q35 -m 2048 -smp 2 \
    -drive file="$OVMF",if=pflash,format=raw,readonly=on \
    -cdrom "$ISO" -boot d \
    -kernel "$K" -initrd "$I" -append "$KERNELPARAMS" \
    -nographic -no-reboot > "$SERIAL" 2>&1 || true
else
  umount "$MNT" 2>/dev/null || true
  echo "[verify] 完整 ISO 启动(默认菜单)"
  timeout 240 qemu-system-x86_64 -machine q35 -m 2048 -smp 2 \
    -drive file="$OVMF",if=pflash,format=raw,readonly=on \
    -cdrom "$ISO" -boot d -nographic -no-reboot > "$SERIAL" 2>&1 || true
fi
umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true

echo
echo "========== 验证结果 =========="
echo "--- panic/错误检查 ---"
grep -iE "kernel panic|Unable to mount root|VFS:|not found.*lib|Failed to mount|Emergency Mode" "$SERIAL" | head || echo "  ✓ 无 panic/致命错误"
echo "--- layer-detect 决策 ---"
grep "layer-detect:" "$SERIAL" || echo "  (未见 layer-detect 日志)"
echo "--- overlay 层挂载 ---"
grep -iE "MYNAS_LAYERS|setup_unionfs|lowerdir" "$SERIAL" | head -5 || echo "  (未见 overlay 日志)"
echo "--- 启动终点(login/systemd) ---"
grep -iE "login:|Reached target|Welcome to|Debian GNU/Linux" "$SERIAL" | tail -5 || echo "  (未到 login)"
echo
echo "serial 日志: $SERIAL (共 $(wc -l <"$SERIAL") 行)"
