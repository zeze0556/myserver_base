#!/bin/bash
# 07-kiosk 会话脚本：轻量 WM + 禁屏保 + Chromium kiosk
. /etc/kiosk/kiosk.conf 2>/dev/null || true
: "${HA_URL:=about:blank}"
: "${CHROMIUM_EXTRA:=}"

openbox &
sleep 1
# 禁用息屏/DPMS/黑屏（墙面看板常亮）；失败不致命
xset s off 2>/dev/null || true
xset -dpms 2>/dev/null || true
xset s noblank 2>/dev/null || true

# 等网络就绪再开浏览器（最多 60s），避免离线错误页
for i in $(seq 1 30); do
  getent hosts "$(echo "$HA_URL" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')" >/dev/null 2>&1 && break
  sleep 2
done

exec chromium --kiosk --no-first-run --no-default-browser-check \
  --start-fullscreen --start-maximized --disable-translate \
  --password-store=basic --use-gl=egl \
  $CHROMIUM_EXTRA "$HA_URL"
