#!/bin/bash
SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 注意: mirrors 目录当前不存在, 该调用会失败; 原脚本无 set -e 故静默继续。
# 保留原行为不擅自删除, 仅在缺失时显式告警。
if [ -x "$SCRIPTDIR/../mirrors/update.sh" ]; then
    "$SCRIPTDIR/../mirrors/update.sh"
else
    echo "[warn] mirrors/update.sh 不存在, 跳过镜像源更新" >&2
fi
"$SCRIPTDIR/watch_kernel.sh" 6.18 compile_kernel

# =============================================================================
# layer6 分层 live ISO 一键编排（追加段）
# -----------------------------------------------------------------------------
# 设计原则（第一性原理 + 对抗式审查）:
#   * 无条件执行: 不依赖 watch_kernel 是否真编译, 始终用 config/packages.chroot
#     下最新 deb 重打分层 ISO, 保证"手动跑一次必产出 ISO"。
#   * 失败即停: 子 shell set -euo pipefail, 任一阶段非零整体退出。
#   * 幂等可断点续跑: 00 自带 skip; 02 快照 rm 后 cp -al 重建; 30 清 staging 重建;
#     bridge 用 cp -f。重复执行安全。
#   * 前置守卫: layer6 不生成老链路资产(chroot/binary/deb), 缺失即明确报错,
#     不做隐式假设。
#   * KVER 动态化: 以 chroot/lib/modules 实际目录为事实来源自动发现并 export 给子脚本,
#     内核升级无需改脚本; 同时断言 linux-image deb 版本与之一致。
# 复刻自已验证成功序列(见 layer6/logs 时间线 12-06 09:03~11:09)。
# 环境开关:
#   SKIP_QEMU=1   跳过末尾 QEMU 启动验证
# =============================================================================
build_layer6_iso() (
    set -euo pipefail

    ROOT=/data/mynas_build
    L6=$ROOT/layer6
    L6S=$L6/scripts
    PC=$ROOT/config/packages.chroot          # 老链路 deb 产物落点
    CHROOT_FULL=$ROOT/chroot                 # 03/03b ground-truth(nvidia/bcachefs ko)
    BINARY=$ROOT/binary                      # 30 引导资产 + 源 initrd
    TS=$(date '+%Y%m%d_%H%M%S')
    LOGDIR=$L6/logs
    MASTER_LOG=$LOGDIR/auto-layer6-$TS.log
    mkdir -p "$LOGDIR"

    log(){ echo "[layer6] $*"; }
    die(){ echo "[layer6][FATAL] $*" >&2; exit 1; }
    # run_step <阶段名> <命令...> : 阶段化执行 + 双写主日志, 失败即停
    run_step(){ local name=$1; shift; log "==> $name";
        echo "===== $name @ $(date '+%F %T') =====" >>"$MASTER_LOG";
        "$@" 2>&1 | tee -a "$MASTER_LOG"; }

    # KVER 动态发现(必须在 log/die 定义之后): 以老链路 chroot 实际模块目录为唯一
    # 事实来源(03/03b 从此取 ko), 内核升级自动跟随。要求模块目录唯一, 歧义即失败而非猜。
    MOD_DIRS=( "$CHROOT_FULL"/lib/modules/*/ )
    [ "${#MOD_DIRS[@]}" -ge 1 ] || die "chroot 无模块目录: $CHROOT_FULL/lib/modules (需先 lb build)"
    [ "${#MOD_DIRS[@]}" -eq 1 ] || die "chroot 模块目录不唯一: ${MOD_DIRS[*]}, 无法确定 KVER"
    EXPECT_KVER=$(basename "${MOD_DIRS[0]}")
    export KVER="$EXPECT_KVER"               # 统一注入 01/03/03b/30 子脚本
    log "动态内核版本 KVER=$EXPECT_KVER"

    log "主日志: $MASTER_LOG"

    # ---- 前置守卫: 老链路资产必须齐备(layer6 不负责生成) ----
    log "前置资产检查"
    [ -d "$CHROOT_FULL/lib/modules/$EXPECT_KVER" ] || die "缺老链路 chroot 模块目录: $CHROOT_FULL/lib/modules/$EXPECT_KVER (需先 lb build)"
    [ -d "$BINARY/live" ] || die "缺引导资产 $BINARY/live (需先 lb build)"
    KDEB_SRC=$(ls "$PC"/linux-image-${EXPECT_KVER}_*.deb 2>/dev/null | head -1)
    BDEB_SRC=$(ls "$PC"/bcachefs-tools_*_amd64.deb 2>/dev/null | head -1)
    [ -n "$KDEB_SRC" ] || die "缺内核 deb: $PC/linux-image-${EXPECT_KVER}_*.deb"
    [ -n "$BDEB_SRC" ] || die "缺 bcachefs-tools deb: $PC/bcachefs-tools_*_amd64.deb"
    log "内核 deb : $(basename "$KDEB_SRC")"
    log "bcachefs : $(basename "$BDEB_SRC")"

    # KVER 一致性断言: 实际 deb 必须匹配被编排脚本的硬编码期望
    case "$(basename "$KDEB_SRC")" in
        linux-image-${EXPECT_KVER}_*) ;;
        *) die "内核 deb 版本与脚本硬编码 $EXPECT_KVER 不符, 请先同步 03/03b/30 脚本 KVER";;
    esac

    # ---- Bridge A: 内核 deb -> base.chroot/opt/local-debs (01 脚本硬依赖) ----
    log "Bridge A: 内核 deb -> base.chroot/opt/local-debs (先清旧内核 deb, 防升级残留)"
    mkdir -p "$L6/build/base.chroot/opt/local-debs"
    rm -f "$L6/build/base.chroot/opt/local-debs"/linux-image-*.deb
    cp -f "$KDEB_SRC" "$L6/build/base.chroot/opt/local-debs/"

    # ---- Bridge B: bcachefs-tools deb -> build/debs-fs (03b 硬依赖) ----
    log "Bridge B: bcachefs-tools deb -> build/debs-fs"
    mkdir -p "$L6/build/debs-fs"
    cp -f "$BDEB_SRC" "$L6/build/debs-fs/"

    # ---- 阶段 00/01: debootstrap minbase + base 白名单/内核/locale ----
    run_step "00 debootstrap base"        bash "$L6S/00-debootstrap-base.sh"
    run_step "01 build base (含内核/locale)" bash "$L6S/01-build-base.sh"

    # ---- 阶段 02: 三个 apt 功能层(层名 + layer-defs 包清单, DRY) ----
    run_step "02 func layer 02-fs-module" bash "$L6S/02-build-func-layer.sh" 02-fs-module \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/02-fs-module.pkgs")
    run_step "02 func layer 04-x-org"     bash "$L6S/02-build-func-layer.sh" 04-x-org \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/04-x-org.pkgs")
    run_step "02 func layer 05-virt"      bash "$L6S/02-build-func-layer.sh" 05-virt \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/05-virt.pkgs")
    run_step "02 func layer 07-kiosk"     bash "$L6S/02-build-func-layer.sh" 07-kiosk \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/07-kiosk.pkgs")
    run_step "02 func layer 08-tbook-hw"  bash "$L6S/02-build-func-layer.sh" 08-tbook-hw \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/08-tbook-hw.pkgs")
    run_step "02 func layer 09-audio"     bash "$L6S/02-build-func-layer.sh" 09-audio \
        $(grep -vE '^\s*#|^\s*$' "$L6/build/layer-defs/09-audio.pkgs")

    # ---- 阶段 04: docker 层(脚本自读 06-docker.pkgs + 自配 docker 源) ----
    run_step "04 docker 层"               bash "$L6S/04-build-docker-layer.sh"

    # ---- 阶段 06: 统一重提取, 应用 multiarch(:amd64.list) + usrmerge 修复 ----
    # 实测必要步骤: snap-02 有 665 个 :amd64.list(普通 .list 仅 279), 不重提取会静默丢库;
    # docker 的 usrmerge /lib->/usr/lib 冲突也在此 remap 修复。对全部 apt 功能层幂等重建。
    # 顺序硬约束: 必须在手工层(03/03b)之前! 因本步对每个 apt 层 rm -rf OUT 重建,
    # 若 03b 先跑, 其追加进 02 层的 bcachefs.ko/工具会被整组删除(违反软件完整性)。
    run_step "06 reextract (multiarch/usrmerge 修复)" \
        bash "$L6S/06-reextract-layers.sh" 02-fs-module 04-x-org 05-virt 06-docker 07-kiosk 08-tbook-hw 09-audio

    # ---- 阶段 03/03b: 手工层, 置于所有 reextract 之后 ----
    # 03 nvidia OUT 独立(03-x-driver), reextract 不触及; 03b 仅 mkdir/cp -a 无 rm, 幂等,
    # 把 bcachefs 手工文件追加进"已 reextract 修复"的 02-fs-module, 不会被后续步骤清除。
    run_step "03 nvidia x-driver 手工层"  bash "$L6S/03-build-nvidia-layer.sh"
    run_step "03b bcachefs 加入 02 层"    bash "$L6S/03b-add-bcachefs.sh"
    run_step "03c kiosk overlay 加入 07 层" bash "$L6S/03c-add-kiosk-overlay.sh"
    run_step "03d tbook-hw overlay 加入 08 层" bash "$L6S/03d-add-tbook-hw-overlay.sh"
    run_step "03e audio overlay 加入 09 层"     bash "$L6S/03e-add-audio-overlay.sh"

    # ---- 阶段 30: 组装 ISO(内部已调 10-pack-squashfs + 20-inject-initrd, 勿重复) ----
    run_step "30 build layered ISO"       bash "$L6S/30-build-iso.sh"

    # 精确按当前 KVER 选择产物, 不用通配 head -1(旧版本 ISO 字典序可能抢先导致选错/报错 sha256)
    ISO="$L6/dist/mynas-layert6-${EXPECT_KVER}-amd64.hybrid.iso"
    [ -f "$ISO" ] || die "ISO 未生成: $ISO"
    log "产物: $ISO ($(du -h "$ISO" | cut -f1))"
    log "sha256: $(cat "$ISO.sha256")"

    # ---- 阶段 40: QEMU OVMF32 启动验证(可 SKIP_QEMU=1 跳过) ----
    if [ "${SKIP_QEMU:-0}" = "1" ]; then
        log "SKIP_QEMU=1, 跳过 QEMU 验证"
    elif [ ! -f /usr/share/OVMF/OVMF32_CODE_4M.fd ]; then
        log "[warn] 缺 OVMF32_CODE_4M.fd, 跳过 QEMU 验证(产物未做启动自检)"
    else
        run_step "40 QEMU verify (auto profile)" bash "$L6S/40-verify.sh" "$ISO" auto
    fi

    log "全部完成。ISO: $ISO"
)

build_layer6_iso
