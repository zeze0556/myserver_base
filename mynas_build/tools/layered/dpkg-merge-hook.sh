#!/bin/sh
# live-bottom 钩子: 合并多个 squashfs 层的 dpkg 元数据
# 运行时机: live-boot 挂好 overlay 之后、switch_root 之前 (/scripts/live-bottom)
# 输入:
#   LAYER_ROOTS  各只读层挂载点, 高优先级在前, 空格分隔
#   ROOTMNT      overlay merged 根 (initramfs 中通常为 $rootmnt)
# 分类处理:
#   1. status / available : 段落级(空行分隔)按 Package 去重, 高层覆盖同名
#   2. diversions / statoverride 等行式文件 : 整行去重
#   3. info/ alternatives/ triggers/ 等其余目录树 : 文件级高层优先合并 (cp -n)
set -e

# 自动发现层(生产路径)。首选从 merged overlay 的 lowerdir 解析(权威顺序, 高层在前);
# lowerdir 各段即 /run/live/rootfs/<name> 只读层挂载点。失败再退回 glob。允许 LAYER_ROOTS 显式覆盖(测试)。
# initramfs live-bottom 中 merged 根: 优先环境变量 rootmnt(export 的 /root), 回退 /root
ROOTMNT="${ROOTMNT:-${rootmnt:-/root}}"
if [ -z "${LAYER_ROOTS:-}" ]; then
	# 来源1(首选): 从 merged overlay 的 lowerdir 解析, 冒号分隔即权威优先级顺序
	_ld=$(awk -v mp="$ROOTMNT" '$2==mp && $1=="overlay"{
		for(i=3;i<=NF;i++){
			if($i ~ /lowerdir=/){
				sv=$i
				sub(/.*lowerdir=/,"",sv)
				sub(/,(upperdir|workdir|...).*/,"",sv)
				print sv; exit
			}
		}
	}' /proc/mounts 2>/dev/null | head -1)
	if [ -n "$_ld" ]; then
		_oldifs="$IFS"; IFS=:
		for _d in $_ld; do LAYER_ROOTS="$LAYER_ROOTS $_d"; done
		IFS="$_oldifs"
	else
		# 来源2(兜底): lowerdir 解析失败才用 glob, 按 live-boot 排序语义(数字前缀大=高层)
		for _d in $(ls -d /run/live/rootfs/* 2>/dev/null | sort -r); do
			LAYER_ROOTS="$LAYER_ROOTS $_d"
		done
	fi
fi
# 路径净化: 去首尾斜杠(防 "/" 孤立根)、去空、去重(保序)、仅保留真实目录
_clean=""
for _d in $LAYER_ROOTS; do
	_d="${_d%/}"                      # 去尾斜杠: "/" -> ""
	[ -z "$_d" ] && continue          # 跳过空/孤立根
	[ -d "$_d" ] || continue          # 跳过不存在的路径
	case " $_clean " in *" $_d "*) :;; *) _clean="$_clean $_d";; esac
done
LAYER_ROOTS="$_clean"
LAYER_ROOTS="${LAYER_ROOTS:?no live rootfs layers found under /run/live/rootfs}"
ADMIN="var/lib/dpkg"

rev_layers() {  # 反转: 返回低优先级在前
	_r=""
	for _l in $LAYER_ROOTS; do _r="$_l $_r"; done
	echo "$_r"
}

# 1. 段落级合并 (status/available) —— 要求低层先、高层后, 高层后写覆盖
merge_paragraph_file() {
	_f="$1"
	_tmp="$ROOTMNT/$ADMIN/$_f.merged"
	: > "$_tmp"
	for layer in $(rev_layers); do
		[ -f "$layer/$ADMIN/$_f" ] || continue
		cat "$layer/$ADMIN/$_f"
		printf '\n'
	done | awk '
		BEGIN { RS=""; FS="\n" }
		{
			pkg=""
			for (i=1;i<=NF;i++) if ($i ~ /^Package:/) { pkg=$i; sub(/^Package:[[:space:]]*/,"",pkg); break }
			if (pkg!="") block[pkg]=$0
		}
		END { for (p in block) printf "%s\n\n", block[p] }
	' > "$_tmp"
	[ -s "$_tmp" ] && mv "$_tmp" "$ROOTMNT/$ADMIN/$_f" || rm -f "$_tmp"
}

