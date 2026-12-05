#!/bin/sh
# live-premount 钩子: 启动早期检测 NVIDIA GPU, 动态选择 live 分层模块(module)
#
# ── 两个实测得到的关键时序事实 ────────────────────────────────────────────
# (1) /init 主流程: mount_top -> mount_premount(本钩子) -> mountroot(Live)。
#     介质由 Live() 内 find_livefs 才挂载, 故本钩子运行时介质尚未挂载,
#     不能也无需读取 .module 文件, 只做 PCI 检测并产出模块名。
# (2) run_scripts 通过 `. ORDER` 执行, 而 ORDER 每行是 `/scripts/.../hook "$@"`
#     这种【完整路径=子进程】调用。子进程内 export 的变量【无法回传】主 shell。
#     正解是 initramfs-tools 官方的 /conf/param.conf 通道(参考 local-top/iscsi):
#     子进程把 `export VAR=...` 追加到 /conf/param.conf, ORDER 下一行
#     `[ -e /conf/param.conf ] && . /conf/param.conf` 在主 shell source 回来。
#
# ── 与 cmdline module= 的优先级(已核对 9990-cmdline-old) ──────────────────
#   Cmdline_old() 在更晚的 Live() 内执行:
#     * cmdline 含 module=xxx 时无条件 MODULE=xxx(覆盖本钩子), 即显式参数最高优先;
#     * 不含 module= 时仅在 `[ -z "$MODULE" ]` 才填默认 filesystem,
#       本钩子经 param.conf 已设值(非空), 故自动决策得以保留。
#
# 可调变量(经内核 cmdline 或上游环境注入):
#   GPU_FORCE_MODULE    强制模块名, 优先级最高(绕过检测)
#   GPU_NVIDIA_MODULE   检出 NVIDIA 时选用(默认 full)
#   GPU_FALLBACK_MODULE 未检出时选用(默认 base)
set -e

NV_MODULE="${GPU_NVIDIA_MODULE:-full}"
FB_MODULE="${GPU_FALLBACK_MODULE:-base}"
PARAM_CONF="${GPU_PARAM_CONF:-/conf/param.conf}"

log_gpu() { echo "gpu-detect: $*" >&2; }

# 经 param.conf 把决策回传主 shell(子进程 export 无效, 必须落盘 source)
publish_module() {
    local m="$1"
    mkdir -p "$(dirname "$PARAM_CONF")"
    # 幂等: 先剔除本钩子历史写入, 再追加, 避免重复行
    if [ -f "$PARAM_CONF" ]; then
        grep -v '^export MODULE=' "$PARAM_CONF" > "$PARAM_CONF.tmp" 2>/dev/null || true
        mv "$PARAM_CONF.tmp" "$PARAM_CONF"
    fi
    echo "export MODULE=$m" >> "$PARAM_CONF"
    MODULE="$m"; export MODULE   # 双保险: 若被 source 方式调用也成立
    log_gpu "published MODULE=$m -> $PARAM_CONF"
}

# 1) 强制覆盖优先
if [ -n "${GPU_FORCE_MODULE:-}" ]; then
    log_gpu "forced module=$GPU_FORCE_MODULE (skip detection)"
    publish_module "$GPU_FORCE_MODULE"
    return 0 2>/dev/null || exit 0
fi

# 2) 用户在 cmdline 显式指定 module= 时, 完全不介入(不写 param.conf)。
#    必要性: param.conf 会被各阶段 ORDER 反复 source, 若此处仍写入自动值,
#    会在 Cmdline_old 解析出显式 module= 之后又把它覆盖回去, 导致显式参数失效。
#    /proc/cmdline 在内核早期即可读, 空格分隔, 逐 token 精确匹配 module=。
for _tok in $(cat /proc/cmdline 2>/dev/null); do
    case "$_tok" in
        module=*)
            log_gpu "cmdline already specifies $_tok, defer to it (no param.conf write)"
            return 0 2>/dev/null || exit 0
            ;;
    esac
done

# 3) 扫描 PCI: vendor=0x10de(NVIDIA) 且显示类(0x0300 VGA / 0x0302 3D)
#    仅依赖内核早期必有的 /sys/bus/pci 与基础 shell, 不依赖 lspci。
HAS_NVIDIA=0
for dev in /sys/bus/pci/devices/*; do
    [ -r "$dev/vendor" ] || continue
    vend=$(cat "$dev/vendor" 2>/dev/null) || continue
    if [ "$vend" = "0x10de" ]; then
        cls=$(cat "$dev/class" 2>/dev/null)
        case "$cls" in
            0x0300*|0x0302*)
                HAS_NVIDIA=1
                log_gpu "found NVIDIA display device: $(basename "$dev") class=$cls"
                break
                ;;
        esac
    fi
done

# 4) 决策并经 param.conf 回传。.module 文件存在性由后续 setup_unionfs 兜底:
#    若 filesystem.${MODULE}.module 缺失, 它自动 glob 挂载全部 *.squashfs, 不会 panic。
if [ "$HAS_NVIDIA" = "1" ]; then
    publish_module "$NV_MODULE"
else
    log_gpu "no NVIDIA display device"
    publish_module "$FB_MODULE"
fi
