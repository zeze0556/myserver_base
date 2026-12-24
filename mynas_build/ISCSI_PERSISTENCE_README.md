# live-build: iSCSI 作为 live 持久化盘（opt-in hook）

## 1. 解决的到底是什么问题

`sanhook` 只在 iBFT/int13 里**描述**盘，Linux 内核接管后不会自动登录。而 Debian live-boot 的
`find_persistence_media()` 在 **initramfs 的 `setup_unionfs` 阶段**就跑完了，早于任何用户态登录。
结果就是：盘格式化的再好（`LABEL=mynas` + `persistence.conf`），扫描时它根本不存在。

这组 hook 把 iSCSI 登录**前移到扫描之前**，persistence 本身的逻辑一行不改：

```
/scripts/live -> mountroot() -> Live()
  -> Cmdline_old
  -> do_netmount()            # fetch= 下载 squashfs，网络/udev/blkid 就绪
  -> [Iscsi_persistence_attach]   <-- 本次新增的插入点（Verify_checksums 之前）
  -> Verify_checksums / toram
  -> setup_unionfs() / mount_images_in_directory()
       -> find_persistence_media()   # 此时 /dev/sdX 已存在，LABEL=mynas 命中
```

## 2. 新增文件与目标路径

| 本地交付文件 | 部署到 `mynas-sys-dev:/data/mynas_build/` | 作用 |
|---|---|---|
| `9991-iscsi-persistence.sh` | `config/includes.chroot/usr/lib/live/boot/9991-iscsi-persistence.sh` | live-boot 组件，只定义函数；实现登录逻辑与独立标记解析 |
| `0100-iscsi-persistence.hook.chroot` | `config/hooks/live/0100-iscsi-persistence.hook.chroot` | 构建期往 `9990-main.sh` 注入一行 opt-in 调用 |
| `iscsi-persistence.initramfs-hook` | `config/includes.chroot/usr/share/initramfs-tools/hooks/iscsi-persistence` | 幂等保险：确保 `iscsistart` + lib + iscsi 模块进 initrd |

**不需要改的文件**：`config/package-lists/live.list.chroot` 里 `open-iscsi` 已存在（你 11-11 加的），
open-iscsi 自带的 `hooks/iscsi` 已把 `iscsistart`、`libopeniscsiusr.so.0.2.0`、
`iscsi_tcp`/`iscsi_ibft.ko` 打进 11-11 21:06 的 initrd —— 实测 `lsinitramfs` 全部可见。

`0100-` 排在 `all_chroot_update-initramfs.chroot` 之前执行，后者重建 initrd 时自然会把补丁和
新组件一起打包。**请勿删除 `all_chroot_update-initramfs.chroot`。**

执行顺序已按本机 live-build 源码核实（`/usr/lib/live/build/chroot:51-52`）：

```
lb chroot_includes_after_packages   # 先拷 config/includes.chroot/ 进 chroot
lb chroot_hooks                    # 再跑 config/hooks/normal/*.chroot、config/hooks/live/*.chroot
                                   #   （shell glob 按文件名排序：0099 -> 0100 -> all_*）
```

即：组件先到位 → `0100` 注入调用 → `all_*` 重建 initrd。`chroot_hooks` 用
`Chroot chroot "/root/<hookname>"` **在 chroot 内直接执行**，因此三个新增脚本必须是可执行的
（从 git 检出后请复核）：

```bash
chmod 755 config/hooks/live/0100-iscsi-persistence.hook.chroot \
          config/includes.chroot/usr/lib/live/boot/9991-iscsi-persistence.sh \
          config/includes.chroot/usr/share/initramfs-tools/hooks/iscsi-persistence
```

## 3. 独立标记（唯一开关）

```
iscsi-persistence=on|auto|ibft|explicit|off
```

| 值 | 行为 |
|---|---|
| 不写 / `off` / `no` / `none` / `0` | **完全不动作**：不加载模块、不联网、不改任何变量 |
| `on` / `auto` | 先按 iBFT 登录，失败回退显式参数 |
| `ibft` | 只用 iBFT（iPXE `sanhook` 路径，**零额外配置**） |
| `explicit` | 只用显式 IQN/portal |
| 其它值 | 打 warning 后按 disabled 处理，不影响启动 |

`auto`/`explicit` 可用的可选参数（**注意前缀全部是 `iscsi-persistence-`，不会撞 live-boot 原生的 `iscsi=`**）：

```
iscsi-persistence-target=<Target IQN>          # iSCSI URI 第 6 段，服务端 target 名
iscsi-persistence-initiator=<Initiator IQN>    # targetcli acls/ 里的名字
iscsi-persistence-portal=<ip>
iscsi-persistence-port=<port>                 # 默认 3260
```

## 4. iPXE 模板示例（BIOS + sanhook 的推荐写法）

```ipxe
#!ipxe
set base ${base}
set initiator-iqn iqn.YYYY-MM.com.example:target0:d1581
kernel ${base}/live/vmlinuz \
    fetch=${base}/live/filesystem.squashfs boot=live components \
    persistence persistence-label=mynas \
    live-config.nox11autologin \
    iscsi-persistence=on \
    console=tty0 console=ttyS0,115200n8
initrd ${base}/live/initrd.img
sanhook iscsi:<ISCSI_PORTAL_IP>::::iqn.YYYY-MM.com.example:target0
boot
```

要点：

