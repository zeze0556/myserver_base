# live-build: rc-local 之后修复 LIO backstore（opt-out hook）

> 部署目标：`mynas-sys-dev:/data/mynas_build/config`
> 日期：2026-11-14　关联：iPXE `1d704039` / eq_share LIO backstore 重启后丢失

## 1. 解决的问题

`eq_share` 本身就是**这套 live ISO 启动的系统**（实测 `/` 为 overlay、
`lowerdir=/run/live/rootfs/filesystem.squashfs`、`live-config.service` active、
`boot=live ... persistence-label=mynas`）。

开机时序（2026-11-13 journal）暴露了 LIO backstore 丢失的根因：

| 时间 | 事件 |
|---|---|
| `09:00:27` | `local-fs.target` 达成 |
| `09:00:35` | `rc-local.service` 与 `rtslib-fb-targetctl.service` 并行启动 |
| `09:00:35` | `Could not create StorageObject d1581: [Errno 2] No such file or directory, skipped`（LUN0 / MappedLUN0 级联 skip） |
| `09:00:35` | `Finished rtslib-fb-targetctl.service` —— **status=0** |
| `09:02:45` | `mnt-backup.mount` 才 Active |

`/mnt/backup` 是 bcachefs 多设备池、**不在 fstab**，由 ISO 自带的
`/etc/rc.local` → `/app/scripts/auto_start.sh` → `bcachefs mount ... /mnt/backup` 挂载。
`saveconfig.json` 里的 `fileio/d1581` 指向 `/mnt/backup/ipxe_diskimg/d1581.img`，
因此打包版 unit 的 `After=local-fs.target` 完全不够。

`rtslib 2.1.76` 的 `restore()` 默认 `abort_on_error=False`，只
`errors.append(err + ", skipped")` 后 `continue`；`targetctl` 不置非零退出码
→ systemd 显示成功但盘没了。这正是「服务看上去正常」的原因。

另有一层自毁：backstore 缺失时若再执行 `targetcli saveconfig`，残缺配置会写回
`saveconfig.json`，下次连尝试都不做（20:40 的 856B 快照 vs 完整的 6593B）。

## 2. 分层：构建期 hook ≠ 运行期 unit

live-build 的 `.hook.chroot` 只在**构建 ISO 时**在 chroot 里执行，不可能「在开机时的
`rc-local.service` 之后运行」。所以拆成两层：

- **构建期**：`hooks/normal/0611-*.hook.chroot` 只做 `systemctl enable`
  （照抄项目已有 `0610-enable_force-umount-live.hook.chroot` 的写法）。
- **运行期**：`includes.chroot` 里的 systemd unit / drop-in / 脚本，在 live 系统开机时
  排到 `rc-local.service` 之后。

`includes.chroot` 先于 `chroot_hooks` 拷贝（见 `ISCSI_PERSISTENCE_README.md`
对 `/usr/lib/live/build/chroot:51-52` 的核实），所以 enable 时 unit 已就位。

## 3. 文件清单

| 本地文件（`lb-lio-backstore-restore/`） | 部署到 `mynas-sys-dev:/data/mynas_build/` | 作用 |
|---|---|---|
| `etc/systemd/system/rtslib-fb-targetctl.service.d/10-after-rc-local.conf` | `config/includes.chroot/etc/systemd/system/rtslib-fb-targetctl.service.d/10-after-rc-local.conf` | **主修**：给打包版 unit 加 `After=rc-local.service`，让**第一次** restore 就等到 bcachefs 挂载完成。drop-in，不改 `/lib` 的 unit、包升级不覆盖 |
| `etc/systemd/system/lio-backstore-restore.service` | `config/includes.chroot/etc/systemd/system/lio-backstore-restore.service` | **保险**：`After=rc-local.service rtslib-fb-targetctl.service` + `ConditionPathExists=saveconfig.json` 的后置 oneshot unit |
| `usr/local/sbin/lio-backstore-restore.sh` | `config/includes.chroot/usr/local/sbin/lio-backstore-restore.sh` | 幂等自检/补救：从 json 动态读 backstore 与 dev，等待可读，按需 `targetctl restore`，事后校验 |
| `hooks/normal/0611-enable-lio-backstore-restore.hook.chroot` | `config/hooks/normal/0611-enable-lio-backstore-restore.hook.chroot` | 构建期 `systemctl enable`（不执行任何 LIO 命令） |
| `README.md`（本文件） | `LIO_BACKSTORE_RESTORE_README.md`（`/data/mynas_build/` 根，与另两份 README 同级） | 说明文档 |

