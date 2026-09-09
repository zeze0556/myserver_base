#!/bin/bash
set -x
cmd=${1:-"build"}
CURDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export PATH="/root/.cargo/bin:$PATH"

linux_dir="./linux"
bcachefs_tools="./bcachefs-tools"

KERNEL_VERSION="v6.18"
TOOLS_VERSION="master"
#"v1.36.1"
LOCALVERSION="-rix"
#LOCALVERSION="-generic"
#KERNEL_SOURCE="https://evilpiepirate.org/git/bcachefs.git"
KERNEL_SOURCE="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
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
    cd ..
}

function init_kernel_source() {
    cd $CURDIR
    if [ ! -d "$linux_dir" ]; then
        git clone $KERNEL_SOURCE "$linux_dir" -b $KERNEL_VERSION
    fi
    cd "$linux_dir" || return 1
    rm -rf *
    git reset --hard
    git pull origin $KERNEL_VERSION
}

function try_init_kernel_source() {
    COUNT=0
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

    make M=/tmp/virtual-module modules LLVM=1 LOCALVERSION=$LOCALVERSION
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
    . dkms/dkms.conf
    #PACKAGE_NAME="bcachefs"
    #PACKAGE_VERSION="v1.39.4-39-g42cb08fe01fa"
    cp -a debian/bcachefs-kernel-dkms/usr/src/${PACKAGE_NAME}-${PACKAGE_VERSION} out/dkms/
    cd "out/dkms/${PACKAGE_NAME}-${PACKAGE_VERSION}"
    make -C "$KERNEL_SRC" M=$PWD modules LLVM=1 LOCALVERSION=$LOCALVERSION

    if [ -f "src/fs/bcachefs/bcachefs.ko" ]; then
        zstd --ultra -22 -o "src/fs/bcachefs/bcachefs.ko.zst" "src/fs/bcachefs/bcachefs.ko"
        cp -rf "src/fs/bcachefs/bcachefs.ko.zst" $CURDIR/bcachefs.ko.zst
        cp -rf "src/fs/bcachefs/bcachefs.ko" $CURDIR/bcachefs.ko
        echo "  完成: src/fs/bcachefs/bcachefs.ko.zst"
    else
        echo "[错误] 模块编译失败"
        exit 1
    fi
}

function build_tools() {
    cd $CURDIR
    cd $bcachefs_tools
    echo "build_tools start"
    #. "/root/.cargo/env"
    rm -rf *
    git reset --hard
    cargo vendor
    NOT_INSTALLED_FILE="debian/not-installed"
    mkdir -p debian
    cat >"$NOT_INSTALLED_FILE" <<EOF
usr/sbin/fsck.fuse.bcachefs
usr/sbin/mkfs.fuse.bcachefs
usr/sbin/mount.fuse.bcachefs
usr/local/libexec/bcachefsck_all
usr/share/bash-completion/completions/bcachefs
usr/lib/systemd/system/bcachefs-wait-devices@.service
usr/lib/systemd/system-generators/bcachefs-mount-generator
EOF

    # 5. 执行编译构建
    echo "==> Building bcachefs-tools deb package..."
    make CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu deb

    build_module

    #cd $CURDIR
    #./build_bcachefs_tools.sh
    #rm -rf .cargo
    #git apply ../fix_rust.patch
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

function build() {
    build_kernel
    build_tools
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
    mkdir -p ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    cp -rf bcachefs.ko.zst ../config/includes.chroot/usr/lib/modules/${KERNELRELEASE}/updates/dkms/
    #mkdir -p ../config/includes.chroot/usr/src
    #cp -rf bcachefs-tools/debian/bcachefs-kernel-dkms/usr/src ../config/includes.chroot/usr/
    #bcachefs-kernel-dkms_*_amd64.deb
}

function clean_deb() {
    rm -rf *.deb *.build *.buildinfo *.changes *.tar.gz *.dsc perf bcachefs.ko.zst bcachefs.ko
}

get_args $@

shift
$cmd
