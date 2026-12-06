# mynas 6 层 live ISO 分层架构蓝图

> 决策来源：用户确认「重建最小 base（非减法重组）+ 6 层独立开关 + 一次性全量交付」。
> 约束：nvidia 驱动层必须在 xorg 层之下；iptables/nftables 等防火墙随网络组件沉 base；base 满足后续各层基本/大部分依赖。

## 1. 层定义（数字前缀 = overlay lowerdir 叠加顺序，小者在底）

- 01-base `01-base.squashfs`：debootstrap minbase + systemd + openssh + 网络(含 iptables/nftables) + 基础 FS(ext4/btrfs/xfs) + live-boot + locale + 自定义内核 + 跨层共享库（apt）
- 02-fs-module：bcachefs(ko+tools)、lvm2、mdadm、cryptsetup、bcache-tools、thin-provisioning、open-iscsi、targetcli（apt + 手工 ko）
- 03-x-driver：NVIDIA 580.178.04，5 个专有 ko + 用户态库 + nvidia-smi + firmware + xorg conf（手工文件，.run 可复现）
- 04-x-org：xorg、xserver-xorg*、x11/libx11、mesa、libgl、libdrm、libwayland、websockify（apt）
- 05-virt：qemu*、libvirt*、seabios、ipxe-qemu、ovmf、libvirglrenderer（apt）
- 06-docker：docker-ce/cli、containerd.io、buildx、compose、rootless、runc、tini（apt docker 源）

叠加方向（overlay lowerdir 自左向右优先级递减）：
upper(tmpfs) > 06-docker > 05-virt > 04-x-org > 03-x-driver > 02-fs-module > 01-base

03 在 04 之下：xorg 库/配置可覆盖驱动默认，但驱动 ko 对 xorg 可见，满足加载顺序约束。

## 2. 依赖闭包策略（独立开关不缺库的关键）

- base 正向白名单：minbase + 系统/网络/基础FS/live/locale + 被 >=2 个功能层共享的库（机械分析 117 包，含 libc6/libglib/libgnutls/libdrm/iptables/nftables 等）。
- 功能层增量：在干净 base 快照上 apt-get install 功能包，apt 自动解依赖；与 base 做 dpkg 差集，仅独占包进层。共享依赖已在 base，各层可独立开关而不缺库。
- 每个功能层都基于同一个干净 base 快照构建，保证层间无隐式耦合。

## 3. 动态选层的 initrd 注入（独立开关的实现）

时序事实：介质在 find_livefs(9990-main.sh:83) 才挂载，层列表在 setup_unionfs(9990-overlay.sh:26) 读取，二者间无标准 hook 点（live-realpremount 在列表确定之后）。

方案：
1. live-premount/zz-layer-detect：不依赖介质，仅读 /sys/bus/pci 与 cmdline，把层开关决策写入 /conf/param.conf（沿用已验证的子进程→param.conf 回传通道），变量 MYNAS_LAYERS="01-base 02-fs-module ..."。
2. patch initrd 内 9990-overlay.sh 的 setup_unionfs：层列表选择处优先读 MYNAS_LAYERS，把对应 name.squashfs 构造为 image_string（始终含 01-base），绕过静态 .module glob。单一注入点、可审计、最小侵入。
3. 开关优先级：cmdline 显式 layers= > 硬件自动(NVIDIA 存在→加 03/04) > 默认 profile。docker/qemu 等硬件无关层由 cmdline/profile 开关。

## 4. 构建管线（layer6/scripts/）

1. 01-build-base.sh：debootstrap trixie minbase -> chroot，装 base 白名单 + 自定义内核 deb，产出 build/base.chroot。
2. 02-build-func-layers.sh：每层 cp -al base 硬链接快照 -> chroot apt install -> dpkg 差集提取文件到 layers-src/NN-xxx（含 dpkg 元数据片段供 bottom hook 合并）。
3. 03-build-nvidia-layer.sh：base 快照内按文件清单放置 NVIDIA ko/库/firmware。
4. 10-pack-squashfs.sh：每层 mksquashfs，生成全部 .module profile。
5. 20-inject-initrd.sh：复用 inject-initrd-hook，注入 layer-detect + overlay patch + dpkg-merge。
6. 30-build-iso.sh：复用 GRUB/isolinux 双 EFI + xorriso 混合 ISO。
7. 40-verify.sh：QEMU OVMF32 多 profile 验证（base-only / +nvidia / full / 自定义 layers=）。

## 5. 验收基线（每层都要过）

- base-only：systemd/ssh/网络/基础 FS 可用，无功能层文件，dpkg 自洽。
- 各功能层单独叠加：对应命令可用（bcachefs version / nvidia-smi / Xorg -version / qemu-system-x86_64 --version / docker --version），ldd 缺库数=0。
- full 六层：全部命令可用，overlay lowerdir 顺序正确，toram 可拔介质，无 panic 到 login。
- 动态：无 N 卡自动不含 03/04；cmdline layers= 精确控制；param.conf 不污染显式参数。

## 6. 分层方法论裁决（对抗式审查修正）

机械的"跨层共享闭包"会把 libdrm/libllvm19/libx11/mesa 等 X/DRM 库误判为 base 共享
（根因：qemu opengl/spice 模块引用了它们）。这些实际属于 04-x-org。

最终采用纯 apt 差集法，不手工维护共享库清单：
- base 仅声明【功能白名单】(base-packages.list)，apt 自动拉最小依赖；
  libc6/libssl/libglib 等真基础库由 minbase+systemd 天然带入。
- 功能层在干净 base 硬链接快照上 apt-get install，再与 base 做 dpkg 差集，
  独占包（含 X/DRM 库）自然落到对应功能层。
- 例外（手工层，非 apt）：03-x-driver 的 NVIDIA 文件、02 层的 bcachefs.ko。
- virt 若需图形/opengl，运行时由 04-x-org 提供（virt 与 xorg 同 profile 启用），
  不把 X 库下沉 base。

## 7. 实测层归属裁决（构建期对抗式审查）

- X/DRM 库(libdrm2/libllvm19/libx11-6/mesa-libgallium)正确进入 04-x-org（验证方法论修正）。
- 05-virt 因 qemu-system-modules-opengl/spice 的真实依赖，也带入 libdrm2/libx11-6/
  libllvm19/mesa-libgallium。这是"各层独立自包含"的预期代价：只开 virt 不开 xorg 时
  qemu 图形模块仍可加载。同源 base 快照保证版本一致，overlay 高层(05)覆盖低层(04)同名
  库无冲突。xserver-xorg-core 等 X 服务本体仍只在 04，未泄漏到 05。
- 若以最小体积优先，可从 05-virt.pkgs 移除 opengl/spice 模块（NAS 无头虚拟机不需要），
  图形场景改为 desktop profile(virt+xorg 同开)。当前保留以最大化层独立性。
