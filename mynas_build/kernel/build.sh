#!/bin/bash
#set -euo pipefail
set -x
cmd=${1:-"build"}
CURDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export PATH="/root/.cargo/bin:$PATH"

linux_dir="./linux"
bcachefs_tools="./bcachefs-tools"
it87_dir="./it87"
# NVIDIA 闭源驱动 OOT 内核模块（由 NVIDIA-Linux-*.run 解包得到，非 git）。
# 只使用源码完整的 kernel/ 分支：kernel-open/ 仅含 common/，缺少 5 个模块源码，无法编译。
nvidia_dir="./nvidia/nvidia_src/kernel"
NVIDIA_DRIVER_VERSION="580.178.04"

KERNEL_VERSION="v6.18"
TOOLS_VERSION="master"
#"v1.36.1"
LOCALVERSION="-rix"
#LOCALVERSION="-generic"
#KERNEL_SOURCE="https://evilpiepirate.org/git/bcachefs.git"
#KERNEL_SOURCE="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
#KERNEL_SOURCE="https://mirrors.tuna.tsinghua.edu.cn/git/linux-stable.git"
KERNEL_SOURCE="../mirrors/linux-stable.git"
CONFIG_FILE="../config"
MAX_RETRIES=5
export DEB_BUILD_OPTIONS=noautodbgsym
export CC=clang BCACHEFS_DKMS=1 BCACHEFS_RUST=1
. "/root/.cargo/env"

function get_args() {
    for arg in "$@"; do
        case $arg in
        --kernel_source=*)
            KERNEL_SOURCE="${arg#*=}"
            ;;
        --kernel_version=*)
            KERNEL_VERSION="${arg#*=}"
            ;;
        --tools_version=*)
            TOOLS_VERSION="${arg#*=}"
            ;;
        --local_version=*)
            LOCALVERSION="${arg#*=}"
            ;;
        --config=*)
            CONFIG_FILE="${arg#*=}"
            ;;
        ?)
            echo "unknow argument"
            exit 1
            ;;
        esac
    done
}

function init_source() {
    try_init_kernel_source
    init_bcachefs_tools_source
    echo "last=$?"
    init_it87_source
}

function init_bcachefs_tools_source() {
    cd $CURDIR
    if [ ! -d "$bcachefs_tools" ]; then
        git clone https://evilpiepirate.org/git/bcachefs-tools.git "$bcachefs_tools" -b $TOOLS_VERSION
    fi
    cd "$bcachefs_tools" || exit 1
    rm -rf *
    git reset --hard
    git pull origin $TOOLS_VERSION
    # fix_cargo_verbose_quiet_conflict.patch 已废弃：上游 2026-12 重构移除了
    # 带 -q 的 fs.o 规则；残余 `cargo run -q` 不在 wrapper 注入 --verbose 的
    # 子命令清单（build/rustc/doc/test/bench/install/clean）内，无冲突。
    # 相关修复见 build_tools() 中的 fix_rust/fix_debian_cargo_wrapper 补丁。
    cd ..
}

function init_it87_source() {
    cd $CURDIR
    if [ ! -d "$it87_dir" ]; then
        git clone --depth 1 https://github.com/a1wong/it87 "$it87_dir"
    fi
    cd "$it87_dir" || return 1
    git reset --hard
    git pull origin master
    cd ..
}
function init_kernel_source() {
    cd $CURDIR
    cd "$linux_dir" || return 1
    git pull origin $KERNEL_VERSION
}

function try_init_kernel_source() {
    COUNT=0
    cd $CURDIR
    if [ ! -d "$linux_dir" ]; then
        git clone $KERNEL_SOURCE "$linux_dir" -b $KERNEL_VERSION
    fi
    cd "$linux_dir" || return 1
    rm -rf *
    git reset --hard
    while [ $COUNT -lt $MAX_RETRIES ]; do
        if init_kernel_source; then
            echo "git pull 成功 ✔️"
            break
        else
            echo "git pull 失败 ❌"
            COUNT=$((COUNT + 1))
            if [ $COUNT -lt $MAX_RETRIES ]; then
                echo "等待 5 秒后重试..."
                sleep 5
            fi
        fi
    done
    cp ../config ./.config
    #make distclean
}

