#!/usr/bin/env python3
# 按唯一注释行定位, 在 setup_unionfs 的 .module 选择前插入 MYNAS_LAYERS 优先分支。
# 不依赖 tab 数量: 保留原行缩进。
import sys
f=sys.argv[1]
lines=open(f).read().split("\n")
if any("MYNAS_LAYERS" in x for x in lines):
    print("[skip] overlay patch 已应用"); sys.exit(0)
idx=None
for i,x in enumerate(lines):
    if "Read image names from" in x and "MODULE" in x and ".module" in x:
        idx=i; break
if idx is None:
    sys.exit("锚点注释行未找到, 拒绝盲改")
# 下一非空行应为 if [ -e ... filesystem.${MODULE}.module ]; 记录其缩进
ifline=lines[idx+1]
if not ifline.lstrip().startswith("if "):
    sys.exit(f"锚点下一行非 if: {ifline!r}, 拒绝盲改")
indent=ifline[:len(ifline)-len(ifline.lstrip())]
inner=indent+"\t"
inject=[
 indent+"# mynas layered: MYNAS_LAYERS(zz-layer-detect 经 param.conf 注入)优先",
 indent+'if [ -n "${MYNAS_LAYERS:-}" ]',
 indent+"then",
 inner+"for IMAGE in ${MYNAS_LAYERS}",
 inner+"do",
 inner+"\t"+'image_string="${image_string} ${image_directory}/${IMAGE}"',
 inner+"done",
]
# 原 if -> elif
lines[idx+1]=ifline.replace("if [ -e", "elif [ -e",1)
new=lines[:idx]+inject+lines[idx:]
open(f,"w").write("\n".join(new))
print(f"[ok] 注入 {len(inject)} 行于第 {idx+1} 行前, 原 if 改 elif")
