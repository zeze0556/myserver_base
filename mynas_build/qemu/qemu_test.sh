#!/usr/bin/env bash
#
# qemu_test.sh — 用 QEMU 测试 ../mynas-*.iso
# 位置: mynas_build/qemu/qemu_test.sh
#
# 功能:
#   1. 自动定位上一级目录的 mynas-*.iso (取最新 mtime)
#   2. 创建 4 块测试磁盘 (2 块 2G + 2 块 4G, 稀疏 raw 镜像)
#   3. 启动 QEMU, 默认用 ../chroot/boot 内的内核+initrd 直接启动 (USE_KERNEL_BOOT=1)
#      这样可直接在终端看到内核启动日志, 用于验证 ISO 构建出的内核是否正常工作。
#      ISO 仍以只读 CD 形式挂载, 供 initrd/live 环境访问。
#   4. 可选: USE_KERNEL_BOOT=0 退回用 ISO 自带 bootloader 引导 (-cdrom)
#
# 显示模式(默认 none, 无图形, 命令行):
#   - 默认 DISPLAY_MODE=none: -display none + -serial mon:stdio
#     即 guest 串口控制台与 QEMU monitor 复用当前终端,
#     在 guest 控制台按 Ctrl-A 再按 c 切换到 QEMU monitor,
#     再按 Ctrl-A c 切回 guest 控制台。
#     guest 的输入/输出都显示在当前终端 (内核需向 ttyS0 输出, 内核直启已带 console=ttyS0)。
#   - 若想看图形化启动界面, 改用 DISPLAY_MODE=vnc (见下用法)。
#
# 说明:
#   - 本机未安装 qemu-img, 建盘自动回退到 truncate (稀疏, 秒级创建, 按需分配)
#   - 默认启用 KVM 加速; 无 /dev/kvm 时自动退化为 TCG (纯软件, 较慢)
#
# 用法:
#   ./qemu_test.sh                          # 默认: 无图形, 内核直启, 终端看 ISO 内核启动
#   ./qemu_test.sh --help                   # 查看本帮助
#   DRY_RUN=1 ./qemu_test.sh                # 只打印将执行的 qemu 命令, 不真正启动
#   USE_KERNEL_BOOT=0 ./qemu_test.sh        # 退回 ISO 自带 bootloader 引导(-cdrom)
#   DISPLAY_MODE=vnc ./qemu_test.sh         # 图形界面(SSH 下用 VNC 连接 :0)
#   DISPLAY_MODE=gtk ./qemu_test.sh         # 本地桌面 gtk 窗口
#   DISK_DIR=/var/tmp/qemu_disks ./qemu_test.sh   # 磁盘镜像放别处(避免写本目录)
#   CLEAN_DISKS=1 ./qemu_test.sh            # 启动前先删除旧磁盘镜像重建
#   MEM=4096 SMP=4 ./qemu_test.sh           # 自定义内存/vCPU
#   QEMU_EXTRA_ARGS="-device usb-tablet" ./qemu_test.sh   # 追加任意 qemu 参数
#
# 内核直启 -append 说明: console=ttyS0 让内核日志打到串口(终端可见),
#   console=tty0 同时输出到 VGA(图形模式可见)。root=/dev/ram0 boot=live 为常见 live 启动参数,
#   若你的 ISO 用的是别的 root/boot 方案, 用 APPEND 环境变量覆盖即可。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$(dirname "$SCRIPT_DIR")"      # mynas_build/
BOOT_DIR="$BUILD_DIR/chroot/boot"
ISO_GLOB="$BUILD_DIR/mynas-*.iso"

# ---------- 可配置项 (环境变量覆盖) ----------
MEM="${MEM:-2048}"                  # 内存(MB)
SMP="${SMP:-2}"                     # vCPU 数
DISK_DIR="${DISK_DIR:-$SCRIPT_DIR/disks}"
ENABLE_KVM="${ENABLE_KVM:-1}"       # 0 关闭 KVM
USE_KERNEL_BOOT="${USE_KERNEL_BOOT:-1}"   # 默认 1: 用 chroot/boot 内核直启; 0: ISO 自带 bootloader
DRY_RUN="${DRY_RUN:-0}"
CLEAN_DISKS="${CLEAN_DISKS:-0}"
DISPLAY_MODE="${DISPLAY_MODE:-none}" # none(默认, 无图形) | vnc | gtk | sdl
VNC_ADDR="${VNC_ADDR:-:0}"          # 仅 vnc 模式生效
QEMU_BIN="${QEMU_BIN:-qemu-system-x86_64}"
APPEND="${APPEND:-root=/dev/ram0 boot=live console=ttyS0 console=tty0}"

# 额外 qemu 参数 (如 QEMU_EXTRA_ARGS="-device usb-tablet")
read -r -a EXTRA_ARGS <<< "${QEMU_EXTRA_ARGS:-}"

# ---------- 帮助 ----------
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  grep '^#' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