function build_kernel() {
    cd $CURDIR
    cd $linux_dir
    rm -rf *
    git reset --hard
    cp ../config ./.config
    make LLVM=1 rustavailable
    yes "" | make LLVM=1 oldconfig
    cp -rf .config ../config_$KERNEL_VERSION
    #fakeroot debian/rules binary
    make -j 4 deb-pkg LOCALVERSION=$LOCALVERSION LLVM=1
    cd tools/perf && make LLVM=1 && cp -rf perf $CURDIR/
}

function prepare_kernel() {
    cd $CURDIR
    cd $linux_dir
    # Ensure the kernel is configured before preparing/building modules.
    # build_module needs modules_prepare and the crc/raid6/lz4/zstd/crypto
    # helper modules' exported symbols present in Module.symvers.
    if [ ! -f ".config" ]; then
        cp ../config .config
        yes "" | make LLVM=1 oldconfig
    fi
    make modules_prepare -j4 LLVM=1 LOCALVERSION=$LOCALVERSION
    mkdir -p /tmp/virtual-module
    cat >/tmp/virtual-module/Makefile <<'EOF'
obj-m := virtual.o
virtual-y :=
EOF

    cat >/tmp/virtual-module/virtual.c <<'EOF'
#include <linux/module.h>
MODULE_LICENSE("GPL");
EOF

    #make M=/tmp/virtual-module modules LLVM=1 LOCALVERSION=$LOCALVERSION
    make M=lib/crc modules LLVM=1 LOCALVERSION=$LOCALVERSION
    make M=lib/raid6 modules LLVM=1 LOCALVERSION=$LOCALVERSION
    make M=lib/lz4 modules LLVM=1 LOCALVERSION=$LOCALVERSION
    make M=crypto modules LLVM=1 LOCALVERSION=$LOCALVERSION
    make M=lib/zstd modules LLVM=1 LOCALVERSION=$LOCALVERSION
    echo "  完成"

}

# 设置 dkms 环境
setup_dkms() {
    echo "[步骤 4] 设置 DKMS 环境..."
    cd $CURDIR
    cd $bcachefs_tools
    rm -rf out
    mkdir -p out/dkms/src/fs
    cp -a debian/bcachefs-kernel-dkms/usr/src out/dkms/src/fs/bcachefs/
    echo "  完成"
}

# 编译模块
build_module() {
    echo "[步骤 5] 编译内核模块..."
    cd $CURDIR
    cd $bcachefs_tools
    KERNEL_SRC=$CURDIR/$linux_dir
    rm -rf out
    mkdir -p out/dkms/bcachefs
    # dkms/dkms.conf is a generated (untracked) file and is not a reliable
    # source of PACKAGE_NAME/PACKAGE_VERSION here (build_tools wipes it with
    # `rm -rf *`). Instead glob the DKMS source tree staged by `make deb`
    # (debian/bcachefs-kernel-dkms.install ships usr/src/bcachefs-*).
    DKMS_SRC=$(ls -d debian/bcachefs-kernel-dkms/usr/src/bcachefs-* 2>/dev/null | head -1)
    if [ -z "$DKMS_SRC" ]; then
        echo "[错误] 未找到 DKMS 源码目录 debian/bcachefs-kernel-dkms/usr/src/bcachefs-*"
        exit 1
    fi
    cp -a "$DKMS_SRC" out/dkms/
    DKMS_NAME=$(basename "$DKMS_SRC")
    cd "out/dkms/$DKMS_NAME"
    make -C "$KERNEL_SRC" M=$PWD modules LLVM=1 LOCALVERSION=$LOCALVERSION

    if [ -f "src/fs/bcachefs/bcachefs.ko" ]; then
        rm -rf "src/fs/bcachefs/bcachefs.ko.zst"
        zstd --ultra -22 -o "src/fs/bcachefs/bcachefs.ko.zst" "src/fs/bcachefs/bcachefs.ko"
        cp -rf "src/fs/bcachefs/bcachefs.ko.zst" $CURDIR/bcachefs.ko.zst
        cp -rf "src/fs/bcachefs/bcachefs.ko" $CURDIR/bcachefs.ko
        echo "  完成: src/fs/bcachefs/bcachefs.ko.zst"
    else
        echo "[错误] 模块编译失败"
        exit 1
    fi
}

