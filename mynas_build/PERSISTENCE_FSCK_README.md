# Persistence 分区 FSCK 检查功能

## 概述
在 ISO 启动挂载 persistence 分区之前，自动进行文件系统检查，防止因文件系统损坏导致的数据问题。

## 工作原理
通过 live-build hook `0099-persistence-fsck.hook.chroot` 在构建时修改 `live-boot` 的 `mount_persistence_media()` 函数，在 mount 之前插入 fsck 检查逻辑。

### 执行流程
```
ISO 启动 → live-boot → 9990-overlay.sh → Do_Overlay() → get_custom_mounts()
    → mount_persistence_media() → [fsck 检查] → mount
```

## 支持的文件系统
- **ext2/ext3/ext4**: 使用 `fsck` 命令
  - 默认模式: `fsck -p` (自动修复可安全修复的错误)
  - 强制模式: `fsck -f -y` (强制检查并自动修复所有错误)
  - 只读模式: `fsck -n` (仅检查，不修复)
  
- **xfs**: 使用 `xfs_repair -n` (只读检查，需要 `persistence-fsck=force` 才运行)

- **bcachefs**: 使用 `bcachefs check` (需要 bcachefs-tools 已安装)

## 内核命令行参数

### 启用/禁用 fsck
```
persistence-fsck=off          完全禁用 fsck 检查（默认启用）
```

### 检查模式
```
persistence-fsck=auto         默认行为：自动修复严重错误 (fsck -p)
persistence-fsck=readonly     只读检查：不自动修复任何错误 (fsck -n)
persistence-fsck=force        强制检查：即使文件系统标记为干净也检查 (fsck -f -y)
```

### 示例
```
# 默认自动修复
append boot=live components persistence persistence-label=mynas

# 禁用 fsck
append boot=live components persistence persistence-label=mynas persistence-fsck=off

# 只读检查模式
append boot=live components persistence persistence-label=mynas persistence-fsck=readonly

# 强制检查模式
append boot=live components persistence persistence-label=mynas persistence-fsck=force
```

## 故障处理
如果 fsck 发现错误但 `persistence-fsck` 不为 `force`，系统会：
1. 记录警告信息：`Warning: fsck failed on <device> (result=<code>), attempting read-only mount`
2. 将 persistence 分区以 **只读模式** 挂载
3. 系统继续启动，但无法写入持久化数据

如果 fsck 成功，分区以 **读写模式** 正常挂载。

## 构建验证

### 1. 确认 hook 文件存在
```bash
ls -la /data/mynas_build/config/hooks/live/0099-persistence-fsck.hook.chroot
```

### 2. 构建 ISO
```bash
cd /data/mynas_build
make
```

### 3. 验证 initramfs 内容
构建完成后，检查 initrd.img 中是否包含修改后的脚本：
```bash
# 解压 initrd.img 验证
cd /data/mynas_build/binary/isolinux/
zcat initrd.img | cpio -idmv 2>/dev/null
grep -A5 "persistence-fsck" usr/lib/live/boot/9990-misc-helpers.sh
```

## 安全注意事项
1. fsck 检查可能导致启动时间增加（尤其是大分区）
2. 对于 XFS 文件系统，`xfs_repair -n` 只读检查不会修改数据
3. `fsck -p` 模式会安全地自动修复错误，不会导致数据丢失
4. 建议在生产环境首次使用时先在测试环境验证

## 故障排除

### 启动时看不到 fsck 输出
- 检查内核命令行是否正确传递了 `persistence-fsck` 参数
- 检查 `boot.log` 文件（位于 initramfs 中）获取详细信息
- 如果使用了 `quiet` 参数，fsck 输出可能被抑制

### fsck 失败导致无法启动
- 使用 `persistence-fsck=readonly` 模式只读检查
- 或使用 `persistence-fsck=off` 禁用检查紧急情况下启动
- 修复文件系统后可重新挂载为读写模式

### 如何手动修复
```bash
# 在启动后手动运行 fsck
sudo fsck -y /dev/sdXN  # 替换为实际的 persistence 分区设备

# 或者使用只读模式检查
sudo fsck -n /dev/sdXN
```
