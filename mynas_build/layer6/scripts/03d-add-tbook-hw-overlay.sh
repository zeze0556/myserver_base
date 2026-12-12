#!/bin/bash
# =============================================================================
# 03d-add-tbook-hw-overlay.sh — 把 Tbook 10S 板级手工固件/无线服务合并进
# 08-tbook-hw 层。必须在 02-build-func-layer 08-tbook-hw 与 06-reextract 之后
# 运行（06 会 rm -rf 重建 apt 层，手工文件会被清掉），与 03b/03c 同模式：
# 仅 mkdir/cp -a，幂等。同时 enable tbook-wifi 单元（.wants 软链，等价
# systemctl enable）。GUI/kiosk 服务不在本层，且默认不 enable（手动拉起）。
#
# regulatory domain 修正(2026-12-12)：原厂 nvram 是 ccode=ALL，启动脚本原先未设
# regdomain，导致 phy 落 country 99。tbook-wifi.sh 在 cfg80211 就绪后 iw reg set CN
# （可用 wifi.conf REGDOMAIN 覆盖）即可纠正，实测 country CN 生效。
# 重要教训(2026-12-12)：不要提供 brcmfmac43430a0-sdio.clm_blob！曾把 43430 的 blob
# 软链成 a0 名，内核 clmload 返回 -52 → brcmf_attach failed → wlan0 消失。
# 本脚本显式断言该软链不存在，防回归。
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
OUT=$ROOT6/layers-src/08-tbook-hw
OV=$ROOT6/tbook-hw-overlay
[ -d "$OUT" ] || { echo "E: $OUT 不存在, 先跑 02-build-func-layer 08-tbook-hw"; exit 1; }
[ -d "$OV" ]  || { echo "E: tbook-hw-overlay 缺失"; exit 1; }

echo "[*] 合并 tbook-hw-overlay -> 08-tbook-hw (cp -a 保留权限/软链)"
cp -a "$OV"/. "$OUT"/

# 板级固件自检（缺失立即失败，避免静默产出无固件的层）
for f in \
  usr/lib/firmware/silead/mssl1680.fw \
  usr/lib/firmware/brcm/brcmfmac43430a0-sdio.txt \
  usr/lib/firmware/brcm/BCM43430A1.hcd ; do
  [ -s "$OUT/$f" ] || { echo "E: 板级固件缺失 $f"; exit 1; }
done
# GSLX 魔数校验（触摸固件必须是 Linux silead 驱动的新格式）
[ "$(head -c4 "$OUT/usr/lib/firmware/silead/mssl1680.fw")" = "GSLX" ] \
  || { echo "E: mssl1680.fw 魔数非 GSLX"; exit 1; }
# 固件命名策略(2026-12-11): 只用内核请求的通用原始名 brcmfmac43430a0-sdio.*，
# 不放 DMI 后缀名(如 .TECLAST-TbooK 10 S)；驱动找不到 DMI 名会自动回退通用名。
# 原厂 nvram 必须已转 LF（不能残留 Windows CRLF）
if grep -q $'\r' "$OUT/usr/lib/firmware/brcm/brcmfmac43430a0-sdio.txt"; then
  echo "E: nvram 仍含 CRLF"; exit 1
fi
# 禁止 brcmfmac43430a0-sdio.clm_blob(2026-12-12)：43430 的 CLM blob 与 BCM43430A0
# 不兼容，clmload -52 会让 brcmf_attach 失败、wlan0 消失。regdomain 只靠 iw reg set。
CLM=$OUT/usr/lib/firmware/brcm/brcmfmac43430a0-sdio.clm_blob
[ ! -e "$CLM" ] && [ ! -L "$CLM" ] || { echo "E: 禁止的 clm_blob 存在: $CLM"; exit 1; }
# 模块显式加载配置 + 联网脚本（nl80211 not found 兜底链）
[ -s "$OUT/etc/modules-load.d/tbook-wifi.conf" ] || { echo "E: modules-load.d/tbook-wifi.conf 缺失"; exit 1; }
[ -x "$OUT/opt/tbook-hw/tbook-wifi.sh" ] || { echo "E: tbook-wifi.sh 缺失或不可执行"; exit 1; }
grep -q 'modprobe' "$OUT/opt/tbook-hw/tbook-wifi.sh" || { echo "E: tbook-wifi.sh 缺 modprobe 兜底"; exit 1; }
grep -q 'iw reg set' "$OUT/opt/tbook-hw/tbook-wifi.sh" || { echo "E: tbook-wifi.sh 缺 iw reg set regdomain 修正"; exit 1; }
# regulatory.db symlink(cfg80211 查无后缀名, Debian alternatives 在层提取时丢失)
for t in regulatory.db regulatory.db.p7s; do
  lk="$OUT/usr/lib/firmware/$t"
  [ -L "$lk" ] || { echo "E: 缺 $t symlink"; exit 1; }
  [ -e "$OUT/usr/lib/firmware/$(readlink "$lk")" ] || { echo "E: $t symlink 目标缺失"; exit 1; }
done
echo "[+] 板级固件自检通过 (GSLX / LF-nvram / NO-clm_blob / regdomain) + 模块加载/联网脚本就位"

# enable tbook-wifi（纯文本联网，无 GUI 依赖，开机自启）
WANTS=$OUT/etc/systemd/system/multi-user.target.wants
mkdir -p "$WANTS"
ln -sf ../tbook-wifi.service "$WANTS/tbook-wifi.service"

echo "[+] 08-tbook-hw 手工配置注入完成: $(find "$OUT" -type f | wc -l) 文件"
