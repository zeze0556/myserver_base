#!/bin/bash
# 09-audio: 在 openbox 会话里确保 PipeWire 音频栈运行。
# 两条路径双保险:
#   A) systemd --user 会话可用时(libpam-systemd 已装): 用 user 服务管理
#   B) startx 精简会话无 user manager 时: 直接拉起守护进程
# 幂等: 已在运行则跳过。ES8316 路由由 alsa-ucm-conf 的 bytcht-es8316 profile 自动配置。
set -u
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null || true

start_manual(){
  command -v pipewire >/dev/null || return 0
  pgrep -x pipewire      >/dev/null 2>&1 || { pipewire >/dev/null 2>&1 & }
  pgrep -x wireplumber   >/dev/null 2>&1 || { wireplumber >/dev/null 2>&1 & }
  pgrep -x pipewire-pulse >/dev/null 2>&1 || { pipewire-pulse >/dev/null 2>&1 & }
}

if systemctl --user status >/dev/null 2>&1; then
  # user systemd 在跑: 由 default.target.wants 软链自动起, 这里仅确保并兜底
  systemctl --user start pipewire pipewire-pulse wireplumber 2>/dev/null || start_manual
else
  start_manual
fi
# 给守护进程一点时间建立 socket(浏览器/播放器随后连接)
sleep 1
exit 0
