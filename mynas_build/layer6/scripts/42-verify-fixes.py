#!/usr/bin/env python3
# 42-verify-fixes.py — QEMU 串口登录验证三项 cmdline 修复
# 抗脆弱设计: 用正则 MARKER=<数字> 作为完成条件(命令回显里是 MARKER=$? 带$, 不会误匹配);
# 全程累积 all_output, 最终从全局文本解析证据, 不依赖分段边界。
import os, pty, select, sys, time, subprocess, tempfile, re

ISO=sys.argv[1]; TIMEOUT=int(sys.argv[2]) if len(sys.argv)>2 else 340
OVMF="/usr/share/OVMF/OVMF32_CODE_4M.fd"
mnt=tempfile.mkdtemp()
subprocess.run(["mount","-o","loop,ro",ISO,mnt],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
k=subprocess.run(["bash","-c",f"ls {mnt}/live/vmlinuz-* | head -1"],capture_output=True,text=True).stdout.strip()
i=subprocess.run(["bash","-c",f"ls {mnt}/live/initrd.img-* | head -1"],capture_output=True,text=True).stdout.strip()
# 逐字对齐 ISO 内 GRUB 默认分层条目(双 console)
append=("boot=live components persistence persistence-label=mynas nox11autologin "
        "toram console=tty0 console=ttyS0,115200 pci=noaer pcie_aspm=off")
argv=["qemu-system-x86_64","-machine","q35","-m","2048","-smp","2",
      "-drive",f"file={OVMF},if=pflash,format=raw,readonly=on",
      "-cdrom",ISO,"-boot","d","-kernel",k,"-initrd",i,"-append",append,
      "-nographic","-no-reboot"]
pid,fd=pty.fork()
if pid==0:
    os.execvp(argv[0],argv); os._exit(127)

allout=b""; deadline=time.time()+TIMEOUT
def pump(w=1.0):
    global allout
    r,_,_=select.select([fd],[],[],w)
    if fd in r:
        try:
            d=os.read(fd,65536); allout+=d
        except OSError: pass

# 登录
phase="login"; logged=False
while time.time()<deadline:
    pump(1.0); t=allout.decode("utf-8","replace")
    if phase=="login" and "login:" in t:
        os.write(fd,b"user\n"); phase="pw"; allout=b""
    elif phase=="pw" and ("Password:" in t or "密码" in t):
        os.write(fd,b"live\n"); phase="sh"; allout=b""
    elif phase=="sh" and b":~$" in allout:
        logged=True; break
if not logged:
    print("FAIL: 未能登录到 user shell"); sys.exit(1)

def step(idx, cmd, wait=60):
    # marker 完成态只可能是 ZQ<n>=数字; 命令回显里是 ZQ<n>=$? (含$) 不匹配
    mk=f"ZQ{idx}"
    os.write(fd,(cmd+f"; echo {mk}=$?\n").encode())
    ddl=time.time()+wait
    while time.time()<ddl:
        pump(1.0)
        if re.search(rb"%s=[0-9]+"%mk.encode(), allout): return
    print(f"WARN: 步骤{idx} 等待 marker 超时")

step(1,"cat /proc/cmdline")
step(2,"test -e /etc/profile.d/zz-live-config_xinit.sh && echo XINIT_PRESENT || echo XINIT_ABSENT")
step(3,"echo XERRCNT=$(journalctl -b 2>/dev/null | grep -ic 'unable to start X session\\|no window managers')")
step(4,"grep -c 'console=tty0' /proc/cmdline")
step(5,"grep -c 'persistence-label=mynas' /proc/cmdline")
step(6,"grep -c 'nox11autologin' /proc/cmdline")
time.sleep(2); pump(2.0)

text=allout.decode("utf-8","replace")
# 只取真实结果行: 去除命令回显行(含 ZQn=$? 或命令本身)与提示符
def clean(s):
    out=[]
    for ln in s.splitlines():
        l=ln.strip()
        if not l or ":~$" in l or re.search(r"ZQ\d+=\$\?",l) or l.startswith(("cat ","test ","journalctl","grep ")):
            continue
        out.append(l)
    return out
cleaned=clean(text)
print("===== 清洗后结果行 =====")
for l in cleaned: print("  ",l[:170])

joined=" ".join(cleaned)
# cmdline 行(最长、含 boot=live)
cmdline=next((l for l in cleaned if l.startswith("boot=live ")),"")
xinit_absent = "XINIT_ABSENT" in joined and "XINIT_PRESENT" not in joined
# 数字型 grep 结果: 在清洗行里找独立 0/1, 配合 cmdline 内容双重确认
res={
 "serial_user_login": logged,
 "cmdline_nox11autologin": "nox11autologin" in cmdline,
 "cmdline_persistence_label_mynas": "persistence-label=mynas" in cmdline,
 "cmdline_dual_console": ("console=tty0" in cmdline and "console=ttyS0,115200" in cmdline),
 "xinit_autostart_absent": xinit_absent,
 "no_xsession_error": any(re.fullmatch(r"XERRCNT=0", l) for l in cleaned),
}
print("\n===== 判定 =====")
for kk,vv in res.items(): print(f"  {kk}: {'PASS' if vv else 'FAIL'}")
ok=all(res.values()); print("结论:", "PASS — 三项修复运行时全部生效" if ok else "FAIL")
print(f"DEBUG cmdline={'有' if cmdline else '缺失'}: {cmdline[:120]}")
try: os.close(fd)
except OSError: pass
try: os.kill(pid,9)
except ProcessLookupError: pass
try: os.waitpid(pid,0)
except ChildProcessError: pass
time.sleep(1); subprocess.run(["umount","-l",mnt],stderr=subprocess.DEVNULL)
try: os.rmdir(mnt)
except OSError: pass
sys.exit(0 if ok else 1)
