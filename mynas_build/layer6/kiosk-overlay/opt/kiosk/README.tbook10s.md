# Tbook 10S HA 墙面看板 — 07-kiosk 层使用说明

## 本层包含
- 无线联网栈：iw / wpasupplicant / rfkill / wireless-regdb
- 固件：firmware-realtek（含 rtl8723bs）、firmware-brcm80211
- 图形 kiosk：openbox + xinit + x11-xserver-utils + chromium（全屏）
- 自启服务：kiosk-wifi.service（联网）、kiosk-gui.service（X+浏览器）
- 依赖 xorg/mesa：由 04-x-org 层提供（kiosk profile 已自动包含）

## 首次启动（第一版：用 USB 鼠标，触摸待提取固件）
1. GRUB 菜单选「mynas 6layer - kiosk (Tbook 10S HA panel)」(热键 k)
2. 进系统后（live 用户 user，无密码自动登录），配置 WiFi：
     sudo cp /etc/kiosk/wifi.conf.example /etc/kiosk/wifi.conf
     sudo nano /etc/kiosk/wifi.conf      # 填 SSID / PSK
     sudo systemctl start kiosk-wifi
   验证：iw dev ; ip -4 addr ; ping -c2 你的网关
3. 配置 HA 地址：
     sudo nano /etc/kiosk/kiosk.conf      # 改 HA_URL
     sudo systemctl restart kiosk-gui
4. Chromium 即全屏打开看板；sudo systemctl status kiosk-gui 查日志

## 持久化（跨重启保存 WiFi 密码 / HA 地址）
- 本 ISO 是 toram 内存运行，直接改 /etc 重启会丢。
- 用 label=mynas 的 persistence 分区（见项目 PERSISTENCE 文档），
  把 /etc/kiosk/wifi.conf、/etc/kiosk/kiosk.conf 纳入持久化覆盖层即可。

## 触摸（社区无现成固件，需真机提取）
- 现状：silead.ko 驱动在内，但 /usr/lib/firmware/silead/ 无固件（见该目录 README）。
- 步骤：先用本版联网，把 Windows/原厂分区整盘备份到 NAS；
  定位 SileadTouch.sys / firmware.fw，用 gsl-firmware 的 fwtool.py 转换，
  按 dmesg 里 silead 请求的 firmware-name 放入 /usr/lib/firmware/silead/，
  再处理屏幕旋转与触摸坐标映射（xinput/libinput）。

## 电源
- .xsession 已 xset s off / -dpms / s noblank 禁黑屏。
- 长期插电注意电池鼓包风险，条件允许拆电池或做充电保护。

## 终端与调试
- kiosk profile 已 mask getty@tty1（tty1 让给 X）。
- 切文本终端：Ctrl+Alt+F2（按需 getty，user 无密码）；远程：ssh user@<平板IP>（openssh 在 base）。
