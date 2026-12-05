# mynas 分层 live ISO 构建工具集

把单一 squashfs 的 live ISO 拆成「基础层 + 可选场景层」，启动时按硬件自动选择挂载哪些层。
全部机制均经 QEMU OVMF32 + 真机构建机(NVIDIA 显卡)端到端实证。

## 脚本构成

- `build-layered-iso.sh` — 主构建器。输入已 `lb build` 的 `binary/` 与分层 rootfs 目录，
  产出可 BIOS/32位UEFI/64位UEFI 引导的混合 ISO + sha256。helper 默认取本目录，可用环境变量覆盖。
- `inject-initrd-hook.sh` — 向 Debian 多段 initrd 安全注入一个 hook。
  只重建 zstd 压缩主段，microcode 段字节不动；保留 busybox 硬链接(initrd 维持 69M，不会 69M→113M)。
  第 5 参数指定目标阶段目录(`live-premount` / `live-bottom`)。
- `gpu-detect-hook.sh` — `live-premount` 阶段 hook，扫 `/sys/bus/pci` 找 NVIDIA(10de) 显示设备，
  动态决定 `MODULE=full/base`，经 `/conf/param.conf` 回传主 shell。
- `dpkg-merge-hook.sh` — `live-bottom` 阶段 hook，switch_root 前合并各层 dpkg 元数据。
- `build-dual-efi-img.sh` — 构建含 bootx64 + bootia32 的双架构 EFI FAT 镜像。

## 分层与模块

- `filesystem.full.module` 列出全部层；`filesystem.base.module` 仅基础层(另建 core 别名兼容)。
- 默认 GRUB/isolinux 菜单三项：`auto detect GPU`(默认，不带 module=)、`FULL`(module=full)、`BASE`(module=base)，默认 `toram`。

## 两个实测得到的关键时序坑(改 hook 前必读)

1. **premount 阶段介质尚未挂载。** `/init` 顺序是 `mount_premount`(本 hook) → `mountroot`(Live)，
   而介质由 Live() 内 find_livefs 才挂到 /run/live/medium。故 premount hook 不能读 `.module` 文件，
   只能做 PCI 检测并产出模块名；`.module` 读取由后续 setup_unionfs 完成(其内置 glob 回退，缺模块文件也不会 panic)。

2. **ORDER 内 hook 是子进程，export 无法回传，必须用 /conf/param.conf。**
   run_scripts 虽以 `. ORDER` source，但 ORDER 每行 `/scripts/.../hook "$@"` 是完整路径=子进程调用，
   子进程的 export 不进主 shell。正解是把 `export MODULE=xxx` 追加到 `/conf/param.conf`，
   ORDER 下一行 `[ -e /conf/param.conf ] && . /conf/param.conf` 在主 shell source 回来
   (initramfs-tools 官方机制，参考 local-top/iscsi)。
   注意 param.conf 会被各阶段反复 source(粘性)：因此 hook 必须先检查 `/proc/cmdline`，
   用户显式给了 `module=` 就完全不写 param.conf，否则自动值会在 Cmdline_old 解析后反向覆盖显式参数。

## 验证记录(均通过)

- 自动检测：QEMU 虚拟显卡(无 10de) → MODULE=base → active_layers=1，x 层不加载，587 包，无 panic。
- 显式 module=full：gpu-detect defer → active_layers=2，x 层加载，588 包，FULL 标记齐全。
- 真机构建机含真实 NVIDIA(0000:0c:00.0, class 0x030000)，hook 正确识别并选 full。
- toram：介质 100% 复制进 tmpfs 后挂载，可拔 U 盘；initrd 双 hook 注入后仍 69M。

## 典型用法

```
OUT_DIR=/path/dist IMAGE_NAME=mynas-layered \\
  bash build-layered-iso.sh
```
