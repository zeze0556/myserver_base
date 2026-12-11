#!/bin/bash
# =============================================================================
# 03c-add-kiosk-overlay.sh — 把 kiosk 手工配置(systemd 单元/skel/脚本/手动入口)
# 合并进 07-kiosk 层。必须在 06-reextract 之后运行(06 会 rm -rf 重建 apt 层,
# 手工文件会被清掉)，与 03b/03d 同模式：仅 mkdir/cp -a，幂等。
# 注意：本层不 enable 任何单元。开机停在 tty 文本登录，联网(08 层 tbook-wifi)
# 后由用户在 tty 手动运行 start-kiosk 拉起看板，符合"先联网后启动"。
#
# usrmerge 防护(2026-12-11): 功能层顶层不得出现真实 /lib|/bin|/sbin 目录,
# 否则 overlay 叠加时会遮蔽 01-base 的 /lib->usr/lib 符号链接, 导致启动后
# /lib 变空目录。任何落入顶层 lib/bin/sbin 的内容统一 remap 到 usr/ 下。
# =============================================================================
set -euo pipefail
ROOT6=/data/mynas_build/layer6
OUT=$ROOT6/layers-src/07-kiosk
OV=$ROOT6/kiosk-overlay
[ -d "$OUT" ] || { echo "E: $OUT 不存在, 先跑 02-build-func-layer 07-kiosk"; exit 1; }
[ -d "$OV" ]  || { echo "E: kiosk-overlay 缺失"; exit 1; }

echo "[*] 合并 kiosk-overlay -> 07-kiosk (cp -a 保留权限/软链)"
cp -a "$OV"/. "$OUT"/

# usrmerge 规范化: 顶层 lib/bin/sbin 的真实目录 -> remap 到 usr/ 下。
# base 层拥有 /lib /bin /sbin -> usr/* 符号链接, 功能层若带同名真实目录会遮蔽它。
for t in lib bin sbin lib64; do
  [ -e "$OUT/$t" ] || continue
  [ -L "$OUT/$t" ] && continue          # 符号链接是合法的(归 base), 跳过
  if [ -d "$OUT/$t" ]; then
    if [ -n "$(ls -A "$OUT/$t" 2>/dev/null)" ]; then
      echo "[!] usrmerge: remap /$t -> /usr/$t (避免遮蔽 base 符号链接)"
      mkdir -p "$OUT/usr/$t"
      cp -a "$OUT/$t"/. "$OUT/usr/$t"/
    fi
    rm -rf "$OUT/$t"
  fi
done

# 手动化自检：本层不得残留任何 multi-user.target.wants 自启软链
WANTS=$OUT/etc/systemd/system/multi-user.target.wants
if [ -e "$WANTS" ]; then
  echo "[!] 移除 kiosk 层遗留的自启软链(手动化要求):"; ls -1 "$WANTS" || true
  rm -rf "$WANTS"
fi

# 手动入口可执行检查
[ -x "$OUT/usr/local/bin/start-kiosk" ] || { echo "E: start-kiosk 缺失或不可执行"; exit 1; }

# usrmerge 硬断言: 打包前 07-kiosk 顶层绝不能有真实 lib/bin/sbin 目录
for t in lib bin sbin lib64; do
  if [ -d "$OUT/$t" ] && [ ! -L "$OUT/$t" ]; then
    echo "E: usrmerge 违规, $OUT/$t 仍为真实目录"; exit 1
  fi
done

echo "[+] 07-kiosk 手工配置注入完成(手动模式, 无自启): $(find "$OUT" -type f | wc -l) 文件"