- `iscsi-persistence=on` 走 iBFT：`iscsi_ibft` 读表 → `iscsistart -b`。表里 initiator IQN 由上面的
  `set initiator-iqn` 决定，必须与 targetcli ACL 一致。
- **删掉之前外部注入方案的 4 条 `initrd http://...` 注入行** —— 新 ISO 原生带工具，不再需要。
- 保留 `persistence persistence-label=mynas`；盘上要有 `persistence.conf`（`/ union`）。
- 去掉 `toram`（`fetch=` 本来下到 ramfs）、`ip=frommedia`（`9990-netbase.sh:38` 会跳过静态 IP 配置）。
- 若 iBFT 读不到（UEFI 常见），改用显式模式：
  ```
  iscsi-persistence=explicit \
  iscsi-persistence-target=iqn.YYYY-MM.com.example:target0 \
  iscsi-persistence-initiator=iqn.YYYY-MM.com.example:target0:d1581 \
  iscsi-persistence-portal=<ISCSI_PORTAL_IP>
  ```

## 5. 为什么不会影响其它开关

| 保证 | 实现 |
|---|---|
| 不碰参数解析 | 组件自己读 `/proc/cmdline`，**不改 `9990-cmdline-old`**，与 `persistence-fsck`、`persistence-encryption`、`toram` 等参数零耦合 |
| 不碰原生 iSCSI 路径 | `iscsi=` / `netboot=iscsi` 分支（`9990-mount-iscsi.sh::do_iscsi()`）保持原样，那条是「从 iSCSI 盘启动整个系统」，与 `fetch=` 互斥 |
| 不覆盖任何 live-boot 函数/变量 | 组件只定义 `Iscsi_persistence_*` 函数；变量全部 `ISCSI_PERSIST_*` 前缀 |
| 注入点双重守卫 | `command -v Iscsi_persistence_attach` + 组件内部「无标记立即 return」 |
| 失败不阻断启动 | 登录失败只 `log_warning_msg`，继续启动（只是没有 persistence），不 `panic` |
| 未启用时不增大启动开销 | 未设置标记时连 `modprobe` 都不执行 |

## 6. 构建与验证

```bash
cd /data/mynas_build
make                        # 或既有构建流程；会 lb clean + config + build
```

构建后逐项确认（**不改生产模板也能验**）：

```bash
I=/data/mynas_build/binary/live/initrd.img

# 1) 工具与模块在 initrd 里
lsinitramfs "$I" | grep -Ei 'iscsistart|libopeniscsiusr|iscsi_ibft|iscsi_tcp'

# 2) 新组件被 /usr/bin/live-boot 的 ????-* glob 收录
lsinitramfs "$I" | grep '9991-iscsi-persistence.sh'

# 3) 9990-main.sh 里只有两行注入，且位置正确
D=/tmp/check-initrd; rm -rf "$D"; mkdir -p "$D"; unmkinitramfs "$I" "$D"
grep -n -B2 -A2 'iscsi-persistence-hook-injected' "$D"/usr/lib/live/boot/9990-main.sh
grep -n -E 'do_netmount|iscsi-persistence-hook-injected|Verify_checksums|mount_images_in_directory' \
    "$D"/usr/lib/live/boot/9990-main.sh
sh -n "$D"/usr/lib/live/boot/9990-main.sh
sh -n "$D"/usr/lib/live/boot/9991-iscsi-persistence.sh
```

启动验收（guest 内）：

```bash
mount | grep persistence
ls /run/live/persistence/
touch /root/PERSIST_TEST && reboot      # 重启后文件仍在 => / union 真生效
dmesg | grep -i iscsi
```

## 7. 回滚

- 临时关闭：从 kernel 行去掉 `iscsi-persistence=...` 即可，**无需重新构建**。
- 彻底移除：删掉本文 3 个文件 + `config/hooks/live/` 里注入标记对应的那两行（或 `lb clean` 后重建）。
  构建期备份在 chroot 的 `/usr/lib/live/9990-main.sh.iscsi-persistence.orig`（故意放在 `boot/` 外，
  避免被 `????-*` glob 误 source）。

## 8. 已知限制 / 坑

1. **UEFI 的 iBFT 走 EFI table**，Linux `iscsi_ibft` 未必读得到 → BIOS 优先；UEFI 用 `explicit`。
2. `demo_mode_write_protect=1` 仍在 eq_share target 上；用 `blockdev --getro /dev/sdX` 确认为 0。
3. iSCSI 会话由内核 `iscsi_tcp` 维护，能跨 `switch_root`；但 initramfs 阶段若二次配网
   （`ip=frommedia` / `ip=dhcp` 与 fetch 并列）可能断链，见第 4 节。
4. **换 ISO / 换内核必须重新构建**：`9991-` 组件与补丁版 `9990-main.sh` 是随 initrd 发布的。
5. `persistence-media=removable` 会排除 iSCSI 盘（`removable=0`），别加。
6. 顺带发现（**未修改**）：现有 `0099-persistence-fsck.hook.chroot` 用的 `PERSISTENCE_FSK_OFF` /
   `_FORCE` / `_READONLY` 三个变量，在 `9990-cmdline-old` 里**没有解析分支**，全 chroot grep 不到赋值。
   也就是说它的 `persistence-fsck=off|readonly|force` 开关目前是空操作，永远走 `fsck -p`。
   这与本次改动无关，但如果要让那个开关真正生效，需要单独补一段参数解析。