function build_it87_module() {
    echo "[步骤 6] 编译 it87 增强版模块..."
    cd $CURDIR
    cd $it87_dir
    make -C $CURDIR/$linux_dir M=$PWD modules LLVM=1 LOCALVERSION=$LOCALVERSION 2>/dev/null
    if [ -f "it87.ko" ]; then
        rm -rf "it87.ko.zst"
        zstd --ultra -22 -o "it87.ko.zst" "it87.ko"
        cp -rf "it87.ko.zst" $CURDIR/it87.ko.zst
        cp -rf "it87.ko" $CURDIR/it87.ko
        echo "  完成: it87.ko.zst"
    else
        echo "[错误] it87 模块编译失败"
        exit 1
    fi
}

# 编译 NVIDIA OOT 内核模块（闭源 kernel/ 完整分支，非 kernel-open/）。
# 前置条件：build_kernel 已成功（deb-pkg 编译过整棵内核树，Module.symvers 齐全），
# 且 prepare_kernel 的 modules_prepare 已就绪。必须显式传 LOCALVERSION，
# 否则内核无 git tag 时 setlocalversion 兜底成 "6.18.58+"，与主内核 "6.18.58-rix" 不匹配。
function build_nvidia_module() {
    echo "[步骤 7] 编译 NVIDIA OOT 内核模块..."
    cd "$CURDIR"
    if [ ! -d "$nvidia_dir" ]; then
        cd nvidia && bash NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION}.run -x && mv NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION} nvidia_src
        cd $CURDIR
        #echo "[错误] NVIDIA 内核源码目录不存在: $nvidia_dir"
        #echo "       请先用 NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION}.run -x 解包到 nvidia/nvidia_src"
        #exit 1
    fi
    cd "$nvidia_dir"
    KERNEL_SRC="$CURDIR/$linux_dir"
    # 清理上一轮的 OOT 产物与 conftest，保证可重复构建
    find . -maxdepth 1 \( -name "*.ko" -o -name "*.o" -o -name "*.mod" \
                          -o -name "*.mod.c" -o -name "*.mod.o" \) -delete
    rm -rf conftest
    # 与 bcachefs/it87 一致：显式传 LLVM=1 与 LOCALVERSION，针对已编译好的内核树构建。
    # LLVM=1 选中与主内核相同的 clang-19；IGNORE_CC_MISMATCH 仅抑制 clang 版本字符串
    # 格式差异（"19.1.7 (3+b1), Debian LLD" vs "19.1.7 (3+b1)"）导致的良性告警，二者实为同一编译器。
    IGNORE_CC_MISMATCH=1 \
    make SYSSRC="$KERNEL_SRC" SYSOUT="$KERNEL_SRC" \
         ARCH=x86_64 LLVM=1 LOCALVERSION="$LOCALVERSION" modules -j"$(nproc)"

    local nv_mods="nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem"
    local m vermagic
    for m in $nv_mods; do
        if [ ! -f "${m}.ko" ]; then
            echo "[错误] NVIDIA 模块编译失败: ${m}.ko 未生成"
            exit 1
        fi
        # 对抗式校验：vermagic 必须与主内核 LOCALVERSION 一致，杜绝 6.18.x+ 漂移
        vermagic=$(modinfo "${m}.ko" 2>/dev/null | awk '/^vermagic:/{print $2}')
        echo "  ${m}.ko vermagic=${vermagic}"
        case "$vermagic" in
            *"${LOCALVERSION}") : ;;
            *) echo "[错误] ${m}.ko vermagic '${vermagic}' 与主内核后缀 '${LOCALVERSION}' 不匹配"
               exit 1 ;;
        esac
        rm -f "${m}.ko.zst"
        zstd --ultra -22 -o "${m}.ko.zst" "${m}.ko"
        cp -f "${m}.ko.zst" "$CURDIR/"
        cp -f "${m}.ko" "$CURDIR/"
    done
    echo "  完成: nvidia 5 模块 (驱动 ${NVIDIA_DRIVER_VERSION}, vermagic 后缀 ${LOCALVERSION})"
}

