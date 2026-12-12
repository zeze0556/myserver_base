#!/bin/sh
# mynas-depmod: live 多层系统在真实根(switch_root 后)后台重建模块索引。
# 仅功能层 updates/dkms 的 bcachefs/nvidia 需要(base 自带 modules.dep 不含它们)。
# 低优先级后台运行, 不阻塞 WiFi 等启动关键路径。
set -u
[ -d /lib/modules ] || exit 0
for kd in /lib/modules/*; do
  [ -d "$kd" ] || continue
  kv=$(basename "$kd")
  if ionice -c idle nice -n 19 depmod -a "$kv" 2>/dev/null; then
    echo "mynas-depmod: ok $kv ($(grep -c . "$kd/modules.dep" 2>/dev/null || echo 0) entries)"
  else
    echo "mynas-depmod: 警告 depmod 失败 $kv (不阻塞启动; base 模块仍可用)"
  fi
done
exit 0
