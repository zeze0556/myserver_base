#!/bin/bash
# 08-tbook-hw: Tbook 10S 纯无线联网。实测芯片 Broadcom AP6212(BCM43430A1) SDIO -> brcmfmac。
# 读 /etc/tbook-hw/wifi.conf，wpa_supplicant(nl80211) 认证 + dhclient。
# 持久化：wifi.conf 可由 persistence 分区同路径覆盖；toram 下直接改文件重启失效。
set -u
CONF=/etc/tbook-hw/wifi.conf
LOG(){ echo "[tbook-wifi] $*"; }
[ -f "$CONF" ] || { LOG "缺 $CONF（参考 wifi.conf.example），跳过"; sleep 20; exit 0; }
# shellcheck disable=SC1090
. "$CONF"
: "${SSID:?wifi.conf 未设 SSID}"

# --- 驱动加载兜底：主路径是 udev modalias + /etc/modules-load.d/tbook-wifi.conf，
#     此处再显式 modprobe 一次，防止自动加载时序问题导致 nl80211/cfg80211 缺失 ---
for m in sdhci_acpi brcmfmac; do
  if ! lsmod | awk '{print $1}' | grep -qx "$m"; then
    modprobe "$m" 2>/dev/null && LOG "modprobe $m 完成" || LOG "modprobe $m 失败"
  fi
done

# --- regulatory domain 修正(2026-12-12) ---
# 原厂 nvram 为 ccode=ALL，brcmfmac 会把 phy 落到 country 99 (world regulatory)，
# 表现为扫描结果少/12-13 信道不可用/受限功率；必须在 cfg80211 就绪后显式设 CN。
# 可用 wifi.conf 的 REGDOMAIN 覆盖（默认 CN，配合 regulatory.db 生效）。
: "${REGDOMAIN:=CN}"
if command -v iw >/dev/null 2>&1; then
  iw reg set "$REGDOMAIN" && LOG "regulatory domain -> $REGDOMAIN" || LOG "iw reg set $REGDOMAIN 失败"
else
  LOG "iw 不可用，无法设置 regulatory domain"
fi

# 等待 SDIO 枚举 + brcmfmac 固件加载，最多 15s
IFACE=""
for i in $(seq 1 15); do
  for d in /sys/class/net/*/wireless; do
    [ -e "$d" ] && { IFACE=$(basename "$(dirname "$d")"); break 2; }
  done
  sleep 1
done
if [ -z "$IFACE" ]; then
  LOG "未发现无线网卡，输出诊断："
  LOG "已加载模块: $(lsmod | awk '{print $1}' | grep -E 'brcm|cfg80211|sdhci|mmc' | tr '\n' ' ')"
  LOG "brcm/sdhci 相关 dmesg:"
  dmesg 2>/dev/null | grep -iE 'brcm|sdio|sdhci|mmc|firmware' | tail -15 | sed 's/^/[dmesg] /' >&2
  LOG "固件目录内容: $(ls /usr/lib/firmware/brcm/brcmfmac43430* 2>/dev/null | tr '\n' ' ')"
  sleep 20; exit 1
fi
LOG "使用接口 $IFACE 连接 $SSID"

rfkill unblock wifi 2>/dev/null || true
ip link set "$IFACE" up
WPACFG=$(mktemp)
wpa_passphrase "$SSID" "$PSK" > "$WPACFG"
# 前台 wpa_supplicant 转后台，等待关联
wpa_supplicant -B -i "$IFACE" -c "$WPACFG" -D nl80211
for i in $(seq 1 20); do
  iw dev "$IFACE" link 2>/dev/null | grep -q "Connected" && break
  sleep 1
done
dhclient -v "$IFACE"
LOG "联网完成: $(ip -4 addr show "$IFACE" | awk '/inet/{print $2}')"