function build_tools() {
    cd $CURDIR
    cd $bcachefs_tools
    echo "build_tools start"
    #. "/root/.cargo/env"
    rm -rf *
    git reset --hard
    # 上游 ae48136d0 (2026-12-10) 移除 debian/rules 的 prepare-debian 钩子（上游
    # package-ci 用自定义 cargo shim 让 prepare-debian 变 no-op）。我们仍走发行版
    # 真实 cargo wrapper（CARGO_HOME=debian/cargo_home 时强制要求 config.toml），
    # 故由 fix_debian_cargo_wrapper.patch 恢复 override_dh_auto_configure 钩子，
    # 在 debuild 上下文内生成指向 vendor/ 的 config.toml（rustflags 与
    # dpkg-buildflags 一致）。fix_cargo_verbose_quiet_conflict.patch 已随上游
    # 移除 fs.o 规则而过时（残余 cargo run -q 不走 wrapper 的 --verbose 注入），
    # 不再应用。补丁应用失败必须中止构建（fail-closed），不得带病继续。
    git apply ../fix_rust.patch || { echo "[错误] fix_rust.patch 应用失败，中止构建"; exit 1; }
    git apply ../fix_debian_cargo_wrapper.patch || { echo "[错误] fix_debian_cargo_wrapper.patch 应用失败，中止构建"; exit 1; }
    # DKMS 阶段 dkms-install 内部二次 cargo vendor 必须走真实 cargo 缓存
    # （/root/.cargo，无 crates-io->directory(vendor) source replacement），
    # 否则报 bitfield-struct 缺失并裁剪 vendor（2026-12-15 根因）。
    git apply ../fix_dkms_vendor.patch || { echo "[错误] fix_dkms_vendor.patch 应用失败，中止构建"; exit 1; }
    export BCACHEFS_REAL_CARGO_HOME=/root/.cargo
    # Vendor all dependencies, including the [patch.crates-io] git dependency
    # `fuser` (koverstreet/fuser, branch destroy-before-reply). The Debian cargo
    # wrapper's `prepare-debian vendor` only emits crates-io -> dh-cargo-registry
    # (directory = vendor) and omits the git source replacement; under the
    # Debian --frozen build cargo would otherwise try to clone fuser from GitHub.
    # We capture cargo vendor's source-replacement config (the block beginning at
    # the first `[source` line) and rewrite every `vendored-sources` reference to
    # `dh-cargo-registry`. This yields a self-contained config valid in BOTH
    # build contexts:
    #   * package build: Debian's debian/cargo_home/config.toml already defines
    #     dh-cargo-registry -> vendor; cargo merges the identical definition and
    #     the git source resolves offline.
    #   * out-of-tree kernel module build (build_module): no Debian config is
    #     present, so our dh-cargo-registry -> vendor (relative to the project)
    #     supplies the source and the git source resolves offline.
    # (Defining vendored-sources separately would collide with dh-cargo-registry,
    # because cargo forbids two sources sharing the same vendor directory.)
    mkdir -p .cargo
    cargo vendor > /tmp/cargo_vendor_cfg.txt 2>"$CURDIR/cargo_vendor.stderr.log" \
        || { echo "[错误] cargo vendor 失败，见 cargo_vendor.stderr.log，中止构建"; exit 1; }
    # fail-closed 校验 vendor 完整性：install_dkms 阶段 src/fs(bcachefs-kernel)
    # 依赖 bitfield-struct 等，vendor 缺 crate 会在 debuild 后期才暴露（2026-12-15
    # 实测：部分失败仅 vendor 98/216 个仍带病继续，死于 dkms-install）。
    for crate in bitfield-struct clap zeroize; do
        ls -d vendor/$crate >/dev/null 2>&1 \
            || { echo "[错误] cargo vendor 缺少关键 crate: $crate（vendor=$(ls vendor | wc -l)个），中止构建"; exit 1; }
    done
    # Keep the COMPLETE upstream .cargo/config.toml and append only the vendor
    # [source] block. Since 599f613db (2026-10-30) upstream ships
    # [env] RUSTC_BOOTSTRAP="bcachefs_kernel": a crate-scoped bootstrap letting
    # fs/ use #![feature(...)] on a stable rustc. Overwriting this file dropped
    # [env] -> error[E0554] in make deb (2026-11-07). The old compensating
    # re-append block never ran: '^[env]' is a character class, not a literal.
    # git reset --hard above already restored HEAD; checkout is an idempotent
    # guard so the append always starts from a clean upstream file.
    git checkout -- .cargo/config.toml
    printf '\n' >> .cargo/config.toml
    awk '/^\[source/{f=1} f' /tmp/cargo_vendor_cfg.txt | sed -e 's/vendored-sources/dh-cargo-registry/g' >> .cargo/config.toml
    NOT_INSTALLED_FILE="debian/not-installed"
    mkdir -p debian
    # 仅 usr/local/libexec/bcachefsck_all 仍需抑制打包：上游 commit 5862ca9f0
    # ("kill systemd integration", 2025-09-17) 已将其整体移除，当前 make deb
    # 不再生成该文件，故无法打包、需保留在 not-installed 以免 dh_usrlocal/dh_missing 报错。
    # 其余 6 项（fuse 软链、bash 补全、systemd service/generator）当前已由 make deb
    # 实际装入 bcachefs-tools 包（见 debian/.debhelper/generated/.../installed-by-dh_install
    # 与 dpkg-deb -c 校验），已从 not-installed 解放。
    cat >"$NOT_INSTALLED_FILE" <<EOF
usr/local/libexec/bcachefsck_all
EOF

    # usr/local/libexec/bcachefsck_all
    # 5. 执行编译构建
    echo "==> Building bcachefs-tools deb package..."
    sed -i "s/debuild -us -uc -nc -b -i -I/debuild -d -us -uc -nc -b -i -I/" Makefile
    make CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu deb

    # Extract DKMS source from the .deb — make deb stages it in debian/tmp/ then
    # cleans the build tree.  We need debian/bcachefs-kernel-dkms/usr/src/... in-tree
    # for build_module().
    DEB_FILE=$(ls -1 /data/mynas_build/kernel/bcachefs-kernel-dkms_*.deb 2>/dev/null | tail -1)
    if [ -n "$DEB_FILE" ]; then
        echo "==> Extracting DKMS source from $DEB_FILE ..."
        mkdir -p debian/bcachefs-kernel-dkms
        dpkg-deb -x "$DEB_FILE" debian/bcachefs-kernel-dkms/
    else
        echo "[警告] 未找到 bcachefs-kernel-dkms .deb，DKMS 源码将不可用"
    fi

    # Prepare the kernel tree (configure + modules_prepare + helper modules) so
    # the out-of-tree bcachefs module can compile against it and yield ko.zst.
    prepare_kernel

    build_module

    #cd $CURDIR
    #./build_bcachefs_tools.sh
    #rm -rf .cargo
    #
    #/usr/share/cargo/bin/cargo vendor
    #cat >debian/not-installed <<EOF
    #usr/#sbin/fsck.fuse.bcachefs
    #usr/#sbin/mkfs.fuse.bcachefs
    #usr/#sbin/mount.fuse.bcachefs
    #usr/#local/libexec/bcachefsck_all
    #usr/#share/bash-completion/completions/bcachefs
    #usr/#lib/systemd/system/bcachefs-wait-devices@.service
    #EOF
    #make CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu deb
    #echo "build_tools over"
    #deb
    #debuild -us -uc -nc -b -i -I -d
}

