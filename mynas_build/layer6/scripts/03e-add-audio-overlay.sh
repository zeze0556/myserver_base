#!/bin/bash
# =============================================================================
# 03e-add-audio-overlay.sh — 把 PipeWire 音频栈的手工启动接线合并进 09-audio 层。
# 必须在 02-build-func-layer 09-audio 与 06-reextract 之后运行（同 03c/03d，
# reextract 会 rm -rf 重建 apt 层清掉手工文件）。仅 mkdir/cp -a，幂等。
# 接线双保险：
#   1) /etc/systemd/user/default.target.wants 软链 -> systemd-user 会话自启
#   2) /etc/xdg/openbox/autostart 调 /opt/audio/start-audio.sh -> startx 兜底
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
OUT=$ROOT6/layers-src/09-audio
OV=$ROOT6/audio-overlay
[ -d "$OUT" ] || { echo "E: $OUT 不存在, 先跑 02-build-func-layer 09-audio"; exit 1; }
[ -d "$OV" ]  || { echo "E: audio-overlay 缺失"; exit 1; }

echo "[*] 合并 audio-overlay -> 09-audio (cp -a 保留权限/软链)"
cp -a "$OV"/. "$OUT"/

# 关键组件自检（缺失立即失败，不静默产出坏层）
for f in \
  usr/bin/aplay usr/bin/arecord usr/bin/mpv \
  usr/lib/systemd/user/pipewire.service \
  usr/lib/systemd/user/wireplumber.service \
  usr/share/alsa/ucm2/Intel/bytcht-es8316/bytcht-es8316.conf \
  opt/audio/start-audio.sh ; do
  [ -e "$OUT/$f" ] || { echo "E: 音频组件缺失 $f"; exit 1; }
done
[ -x "$OUT/opt/audio/start-audio.sh" ] || { echo "E: start-audio.sh 不可执行"; exit 1; }

# ES8316 UCM profile 必备（扬声器/麦克风路由的事实来源）
grep -q 'es8316' "$OUT/usr/share/alsa/ucm2/Intel/bytcht-es8316/HiFi-Components.conf" \
  || { echo "E: bytcht-es8316 UCM 内容异常"; exit 1; }

# user 服务软链校验（相对路径必须解析到真实 unit）
W=$OUT/etc/systemd/user/default.target.wants
for s in pipewire.service pipewire-pulse.service wireplumber.service; do
  [ -L "$W/$s" ] || { echo "E: 缺 user wants 软链 $s"; exit 1; }
  tgt=$(readlink -f "$W/$s")
  [ -e "$tgt" ] || { echo "E: 软链 $s 悬空 -> $tgt"; exit 1; }
done
echo "[+] 音频组件 + ES8316 UCM + user 服务软链自检通过"
echo "[+] 09-audio 手工接线注入完成: $(find "$OUT" -type f | wc -l) 文件"