**不改** `config/package-lists/live.list.chroot`：`targetcli-fb`、`open-iscsi`、
`python3`（rtslib 依赖）、`logger`(util-linux) 都已具备；`chroot/lib/systemd/system/rtslib-fb-targetctl.service`
已确认存在且内容与 eq_share 一致。

## 4. 零副作用设计（独立开关）

脚本从 `/proc/cmdline` 读独立标记，**不影响任何其他启动参数**：

| 参数 | 行为 |
|---|---|
| `lio-backstore-restore=off`（或 `0/no/false/disabled`） | 完全不动作 |
| **未设置 / `auto`（默认）** | 自检；backstore 齐全就立刻退出，**不执行 `targetctl restore`**（避免 `clear` 断会话） |
| `lio-backstore-restore=force` | 无条件等待 dev 可读后 restore |
| `lio-backstore-restore-timeout=N` | 等待 backing 文件的秒数，默认 300 |

其它保证：

- 没有 `saveconfig.json` / 没有 `storage_objects` / `configfs` 未挂载 → 立即退出；
  unit 还有 `ConditionPathExists`，普通机器连脚本都不跑。
- backstore 路径**从 json 动态读取**，不硬编码 `/mnt/backup` 或 `d1581`。
- 等待超时只报错、**不执行 restore**（`restore` 会 clear 现有配置，宁可不修也不弄坏）。
- 事后强制校验 configfs，把 rtslib 的静默 `skipped` 变成可见的 failed unit。
- **从不调用 `saveconfig`**，杜绝残缺配置写回；从不格式化/写入 backing 镜像。

## 5. 验证

构建期（写完后即可查）：

```bash
cd /data/mynas_build
ls -l config/includes.chroot/etc/systemd/system/rtslib-fb-targetctl.service.d/
bash -n config/includes.chroot/usr/local/sbin/lio-backstore-restore.sh
sh -n config/hooks/normal/0611-enable-lio-backstore-restore.hook.chroot
# 可选：在已建好的 chroot 里验证 unit 能被 enable
systemctl --root=/data/mynas_build/chroot enable lio-backstore-restore.service 2>&1 | head
```

重新构建 ISO 后，用新 ISO 启动的机器：

```bash
systemctl is-enabled lio-backstore-restore.service        # enabled
systemctl show lio-backstore-restore.service -p After     # 含 rc-local.service
systemctl show rtslib-fb-targetctl.service -p After      # 含 rc-local.service
systemctl status lio-backstore-restore.service --no-pager
journalctl -u lio-backstore-restore.service --no-pager    # 期望 "all backstores already present, no action"
journalctl -u rtslib-fb-targetctl.service --no-pager      # 不应再出现 "Could not create StorageObject"
targetcli ls | grep -E 'fileio|d1581|lun0|mapped_lun'
```

## 6. 部署与风险边界

- **必须重新构建 ISO 才生效**：eq_share 当前跑的是 `vmlinuz-6.18.55-rix`，
  构建源已是 `6.18.63-rix`；换 ISO 重启后新 unit 才存在。
- **persistence overlay 遮蔽**：eq_share 的 `/` 是 overlay，
  `upperdir=/run/live/persistence/sdf2/rw`。若之前在 persistence 层手工建过同名
  `rtslib-fb-targetctl.service.d/` 或 `lio-backstore-restore.service`，会遮住
  squashfs 里的新文件 —— 目前 eq_share 上该 drop-in 目录不存在（`NO_DROPIN_DIR`），
  换 ISO 前请确认没有新增同名文件。
- **不要在生产直接 `systemctl restart rtslib-fb-targetctl.service`**：
  `ExecStop=targetctl clear` 会清空全部 LIO 配置并断开所有 iSCSI 会话。
- 本 hook **只解决「iPXE 能拿到 LUN / `1d704039` 消失」**；
  live ISO 的 iSCSI persistence（initramfs 阶段 `iscsi-persistence=on`）是另一套 hook，
  两者互不干扰、标记独立。
- 不改动 `live-boot` / `initramfs` 逻辑，`all_chroot_update-initramfs.chroot` 保持原样。