# ---- 工具链版本固定（防御 bcachefs 上游 issue#1：DKMS 用未锁定的发行版 bindgen
#       现生成 Rust 绑定，导致 task_struct/cred 偏移与内核不符、uid/gid 损坏）----
# 我们的构建是「内核与 OOT 模块同源、同一套 rustup 工具链」，且 ISO 分发预编译 .ko，
# 天然规避该问题；但工具链此前无锁定文件，rustup update 会让版本静默漂移。
# 这里 fail-closed 校验：版本不符直接中止，强制人工确认，绝不带病构建。
PINNED_RUSTC_VERSION="1.99.1"
PINNED_BINDGEN_VERSION="0.72.1"
PINNED_CLANG_MAJOR="19"

verify_toolchain() {
    echo "[工具链] 校验 Rust/bindgen/clang 版本固定 ..."
    local rustc_ver bindgen_ver clang_maj
    rustc_ver=$(rustc --version 2>/dev/null | awk '{print $2}')
    bindgen_ver=$(bindgen --version 2>/dev/null | awk '{print $2}')
    clang_maj=$(clang --version 2>/dev/null | sed -n '1s/.*version \([0-9][0-9]*\).*/\1/p')

    echo "  rustc=${rustc_ver:-MISSING} (要求 ${PINNED_RUSTC_VERSION})"
    echo "  bindgen=${bindgen_ver:-MISSING} (要求 ${PINNED_BINDGEN_VERSION})"
    echo "  clang major=${clang_maj:-MISSING} (要求 ${PINNED_CLANG_MAJOR})"

    local fail=0
    [ "$rustc_ver" = "$PINNED_RUSTC_VERSION" ]     || { echo "[工具链][错误] rustc 版本漂移"; fail=1; }
    [ "$bindgen_ver" = "$PINNED_BINDGEN_VERSION" ] || { echo "[工具链][错误] bindgen 版本漂移"; fail=1; }
    [ "$clang_maj" = "$PINNED_CLANG_MAJOR" ]       || { echo "[工具链][错误] clang 主版本漂移"; fail=1; }

    if [ "$fail" -ne 0 ]; then
        cat <<EOF
[工具链][中止] 工具链版本与已验证基线不一致，拒绝构建（防止 bcachefs bindgen 布局回归）。
  已验证基线：rustc ${PINNED_RUSTC_VERSION} / bindgen ${PINNED_BINDGEN_VERSION} / clang-${PINNED_CLANG_MAJOR}
  恢复方式：
    rustup toolchain install ${PINNED_RUSTC_VERSION}-x86_64-unknown-linux-gnu
    rustup default ${PINNED_RUSTC_VERSION}-x86_64-unknown-linux-gnu
    # bindgen 为 /root/.cargo/bin 下独立二进制，需重装匹配版本：
    #   cargo install bindgen-cli --version ${PINNED_BINDGEN_VERSION}
    # clang 由 Debian 包固定：apt-get install clang-${PINNED_CLANG_MAJOR}
  如确认要升级基线，先重新做 cred 偏移一致性验证，再同步修改本脚本中的 PINNED_* 常量。
EOF
        exit 1
    fi
    echo "[工具链] 版本固定校验通过"
}

