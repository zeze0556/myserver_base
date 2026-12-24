#!/usr/bin/env python3
# 41-pty-login-test.py — 串口交互登录验证(标准库 pty, 无需 expect/pexpect)
# 证明 live-config 已创建 user 且默认密码 live 可登录(user-setup 缺失修复的强证据)。
# 设计: 测试结论优先输出; 资源清理(waitpid/lazy umount/rmdir)全部容错, 不允许掩盖判定。
# 用法: 41-pty-login-test.py <iso路径> [超时秒]
import os, pty, select, sys, time, subprocess, tempfile

ISO = sys.argv[1]
TIMEOUT = int(sys.argv[2]) if len(sys.argv) > 2 else 300
# trixie 起 ovmf 包只有 64 位固件, 自动检测回退
import os
OVMF = "/usr/share/OVMF/OVMF32_CODE_4M.fd"
if not os.path.exists(OVMF):
    OVMF = "/usr/share/OVMF/OVMF_CODE_4M.fd"

mnt = tempfile.mkdtemp()
subprocess.run(["mount", "-o", "loop,ro", ISO, mnt], check=True,
               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
k = subprocess.run(["bash", "-c", f"ls {mnt}/live/vmlinuz-* | head -1"],
                   capture_output=True, text=True).stdout.strip()
i = subprocess.run(["bash", "-c", f"ls {mnt}/live/initrd.img-* | head -1"],
                   capture_output=True, text=True).stdout.strip()
append = "boot=live components console=ttyS0,115200 pci=noaer"
argv = ["qemu-system-x86_64", "-machine", "q35", "-m", "2048", "-smp", "2",
        "-drive", f"file={OVMF},if=pflash,format=raw,readonly=on",
        "-cdrom", ISO, "-boot", "d", "-kernel", k, "-initrd", i,
        "-append", append, "-nographic", "-no-reboot"]

pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
    os._exit(127)

buf = b""
deadline = time.time() + TIMEOUT
phase = "login"
result = {"user_prompt_seen": False, "password_prompt_seen": False,
          "shell_ok": False, "id_checked": False}
def drain(wait=1.0):
    global buf
    r, _, _ = select.select([fd], [], [], wait)
    if fd in r:
        try: buf += os.read(fd, 65536)
        except OSError: pass
while time.time() < deadline:
    drain(1.0)
    text = buf.decode("utf-8", "replace")
    if phase == "login" and "login:" in text:
        result["user_prompt_seen"] = True
        os.write(fd, b"user\n"); phase = "password"; buf = b""; continue
    if phase == "password" and ("Password:" in text or "密码" in text):
        result["password_prompt_seen"] = True
        os.write(fd, b"live\n"); phase = "shell"; buf = b""; continue
    if phase == "shell":
        if "$" in text or "#" in text:
            result["shell_ok"] = True
            os.write(fd, b"id -un; echo LOGIN_MARKER_$?\n"); phase = "idcheck"; continue
    if phase == "idcheck" and "LOGIN_MARKER_0" in text:
        result["id_checked"] = ("user" in text)
        break
    if "login incorrect" in text.lower() or "authentication failure" in text.lower():
        break

# ---- 先出测试结论(无论后续清理是否成功) ----
print("===== 串口交互登录验证结果 =====")
for kk, vv in result.items():
    print(f"  {kk}: {'PASS' if vv else 'FAIL'}")
ok = all(result.values())
print("结论:", "PASS — user 账户存在且 live 凭据可登录" if ok
      else "FAIL — 自动登录/用户创建仍有问题")
sys.stdout.flush()

# ---- 资源清理: 全容错, 绝不抛异常掩盖上面的结论 ----
try: os.close(fd)
except OSError: pass
try: os.kill(pid, 9)
except ProcessLookupError: pass
try: os.waitpid(pid, 0)          # 回收僵尸, 确保 QEMU 退出并释放对挂载文件的引用
except ChildProcessError: pass
time.sleep(1)
subprocess.run(["umount", "-l", mnt], stderr=subprocess.DEVNULL)  # busy 时 lazy 卸载
time.sleep(0.5)
try: os.rmdir(mnt)
except OSError: pass
sys.exit(0 if ok else 1)