# 2. 行式文件整行去重 (高层在前, 首次出现保留)
merge_line_file() {
	_f="$1"
	_tmp="$ROOTMNT/$ADMIN/$_f.merged"
	: > "$_tmp"
	for layer in $LAYER_ROOTS; do
		[ -f "$layer/$ADMIN/$_f" ] && cat "$layer/$ADMIN/$_f"
	done | awk 'NF && !seen[$0]++' > "$_tmp"
	[ -s "$_tmp" ] && mv "$_tmp" "$ROOTMNT/$ADMIN/$_f" || rm -f "$_tmp"
}

# 3. 目录树文件级合并, 高层优先 (cp -n 不覆盖已存在, 故高层先写)
merge_tree() {
	_rel="$1"   # 相对 ADMIN 的子目录, 如 info / alternatives / triggers
	mkdir -p "$ROOTMNT/$ADMIN/$_rel"
	for layer in $LAYER_ROOTS; do
		[ -d "$layer/$ADMIN/$_rel" ] || continue
		cp -an "$layer/$ADMIN/$_rel/." "$ROOTMNT/$ADMIN/$_rel/" 2>/dev/null || true
	done
}

merge_paragraph_file status
merge_paragraph_file available
merge_line_file diversions
merge_line_file statoverride
for sub in info alternatives triggers; do
	merge_tree "$sub"
done
# cmethopt/arch-native 等单值文件: 取最高优先级层的值
for f in cmethopt arch-native default-upgrade; do
	for layer in $LAYER_ROOTS; do
		if [ -f "$layer/$ADMIN/$f" ]; then
			mkdir -p "$ROOTMNT/$ADMIN"
			cp -a "$layer/$ADMIN/$f" "$ROOTMNT/$ADMIN/$f" 2>/dev/null || true
			break
		fi
	done
done
echo "dpkg metadata merge done -> $ROOTMNT/$ADMIN (layers: $LAYER_ROOTS)"

# ---- 内建自验证: 回读合并后 ROOTMNT 的真实 dpkg 状态, 输出控制台作为运行时硬证据 ----
_npkg=$(grep -c "^Package:" "$ROOTMNT/$ADMIN/status" 2>/dev/null || echo 0)
_nlist=$(find "$ROOTMNT/$ADMIN/info" -maxdepth 1 -name "*.list" 2>/dev/null | wc -l)
echo "dpkg-verify: status_packages=$_npkg info_list_files=$_nlist"
# 关键包版本: 纯 awk 从合并后的 status 提取(initramfs 无 dpkg-query)
for _p in openssh-server mynas-x-layer; do
	_v=$(awk -v pkg="$_p" '
		/^Package: /{cur=$2}
		/^Version: / && cur==pkg {print $2; exit}
	' "$ROOTMNT/$ADMIN/status" 2>/dev/null)
	[ -n "$_v" ] && echo "dpkg-verify: pkg $_p = $_v"
done
# x 层文件双向断言: 依据 x 层是否在当前层集合中决定期望(present/absent)
# x 层是否加载: 以合并后 status 是否含 x 层标志包为判据(不依赖层路径命名, 包名可覆盖)
X_MARKER_PKG="${X_MARKER_PKG:-mynas-x-layer}"
_has_x=0
if grep -q "^Package: $X_MARKER_PKG\$" "$ROOTMNT/$ADMIN/status" 2>/dev/null; then
	_has_x=1
fi
_nlayer=$(echo $LAYER_ROOTS | wc -w)
echo "dpkg-verify: active_layers=$_nlayer x_layer_loaded=$_has_x (marker_pkg=$X_MARKER_PKG)"
for _f in /etc/mynas-x-layer.conf /opt/mynas-layers/x.marker /usr/bin/mynas-x-marker; do
	_present=0; [ -e "$ROOTMNT/$_f" ] && _present=1
	if [ "$_has_x" = "1" ]; then
		[ "$_present" = "1" ] && echo "dpkg-verify: [FULL] $_f present (expected)" || echo "dpkg-verify: ERROR [FULL] $_f MISSING"
	else
		[ "$_present" = "0" ] && echo "dpkg-verify: [CORE] $_f absent (expected)" || echo "dpkg-verify: ERROR [CORE] $_f unexpectedly present"
	fi
done