function build() {
    verify_toolchain

    # 严格顺序：先编译完整内核（deb-pkg 备齐 vmlinux/Module.symvers/modules_prepare 环境），
    # 内核成功后才编译外部 kmod：bcachefs-tools、it87、nvidia。
    build_kernel
    build_tools
    build_it87_module
    build_nvidia_module
}

function clean_kernel() {
    cd $CURDIR
    cd "$linux_dir" && make distclean
}

function clean_tools() {
    cd $CURDIR
    cd "$bcachefs_tools"
    rm -rf .cargo
    make clean
}

function clean() {
    clean_kernel
    clean_tools
}

function copy_deb() {
    #rm -rf *.deb
    #build
    cd $CURDIR
    #set -x
    eval "$(
        awk -F ':=' '
        /^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*:=/ {
            key=$1
            value=$2

            gsub(/^[ \t]+|[ \t]+$/, "", key)
            gsub(/^[ \t]+|[ \t]+$/, "", value)

            printf "%s=%s\n", key, value
        }
    ' "$linux_dir/debian/rules.vars"
    )"
    echo $KERNELRELEASE
    img=$(awk '{print $1}' $linux_dir/debian/image.files)
    header=$(awk '{print $1}' $linux_dir/debian/headers.files)
    libc=$(awk '{print $1}' $linux_dir/debian/libc-dev.files)
    bcachefs_ver=$(grep '^VERSION=' $bcachefs_tools/Makefile | cut -d= -f2)
    rm -rf ../config/packages.chroot/*.deb ../config/includes.chroot/usr/src ../config/includes.chroot/usr/lib/modules
    cp -rf $img ../config/packages.chroot/
    cp -rf $header ../config/packages.chroot/
    cp -rf $libc ../config/packages.chroot/
    cp -rf perf ../config/includes.chroot/sbin/
    cp -rf bcachefs-tools_*_amd64.deb ../config/packages.chroot/
    cp -rf bcachefs-archive-keyring_*.deb ../config/packages.chroot/
    mkdir -p ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    cp -rf bcachefs.ko.zst ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    cp -rf it87.ko.zst ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    # NVIDIA OOT 模块（5 个），与 bcachefs/it87 同样放入 updates/dkms，配合用户态驱动加载
    local nv_mod
    for nv_mod in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem; do
        cp -rf "${nv_mod}.ko.zst" ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    done
    cp -rf nvidia/nvidia_src/nvidia-smi ../config/includes.chroot/usr/local/bin/
    # NVML 用户态库：nvidia-smi 动态需要 libnvidia-ml.so.1（NVML 不依赖 libcuda，
    # 设备节点 /dev/nvidiactl、/dev/nvidia0 由内核 nvidia 模块自动创建）。
    # 放 /usr/lib/x86_64-linux-gnu（NVIDIA 官方安装器标准位置，必在 ld.so.cache）；
    # /usr/local/lib 在 live 真机上未被 ldconfig 索引，nvidia-smi 会找不到库。
    mkdir -p ../config/includes.chroot/usr/lib/x86_64-linux-gnu/
    rm -f ../config/includes.chroot/usr/local/lib/libnvidia-ml.so \
          ../config/includes.chroot/usr/local/lib/libnvidia-ml.so.1 \
          ../config/includes.chroot/usr/local/lib/libnvidia-ml.so.${NVIDIA_DRIVER_VERSION}
    cp -f nvidia/nvidia_src/libnvidia-ml.so.${NVIDIA_DRIVER_VERSION} \
          ../config/includes.chroot/usr/lib/x86_64-linux-gnu/
    ln -sf libnvidia-ml.so.${NVIDIA_DRIVER_VERSION} \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1
    ln -sf libnvidia-ml.so.1 \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libnvidia-ml.so
    # CUDA 用户态库：nvidia-smi 运行时 dlopen libcuda.so.1（缺它则输出里没有
    # CUDA Version 一行）；后续容器/应用也需要它。与 NVML 同样放
    # /usr/lib/x86_64-linux-gnu（官方安装器标准位置，必在 ld.so.cache）。
    cp -f nvidia/nvidia_src/libcuda.so.${NVIDIA_DRIVER_VERSION} \
          ../config/includes.chroot/usr/lib/x86_64-linux-gnu/
    ln -sf libcuda.so.${NVIDIA_DRIVER_VERSION} \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libcuda.so.1
    ln -sf libcuda.so.1 \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libcuda.so
    # PTX JIT 编译器：libcuda 的运行时配套库（缺它时 CUDA 初始化报
    # "libnvidia-ptxjitcompiler.so.1: cannot open shared object file"）。
    cp -f nvidia/nvidia_src/libnvidia-ptxjitcompiler.so.${NVIDIA_DRIVER_VERSION} \
          ../config/includes.chroot/usr/lib/x86_64-linux-gnu/
    ln -sf libnvidia-ptxjitcompiler.so.${NVIDIA_DRIVER_VERSION} \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libnvidia-ptxjitcompiler.so.1
    ln -sf libnvidia-ptxjitcompiler.so.1 \
           ../config/includes.chroot/usr/lib/x86_64-linux-gnu/libnvidia-ptxjitcompiler.so
    # NVIDIA GSP 固件：内核 nvidia 模块 request_firmware 请求
    # /usr/lib/firmware/nvidia/<版本>/gsp_tu10x.bin 等（Turing/Ampere+ 必需，
    # 缺失时 dmesg 报 "Direct firmware load ... failed with error -2"）。
    # 注意 initramfs 阶段不加载 nvidia，无需同步进 initrd。
    mkdir -p ../config/includes.chroot/usr/lib/firmware/nvidia/${NVIDIA_DRIVER_VERSION}/
    cp -f nvidia/nvidia_src/firmware/gsp_tu10x.bin \
          nvidia/nvidia_src/firmware/gsp_ga10x.bin \
          ../config/includes.chroot/usr/lib/firmware/nvidia/${NVIDIA_DRIVER_VERSION}/
    cp -rf ../addon_packages/*.deb ../config/packages.chroot/
    #mkdir -p ../config/includes.chroot/usr/src
    #cp -rf bcachefs-tools/debian/bcachefs-kernel-dkms/usr/src ../config/includes.chroot/usr/
    #bcachefs-kernel-dkms_*_amd64.deb
}

function clean_deb() {
    rm -rf *.deb *.build *.buildinfo *.changes *.tar.gz *.dsc perf \
           bcachefs.ko.zst bcachefs.ko it87.ko.zst it87.ko \
           nvidia.ko nvidia.ko.zst nvidia-uvm.ko nvidia-uvm.ko.zst \
           nvidia-modeset.ko nvidia-modeset.ko.zst \
           nvidia-drm.ko nvidia-drm.ko.zst nvidia-peermem.ko nvidia-peermem.ko.zst
}

get_args $@

shift
$cmd