# ---------- 1. 定位 ISO ----------
shopt -s nullglob
ISO_FILES=($ISO_GLOB)
shopt -u nullglob
if [ ${#ISO_FILES[@]} -eq 0 ]; then
  echo "ERROR: 未找到 ISO: $ISO_GLOB" >&2
  exit 1
fi
ISO="$(ls -t "${ISO_FILES[@]}" | head -1)"
echo "[*] 使用 ISO: $ISO"

# ---------- 2. 磁盘镜像 (2x2G + 2x4G) ----------
mkdir -p "$DISK_DIR"

make_disk() {
  local name="$1" size="$2"
  local path="$DISK_DIR/$name"
  if [ "$CLEAN_DISKS" = "1" ] && [ -f "$path" ]; then
    rm -f "$path"
  fi
  if [ -f "$path" ] && [ "$CLEAN_DISKS" != "1" ]; then
    echo "[*] 跳过已存在: $path"
    return
  fi
  if command -v qemu-img >/dev/null 2>&1; then
    qemu-img create -f raw "$path" "$size" >/dev/null
  else
    truncate -s "$size" "$path"   # 稀疏创建, 秒级, 按需分配
  fi
  echo "[+] 创建磁盘: $path ($size)"
}

make_disk disk1.img 2G
make_disk disk2.img 2G
make_disk disk3.img 4G
make_disk disk4.img 4G

# ---------- 3. 显示后端 + monitor ----------
# none 模式: 无图形, 串口+monitor 复用 stdio (Ctrl-A c 切换)
# 其他模式: 窗口显示, monitor 单独走 stdio
case "$DISPLAY_MODE" in
  none)
    DISPLAY_ARGS=(-display none -serial mon:stdio)
    MON_ARGS=()
    ;;
  vnc)
    DISPLAY_ARGS=(-vnc "$VNC_ADDR")
    MON_ARGS=(-monitor stdio)
    ;;
  gtk)
    DISPLAY_ARGS=(-display gtk)
    MON_ARGS=(-monitor stdio)
    ;;
  sdl)
    DISPLAY_ARGS=(-display sdl)
    MON_ARGS=(-monitor stdio)
    ;;
  *)
    echo "WARN: 未知 DISPLAY_MODE=$DISPLAY_MODE, 回退 none" >&2
    DISPLAY_ARGS=(-display none -serial mon:stdio)
    MON_ARGS=()
    ;;
esac

# ---------- 4. KVM 加速 ----------
if [ "$ENABLE_KVM" = "1" ] && [ -e /dev/kvm ]; then
  KVM_ARGS=(-enable-kvm)
  echo "[*] KVM 加速: 启用"
else
  KVM_ARGS=()
  echo "[*] KVM 加速: 未启用 (纯软件模拟, 较慢)"
fi

# ---------- 5. 组装参数 ----------
ARGS=(
  "${KVM_ARGS[@]}"
  -m "$MEM"
  -smp "$SMP"
  -drive "file=$DISK_DIR/disk1.img,format=raw,if=virtio,cache=writeback"
  -drive "file=$DISK_DIR/disk2.img,format=raw,if=virtio,cache=writeback"
  -drive "file=$DISK_DIR/disk3.img,format=raw,if=virtio,cache=writeback"
  -drive "file=$DISK_DIR/disk4.img,format=raw,if=virtio,cache=writeback"
  -netdev user,id=net0 -device virtio-net-pci,netdev=net0
  -rtc base=localtime
  "${MON_ARGS[@]}"
  "${DISPLAY_ARGS[@]}"
)

if [ "$USE_KERNEL_BOOT" = "1" ]; then
  VMLINUZ="$(ls -t "$BOOT_DIR"/vmlinuz-* 2>/dev/null | head -1)"
  INITRD="$(ls -t "$BOOT_DIR"/initrd.img-* 2>/dev/null | head -1)"
  if [ -z "$VMLINUZ" ] || [ -z "$INITRD" ]; then
    echo "ERROR: USE_KERNEL_BOOT=1 但未找到内核/initrd: $BOOT_DIR" >&2
    exit 1
  fi
  echo "[*] 内核直启: $VMLINUZ / $INITRD"
  echo "[*] append: $APPEND"
  ARGS+=(
    -kernel "$VMLINUZ"
    -initrd "$INITRD"
    -append "$APPEND"
    -drive "file=$ISO,format=raw,if=virtio,readonly=on,media=cdrom"
  )
else
  echo "[*] ISO 引导模式 (BIOS)"
  ARGS+=(-cdrom "$ISO" -boot "menu=on,order=d")
fi

ARGS+=("${EXTRA_ARGS[@]}")

# ---------- 6. 执行 ----------
if [ "$DRY_RUN" = "1" ]; then
  echo "[DRY_RUN] 将执行:"
  echo "  $QEMU_BIN ${ARGS[*]}"
  exit 0
fi

VNC_PORT="5900"
case "$VNC_ADDR" in
  :*) VNC_PORT="$((5900 + ${VNC_ADDR#:}))" ;;
esac
echo "[*] 启动 QEMU ($QEMU_BIN) ..."
if [ "$DISPLAY_MODE" = "vnc" ]; then
  echo "    VNC 连接地址: $(hostname -I 2>/dev/null | awk '{print $1}'):$VNC_PORT"
elif [ "$DISPLAY_MODE" = "none" ]; then
  echo "    无图形模式: guest 串口 & QEMU monitor 已在当前终端 (Ctrl-A c 切换)"
fi
exec "$QEMU_BIN" "${ARGS[@]}"
