#!/bin/bash
# 07-kiosk: 由 kiosk-gui.service 以 user(live-config 默认)用户调用，启动 X + openbox + chromium 全屏。
set -u
# 确保配置可读
[ -f /etc/kiosk/kiosk.conf ] && . /etc/kiosk/kiosk.conf
: "${HA_URL:=about:blank}"
export HA_URL CHROMIUM_EXTRA
# user home 已由 live-config 创建；startx 执行 ~/.xsession（来自 /etc/skel）
# 不用 -nocursor: 第一版靠 USB 鼠标配置 WiFi, 需可见指针
exec startx /home/user/.xsession
