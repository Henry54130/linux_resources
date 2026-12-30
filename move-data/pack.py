#!/usr/bin/env python3
"""pack.py：重裝電腦前，在舊電腦上把 ~/DATA 打包成一個檔案放進 USB 或筆電，再讀回來逐一比對，完全一樣才顯示「可以刷機」。
  ./pack.py                    自己找插著的 USB
  ./pack.py /media/USB名稱       指定 USB
  ./pack.py 使用者@主機          經過 SSH 直接傳到筆電的家目錄，這台電腦不用先存一份
  ./pack.py 使用者@主機:資料夾    放在筆電的其他資料夾
  ./pack.py 目的地 DATA資料夾    要打包的不在 ~/DATA 時
  --restart                    結束時不問，直接把停掉的服務開回來（只是備份、不刷機時用）
打包時會停掉用到 DATA 的容器和 cron，結束後（包括失敗、斷線和 Ctrl-C）問要不要開回來。原本的 DATA 只讀不改。
目的地會多一個 DATA-日期-時間 資料夾，裡面的 restore.sh 給新電腦用。USB 是哪種格式都可以，FAT32 會自動分割。
結束代碼：0 可以刷機　1 不可以　2 沒辦法開始　130 中斷
"""
import glob, hashlib, json, os, pwd, random, re, shlex, shutil, signal, stat, struct, subprocess, sys, tarfile, tempfile, threading, time

SHOW = 10                      # 每一類在畫面上最多列幾個
CHUNK = 4 << 20
FAT_PART = 4000 << 20          # FAT32 單檔上限 4 GB，超過就分割
STATE = "/root/.pack-data-stopped.json"   # 記下停掉了什麼，斷電後下次還開得回來
TTY = sys.stdout.isatty()
q = shlex.quote


class Stop(Exception):
    """不能繼續，說明原因後結束"""


def die(msg):
    raise Stop(msg)


def show(path):
    """檔名可能有換行或壞掉的編碼，印出來前先處理"""
    return "".join(c if c.isprintable() else repr(c)[1:-1] for c in path)


def size(n):
    for u in ("B", "KB", "MB", "GB"):
        if n < 1000:
            return f"{n:.0f} {u}" if u in "BKB" else f"{n:.1f} {u}"
        n /= 1000
    return f"{n:.2f} TB"


def span(sec):
    if sec < 60:
        return "不到 1 分鐘"
    m = round(sec / 60)
    return f"{m} 分鐘" if m < 60 else f"{m // 60} 小時 {m % 60} 分鐘"


_last = 0.0


def progress(text):
    """終端機每 0.2 秒更新同一行；輸出到檔案時每 30 秒一行"""
    global _last
    now = time.monotonic()
    if now - _last >= (0.2 if TTY else 30):
        _last = now
        print(f"\r\033[K… {text}" if TTY else f"… {text}", end="" if TTY else "\n", flush=True)


def clear():
    if TTY:
        print("\r\033[K", end="", flush=True)


def run(*cmd, **kw):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                              text=True, errors="surrogateescape", timeout=60, **kw).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


# ---------- USB ----------
def mount_of(path):
    out = run("findmnt", "-J", "-o", "SOURCE,FSTYPE,TARGET", "-T", path)
    try:
        m = json.loads(out)["filesystems"][0]
    except (ValueError, KeyError, IndexError):
        die(f"查不到 {show(path)} 在哪顆硬碟")
    return m["source"].split("[")[0], m["fstype"], m["target"]


def disks(dev):
    """這個分割區實際在哪幾顆硬碟上（含加密、LVM）"""
    rows = [l.split() for l in run("lsblk", "-nrso", "NAME,TYPE", dev).splitlines()]
    return {r[0] for r in rows if len(r) == 2 and r[1] not in ("part", "crypt", "lvm") and not r[1].startswith("raid")}


def find_usb(system):
    """插著的外接硬碟：掛在 /media 這些地方，而且不是系統那顆"""
    try:
        mounts = json.loads(run("findmnt", "-J", "-l", "-o", "SOURCE,TARGET"))["filesystems"]
    except (ValueError, KeyError):
        mounts = []
    found = sorted(m["target"] for m in mounts if m["target"].startswith(("/media/", "/run/media/", "/mnt"))
                   and (d := disks(m["source"].split("[")[0])) and not d & system)
    if not found:
        die("找不到 USB。請插上並在檔案管理員點開它，或指定路徑：pack.py /media/USB名稱")
    if len(found) > 1:
        die("找到好幾個，請指定一個：\n" + "\n".join(f"    pack.py {q(p)}" for p in found))
    return found[0]


class Usb:
    """打包檔放在 USB"""
    name, broken, speed = "USB", "這支 USB 可能壞了", "USB 的速度"

    def __init__(self, path, fs):
        self.path, self.fs, self.out = path, fs, ""
        self.part = FAT_PART if fs in ("vfat", "msdos") else 0

    def free(self):
        return shutil.disk_usage(self.path).free

    def unfinished(self):
        return [os.path.basename(d) for d in glob.glob(os.path.join(glob.escape(self.path), "DATA-*-unfinished"))]

    def about(self, guess, free):
        return f"USB ：{show(self.path)}（{self.fs}，{guess}剩 {size(free)}）"

    def prepare(self):
        pass

    def mkdir(self, name):
        out = os.path.join(self.path, name)
        try:
            os.mkdir(out, 0o755)
        except OSError as e:
            die(f"USB 不能寫入：{e.strerror}")
        self.out = out

    def create(self, name):
        return open(os.path.join(self.out, name), "xb")

    def flush(self, f):
        f.flush()
        os.fsync(f.fileno())

    def open(self, name):
        path = os.path.join(self.out, name)
        drop_cache(path)
        return open(path, "rb", buffering=0)

    def finish(self, parts, name):
        for n, _, _ in parts:
            os.chmod(os.path.join(self.out, n), 0o600)      # 裡面有密碼；FAT、exFAT 沒有權限，這行沒作用
        final = os.path.join(self.path, name)
        os.rename(self.out, final)
        self.out = final
        os.sync()

    def remove(self):
        shutil.rmtree(self.out, ignore_errors=True)
        return not os.path.exists(self.out)

    def done(self, name):
        return (f"  打包檔：{show(self.out)}\n  新電腦上執行：bash /media/…/{name}/restore.sh\n"
                "  包裡有密碼和 token，沒有加密，USB 要收好。拔掉前先在檔案管理員退出")

    def close(self):
        pass


# ---------- 筆電 ----------
REMOTE = re.compile(r"([^/@:\s]+@[^/@:\s-][^/@:\s]*)(?::([^\n]*))?")


class Pipe:
    """經過 SSH 讀或寫一個檔案。結束時確認對方真的做完，沒做完就說原因"""

    def __init__(self, dst, script, **kw):
        self.dst, self.err = dst, tempfile.TemporaryFile()
        self.proc = dst.popen(script, stderr=self.err, bufsize=0, **kw)

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        if kind:
            self.proc.kill()
            self.proc.wait()
        else:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.check()

    def write(self, data):
        left = memoryview(data)
        try:
            while left:
                left = left[self.proc.stdin.write(left):]
        except BrokenPipeError:
            self.check()
            die("傳到筆電時中斷了")

    def read(self, n=-1):
        return self.proc.stdout.read(n)

    def check(self):
        code = self.proc.wait()
        if code:
            self.err.seek(0)
            self.dst.fail(code, self.err.read().decode("utf-8", "replace"))


class Laptop:
    """打包檔經過 SSH 放在另一台電腦。對方只要能用 SSH 登入，不用裝東西。
    只登入一次，之後都用同一條連線：中途不用再輸入密碼，停掉服務後查不到主機名稱也不影響"""
    name, broken, speed, part = "筆電", "筆電的硬碟可能壞了", "網路的速度", 0

    def __init__(self, target, user):
        self.target, self.out, self.procs, self.hold = target, "", [], None
        self.host, d = REMOTE.fullmatch(target).groups()
        d = re.sub(r"^~(/+|$)", "", d or "")       # 登入後就在家目錄
        self.dir = d if d.startswith("/") else "./" + d
        self.prefix = f"{self.host}:{d.rstrip('/')}/" if d.strip("/") else f"{self.host}:{'/' if d else ''}"
        if not shutil.which("ssh"):
            die("沒有 ssh，先安裝：sudo apt-get install -y openssh-client")
        me = pwd.getpwnam(user)                   # 用你的帳號連，才會用到你的金鑰和 known_hosts
        env = {k: v for k, v in os.environ.items() if not k.startswith("SUDO_") and k not in ("DISPLAY", "SSH_ASKPASS")}
        self.who = {"user": me.pw_uid, "group": me.pw_gid, "extra_groups": os.getgrouplist(user, me.pw_gid),
                    "env": {**env, "HOME": me.pw_dir, "USER": user, "LOGNAME": user}}
        self.tmp = tempfile.mkdtemp(prefix="pack-data-")
        os.chown(self.tmp, me.pw_uid, me.pw_gid)
        self.opts = ["-T", "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none", "-o", "PermitLocalCommand=no", "-o", "LogLevel=ERROR"]
        self.sock = ["-S", f"{self.tmp}/ssh"]
        # 主連線斷掉時就失敗，不要自己重連又問密碼
        self.mux = ["ssh", *self.sock, *self.opts, "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=false", self.host]

    def script(self, text):
        return "sh -c " + q(f"LC_ALL=C; export LC_ALL; umask 077; cd {q(self.dir)} || exit 11; {text}")

    def connect(self):
        print(f"• 連到 {show(self.host)}", flush=True)
        # 2 分鐘沒有回應才算斷線：上傳塞滿網路時，回應會變慢
        r = subprocess.run(["ssh", "-M", *self.sock, *self.opts, "-o", "ControlPersist=60", "-o", "ConnectTimeout=15",
                            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=8", self.host,
                            "echo pack-data; " + self.script("echo here; echo \"id=$(cat /etc/machine-id 2>/dev/null)\"; "
                                                             "dd if=/dev/null iflag=nocache count=0 2>/dev/null && echo nocache; "
                                                             "for d in DATA-*-unfinished; do [ ! -d \"$d\" ] || echo \"old=$d\"; done")],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True, errors="replace", **self.who)
        if r.returncode == 255:
            die(f"連不到 {show(self.host)}，或沒辦法登入，原因在上面。確認筆電開著、連上網路（Tailscale 也要）、帳號和密碼正確")
        got = r.stdout.splitlines()
        if got[:1] != ["pack-data"]:
            die("筆電登入時會先印出別的文字，檔案會傳壞。先把它 ~/.bashrc 裡的 echo 拿掉" if "pack-data" in got else
                "筆電沒辦法執行一般的 Linux 指令，不能用")
        if r.returncode == 11:
            die(f"筆電上找不到資料夾 {show(self.dir)}。先建立它，或只寫 {show(self.host)}，會放在家目錄")
        if "here" not in got:
            die("筆電沒辦法執行一般的 Linux 指令，不能用")
        self.old = [l[4:] for l in got if l.startswith("old=")]
        self.nocache = "nocache" in got
        try:
            mine = open("/etc/machine-id").read().strip()
        except OSError:
            mine = ""
        if mine and f"id={mine}" in got:
            die(f"{show(self.host)} 就是這台電腦，刷機會一起清掉。要填另一台電腦")
        self.hold = self.popen("cat >/dev/null", stdin=subprocess.PIPE, stderr=subprocess.DEVNULL)   # 沒在傳的時候也不要斷線

    def popen(self, text, **kw):
        p = subprocess.Popen([*self.mux, self.script(text)], start_new_session=True, **{"stdin": subprocess.DEVNULL, **kw}, **self.who)
        self.procs = [x for x in self.procs if x.poll() is None] + [p]
        return p

    def sh(self, text):
        with Pipe(self, text, stdout=subprocess.PIPE) as p:
            return p.read().decode("utf-8", "replace")

    def fail(self, code, err):
        if code == 255:
            die("和筆電的連線斷了。可能是筆電睡著、關機，或網路斷了")
        if code == 11:
            die(f"筆電上的資料夾 {show(self.dir)} 不見了")
        if "No space left" in err or "quota" in err:
            die("筆電的空間滿了")
        lines = err.strip().splitlines()
        die(f"筆電那邊失敗：{show(lines[-1]) if lines else f'結束代碼 {code}'}")

    def free(self):
        m = re.search(r"(\S+)\s+\d+\s+\d+\s+(\d+)\s+\d+%", self.sh("df -Pk ."))
        if not m:
            die("問不到筆電剩多少空間")
        if m[1] in ("tmpfs", "ramfs"):
            die(f"筆電的 {show(self.dir)} 在記憶體裡，關機就不見了。換一個資料夾")
        return int(m[2]) * 1024

    def unfinished(self):
        return self.old

    def about(self, guess, free):
        return f"筆電：{show(self.target)}（{guess}剩 {size(free)}）\n      要一直開著、接電源，不要闔上"

    def prepare(self):
        """停掉服務前先確認寫得進去，而且只有這個帳號讀得到"""
        got = self.sh('t=.pack-data-$$; mkdir "$t" 2>/dev/null || { echo no; exit 0; }; ls -ld "$t"; rmdir "$t"')
        if not got.startswith("d"):
            die(f"筆電的 {show(self.dir)} 不能寫入")
        if not got.startswith("drwx------"):
            die(f"筆電的 {show(self.dir)} 存不了權限，別的帳號也會讀得到打包檔。換一個資料夾，例如家目錄")

    def mkdir(self, name):
        self.out = name                           # 先記下來：指令送出後才斷線也要清掉
        self.sh(f"mkdir {q(name)}")

    def create(self, name):
        return Pipe(self, f"cat >{q(f'{self.out}/{name}')} && sync", stdin=subprocess.PIPE)

    def flush(self, f):
        pass

    def open(self, name):
        path = q(f"{self.out}/{name}")            # dd 這行讓下一次讀取真的從硬碟讀，不是記憶體裡的暫存
        return Pipe(self, f"dd if={path} iflag=nocache count=0 2>/dev/null; exec cat {path}", stdout=subprocess.PIPE)

    def finish(self, parts, name):
        self.sh(f"[ ! -e {q(name)} ] && mv {q(self.out)} {q(name)} && sync")
        self.out = name

    def remove(self):
        """清掉沒完成的。連線斷了就再連一次，但不問密碼"""
        for p in self.procs:
            if p is not self.hold and p.poll() is None:
                p.kill()
        text = self.script(f"rm -rf {q(self.out)}")
        for cmd in ([*self.mux, text], ["ssh", "-S", "none", *self.opts, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", self.host, text]):
            try:
                if subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  start_new_session=True, timeout=30, **self.who).returncode == 0:
                    return True
            except subprocess.TimeoutExpired:
                pass
        return False

    def done(self, name):
        path = f"{self.prefix}DATA-*/restore.sh"
        plain = re.fullmatch(r"[\w@.:/+*-]+", path)
        return (f"  打包檔：{show(self.prefix + name)}\n"
                f"  新電腦上執行（刷機後就看不到了，先拍照）：\n"
                f"    scp {path if plain else q(path)} . && bash restore.sh {self.target if plain else q(self.target)}\n"
                f"  包裡有密碼和 token，沒有加密，筆電上只有 {show(self.host.split('@')[0])} 這個帳號和管理員讀得到。還原完就刪掉"
                + ("" if self.nocache else "\n  ⚠ 筆電沒辦法略過記憶體裡的暫存，所以沒有確認到硬碟真的寫好"))

    def close(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
        subprocess.run([*self.mux[:-1], "-O", "exit", self.host], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, start_new_session=True, timeout=10, **self.who)
        shutil.rmtree(self.tmp, ignore_errors=True)


# ---------- 誰在寫 DATA ----------
def writers():
    """正在開著檔案寫入的程式：{(硬碟, inode): 程式}。用 inode 比對，容器裡的程式也認得"""
    found = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        if int(pid) == os.getpid():
            continue
        try:
            fds = os.listdir(f"/proc/{pid}/fd")
            name = open(f"/proc/{pid}/comm", errors="replace").read().strip()
        except OSError:
            continue
        for fd in fds:
            try:
                info = open(f"/proc/{pid}/fdinfo/{fd}").read()
                flags = int(info.split("flags:")[1].split()[0], 8)
                if flags & os.O_ACCMODE == os.O_RDONLY:
                    continue
                st = os.stat(f"/proc/{pid}/fd/{fd}")
            except (OSError, IndexError, ValueError):
                continue
            if stat.S_ISREG(st.st_mode):
                found[st.st_dev, st.st_ino] = f"{name}（PID {pid}）"
    return found


def containers(src):
    """正在跑、而且可以寫入 DATA 的容器，照啟動順序：[(id, 名稱, 停掉就消失)]"""
    if not shutil.which("docker"):
        return []
    r = subprocess.run(["docker", "ps", "-q", "--no-trunc"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if r.returncode:
        if run("systemctl", "is-active", "docker").strip() == "active":
            die(f"問不到 docker 有哪些容器在跑：{r.stderr.strip()}")
        return []                          # docker 本身沒開
    ids, out = r.stdout.split(), []
    try:
        for c in json.loads(run("docker", "inspect", *ids)) if ids else []:
            paths = [os.path.realpath(m.get("Source") or "/nonexistent") for m in c.get("Mounts", []) if m.get("RW")]
            if any((p + "/").startswith(src + "/") or (src + "/").startswith(p.rstrip("/") + "/") for p in paths):
                out.append((c["State"]["StartedAt"], c["Id"], c["Name"].lstrip("/"), c["HostConfig"].get("AutoRemove", False)))
    except (ValueError, KeyError):
        die("看不懂 docker 的回答，沒辦法確認哪些服務在跑")
    return [x[1:] for x in sorted(out)]


class Services:
    """停掉會寫入 DATA 的容器和 cron，之後只開回自己停掉的"""

    def __init__(self, auto=False):
        self.auto = auto                   # 結束時不問，直接開回來
        self.ids, self.cron = {}, ""       # {id: 名稱}，cron 的服務名稱
        try:
            with open(STATE) as f:
                old = json.load(f)
            alive = set(run("docker", "ps", "-aq", "--no-trunc").split())
            self.ids = {i: n for i, n in old["ids"].items() if i in alive}
            self.cron = old["cron"]
        except (OSError, ValueError, KeyError):
            pass
        self.left = bool(self.ids or self.cron)   # 上次沒有正常結束，還停著

    def save(self):
        with open(STATE, "w") as f:
            json.dump({"ids": self.ids, "cron": self.cron}, f)
            f.flush()
            os.fsync(f.fileno())

    def stop(self, src):
        for unit in ("cron", "crond", "cronie"):
            if run("systemctl", "is-active", unit).strip() == "active":
                self.cron = unit
                self.save()
                subprocess.run(["systemctl", "stop", unit], check=False)
                if run("systemctl", "is-active", unit).strip() == "active":
                    die(f"{unit} 停不下來")
                self.wait_jobs(unit)
        todo = containers(src)
        if todo:
            self.ids.update((i, n) for i, n, _ in todo)
            self.save()
            print(f"• 停掉 {len(todo)} 個容器…", flush=True)
            # 給資料庫 2 分鐘收尾。剛啟動的容器可能停了又被 docker 自動重啟，所以多試幾次
            left = todo
            for _ in range(5):
                subprocess.run(["docker", "stop", "-t", "120", *reversed([i for i, _, _ in left])], stdout=subprocess.DEVNULL, check=False)
                time.sleep(1)
                left = containers(src)
                if not left:
                    break
                self.ids.update((i, n) for i, n, _ in left)
                self.save()
            else:
                die("這些容器停不下來：" + "、".join(n for _, n, _ in left))

    @staticmethod
    def wait_jobs(unit):
        """cron 停了，已經在跑的排程還會跑完，等它"""
        while True:
            try:
                with open(f"/sys/fs/cgroup/system.slice/{unit}.service/cgroup.procs") as f:
                    if not f.read().strip():
                        break
            except OSError:
                break
            progress("等正在跑的排程結束（Ctrl-C 取消）")
            time.sleep(0.5)
        clear()

    def start(self, ok):
        """結束時問要不要開回來。沒辦法回答時（終端機關掉了）就開回來"""
        if not self.ids and not self.cron:
            return
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, signal.SIG_IGN)
        what = "、".join([*self.ids.values(), *(["cron 排程"] if self.cron else [])])
        print(f"\n原本在跑、現在停著的：{what}")
        if ok:
            text, yes = "要開回來嗎？要刷機就不用開；開了 DATA 會再變，刷機前要重新打包 [y/N] ", False
        else:
            text, yes = "要開回來嗎？[Y/n] ", True
        try:
            if self.auto or not sys.stdin.isatty():
                raise EOFError
            a = input(text).strip().lower()
            yes = a in ("y", "yes") if a else yes
        except (EOFError, OSError):
            yes = True
        if not yes:
            cmds = ([f"sudo docker start {' '.join(self.ids.values())}"] if self.ids else []) + ([f"sudo systemctl start {self.cron}"] if self.cron else [])
            print("• 沒有開。之後要開：\n    " + "\n    ".join(cmds))
            os.unlink(STATE)
            return
        bad = []
        for i, n in self.ids.items():
            progress(f"啟動 {n}")
            r = subprocess.run(["docker", "start", i], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, start_new_session=True)
            if r.returncode:
                bad.append(f"{n}：{r.stderr.strip()}")
        clear()
        if self.cron and subprocess.run(["systemctl", "start", self.cron], start_new_session=True).returncode:
            bad.append(self.cron)
        if bad:
            print("✘ 沒有開起來：\n    " + "\n    ".join(bad))
        else:
            print("✔ 都開回來了" + ("。DATA 會再變，剛才的打包檔只到停掉服務那一刻" if ok else ""))
        os.unlink(STATE)


# ---------- 原本的 DATA ----------
def walk(src, on_error):
    """逐一列出 (相對路徑, 狀態)，不更新讀取時間"""
    yield "", os.lstat(src)
    todo = [""]
    while todo:
        rel = todo.pop()
        try:
            fd = os.open(os.path.join(src, rel), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NOATIME)
        except OSError as e:
            on_error(rel, e)
            continue
        try:
            with os.scandir(fd) as it:
                names = sorted(e.name for e in it)
            for n in names:
                p = os.path.join(rel, n)
                try:
                    st = os.stat(n, dir_fd=fd, follow_symlinks=False)
                except OSError as e:
                    on_error(p, e)
                    continue
                if stat.S_ISDIR(st.st_mode):
                    todo.append(p)
                yield p, st
        except OSError as e:
            on_error(rel, e)
        finally:
            os.close(fd)


class Scan:
    """打包前先看一遍：多大、誰在寫、有沒有讀不到的"""

    def __init__(self, src):
        self.src, self.count, self.bytes, self.sockets = src, 0, 0, 0
        self.busy, self.errors, self.outside, self.files = {}, [], [], []
        opened, seen = writers(), set()
        for rel, st in walk(src, self.error):
            self.count += 1
            progress(f"看有多少檔案：{self.count:,} 個")
            if stat.S_ISSOCK(st.st_mode):
                self.sockets += 1
            elif stat.S_ISLNK(st.st_mode):
                full = os.path.normpath(os.path.join(src, os.path.dirname(rel), t := os.readlink(os.path.join(src, rel))))
                if not (full + "/").startswith(src + "/") and full.startswith(("/home/", "/root/", "/opt/", "/srv/")):
                    self.outside.append((rel, t))
            elif stat.S_ISREG(st.st_mode):
                key = st.st_dev, st.st_ino
                if key in opened:
                    self.busy.setdefault(opened[key], rel)
                if key not in seen:
                    if st.st_nlink > 1:
                        seen.add(key)
                    n = min(st.st_size, st.st_blocks * 512)
                    self.bytes += n
                    self.files.append((rel, n))
        clear()

    def error(self, rel, e):
        hint = "（這裡是掛載點，先卸載）" if rel and os.path.ismount(os.path.join(self.src, rel)) else ""
        self.errors.append(f"{show(rel) or '.'}：{e.strerror}{hint}")

    def ratio(self):
        """抽樣壓縮，估計會變成原本的幾成"""
        picks = random.choices(self.files, [n for _, n in self.files], k=200) if self.bytes else []
        data = b""
        for rel, n in picks:
            progress("估計壓縮後的大小")
            try:
                with open(os.path.join(self.src, rel), "rb") as f:
                    f.seek(random.randrange(max(n - (1 << 18), 0) + 1))
                    data += f.read(1 << 18)
            except OSError:
                pass
        clear()
        if not data:
            return 1.0
        return len(subprocess.run(["zstd", "-3", "-c", "-q"], input=data, stdout=subprocess.PIPE).stdout) / len(data)


# ---------- 打包 ----------
def drop_cache(path):
    """讓下一次讀取真的從 USB 讀，不是記憶體裡的暫存"""
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    finally:
        os.close(fd)


def pack(src, dst, total):
    """tar | zstd，寫到目的地；回傳 [(檔名, sha256, 大小)]"""
    err = tempfile.TemporaryFile()
    tar = subprocess.Popen(
        ["tar", "--create", "--format=posix", "--pax-option=delete=atime,delete=ctime", "--sparse", "--numeric-owner",
         "--acls", "--xattrs", "--xattrs-include=*", "--atime-preserve=system", "--warning=no-file-ignored", "-C", src, "-f", "-", "."],
        stdout=subprocess.PIPE, stderr=err, stdin=subprocess.DEVNULL, env={**os.environ, "LC_ALL": "C.UTF-8"})
    zst = subprocess.Popen(["zstd", "-T0", "-3", "-q", "-c"], stdin=tar.stdout, stdout=subprocess.PIPE, stderr=err)
    tar.stdout.close()
    parts, start, wrote = [], time.monotonic(), 0
    try:
        data = zst.stdout.read(1 << 20)
        while data:
            name = "DATA.tar.zst" + (f".{len(parts):03d}" if dst.part else "")
            sha, room, before = hashlib.sha256(), dst.part or float("inf"), wrote
            with dst.create(name) as f:
                while data and room:
                    piece = data[:room] if room < len(data) else data
                    f.write(piece)
                    sha.update(piece)
                    room -= len(piece)
                    wrote += len(piece)
                    data = data[len(piece):] or zst.stdout.read(1 << 20)
                    if wrote // (64 << 20) != (wrote - len(piece)) // (64 << 20):
                        dst.flush(f)       # 邊寫邊送進 USB，進度才準
                    try:
                        with open(f"/proc/{zst.pid}/io") as io:
                            done = min(int(io.readline().split()[1]), total)
                    except (OSError, ValueError, IndexError):
                        done = 0
                    used = time.monotonic() - start
                    left = f"，剩下約 {span(used / done * (total - done))}" if used > 5 and done else ""
                    progress(f"打包：{size(done)} / {size(total)}（{100 * done // max(total, 1)}%），寫了 {size(wrote)}{left}")
                dst.flush(f)
            parts.append((name, sha.hexdigest(), wrote - before))
        codes = tar.wait(), zst.wait()
    finally:
        for p in (tar, zst):
            if p.poll() is None:
                p.kill()
            p.wait()
        clear()
    if any(codes):
        err.seek(0)
        lines = err.read().decode("utf-8", "replace").strip().splitlines()
        die("打包失敗，可能有檔案讀不到，或打包時被改動：\n" + "\n".join("    " + l for l in lines[:SHOW]))
    return parts


# ---------- 讀回來比對 ----------
KINDS = [
    ("missing", "包裡沒有"),
    ("changed", "打包開始後又被改過"),
    ("content", "內容不同"),
    ("type", "種類不同（檔案、資料夾、捷徑）"),
    ("time", "修改時間不同"),
    ("owner", "擁有者不同"),
    ("mode", "權限或屬性不同"),
    ("link", "捷徑或硬連結不同"),
    ("extra", "包裡有，原本的已經沒有"),
    ("error", "原本的讀不到"),
]
ACL_TAG = {1: "user", 2: "user", 4: "group", 8: "group", 16: "mask", 32: "other"}


def acl_bin(raw):
    """系統裡的 ACL 轉成 {(種類, 編號): 權限}"""
    out = {}
    for tag, perm, i in struct.iter_unpack("<HHI", raw[4:]):
        out[ACL_TAG.get(tag, tag), str(i) if tag in (2, 8) else ""] = perm
    return out


def acl_text(text):
    """tar 裡的 ACL（文字）轉成同樣的格式"""
    out = {}
    for line in text.replace(",", "\n").split("\n"):
        f = line.split("#")[0].strip().split(":")
        if len(f) >= 3:
            out[f[0], f[1]] = sum(v for c, v in zip("rwx", (4, 2, 1)) if c in f[2])
    return out


def attrs_disk(path):
    """ACL、capability 和使用者自訂的屬性"""
    out = {}
    try:
        names = os.listxattr(path, follow_symlinks=False)
    except OSError:
        return out
    for n in names:
        if n.startswith("system.posix_acl_"):
            out[n[17:]] = acl_bin(os.getxattr(path, n, follow_symlinks=False))
        elif n.startswith("user.") or n == "security.capability":
            out[n] = os.getxattr(path, n, follow_symlinks=False)
    return out


def attrs_tar(pax, mode):
    out = {}
    for k, v in pax.items():
        if k in ("SCHILY.acl.access", "SCHILY.acl.default"):
            acl = acl_text(v)
            if k.endswith("default") and acl or len(acl) > 3:   # 只有三項就是一般權限
                out[k[11:]] = acl
        elif k.startswith("SCHILY.xattr.user.") or k == "SCHILY.xattr.security.capability":
            out[k[13:]] = v.encode("utf-8", "surrogateescape")
    return out


class Verify:
    def __init__(self, src, dst, parts, since):
        self.src, self.dst, self.parts, self.since = src, dst, parts, since
        self.diff = {k: [] for k, _ in KINDS}
        self.seen, self.inodes = set(), {}
        self.read = self.tar_bytes = 0
        self.broken = ""

    def add(self, kind, rel, note=""):
        self.diff[kind].append((rel or ".", note))

    def feed(self, pipe):
        """從目的地讀，算 sha256，交給 zstd 解開"""
        try:
            for name, want, _ in self.parts:
                sha = hashlib.sha256()
                with self.dst.open(name) as f:
                    while x := f.read(CHUNK):
                        sha.update(x)
                        self.read += len(x)
                        try:
                            pipe.write(x)
                        except BrokenPipeError:
                            pass               # 解不開，後面會報；這裡繼續把檔案讀完
                if sha.hexdigest() != want:
                    self.broken = self.broken or f"{name} 讀回來和寫進去的不一樣，{self.dst.broken}"
        except OSError as e:
            self.broken = f"從 {self.dst.name} 讀取失敗：{e.strerror}"
        except Stop as e:
            self.broken = str(e)
        finally:
            try:
                pipe.close()
            except OSError:
                pass

    def run(self):
        total, start = sum(n for _, _, n in self.parts), time.monotonic()
        zst = subprocess.Popen(["zstd", "-d", "-q", "-c"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        feeder = threading.Thread(target=self.feed, args=(zst.stdin,), daemon=True)
        feeder.start()

        class Count:                       # 算解開後多大，還原時顯示進度用
            def read(_, n):
                x = zst.stdout.read(n)
                self.tar_bytes += len(x)
                used, got = time.monotonic() - start, self.read
                left = f"，剩下約 {span(used / got * (total - got))}" if used > 5 and got else ""
                progress(f"從 {self.dst.name} 讀回來比對：{size(got)} / {size(total)}（{100 * got // max(total, 1)}%）{left}")
                return x
        stream = Count()
        try:
            with tarfile.open(fileobj=stream, mode="r|", bufsize=1 << 20, encoding="utf-8", errors="surrogateescape") as tar:
                for m in tar:
                    self.member(tar, m)
                    tar.members = []       # 不然檔案多時會吃很多記憶體
            while stream.read(1 << 20):
                pass
        except (tarfile.TarError, EOFError) as e:
            self.broken = self.broken or f"打包檔解不開：{e}"
            while zst.stdout.read(1 << 20):
                pass
        finally:
            if sys.exc_info()[0]:
                zst.kill()
            code = zst.wait()
        feeder.join()
        clear()
        if code or self.broken:
            die(self.broken or "打包檔解不開")
        for rel, st in walk(self.src, lambda r, e: self.add("error", r, e.strerror)):
            progress("確認沒有漏掉")
            if stat.S_ISSOCK(st.st_mode):
                continue
            if rel not in self.seen:
                self.add("missing", rel + ("/" if stat.S_ISDIR(st.st_mode) else ""))
            elif st.st_ctime_ns >= self.since and not stat.S_ISDIR(st.st_mode):
                self.add("changed", rel)
        clear()

    def member(self, tar, m):
        rel = os.path.normpath(m.name)
        rel = "" if rel == "." else rel
        self.seen.add(rel)
        path = os.path.join(self.src, rel)
        try:
            st = os.lstat(path)
        except OSError:
            return self.add("extra", rel)
        kind = stat.S_IFMT(st.st_mode)
        if m.islnk():
            want = os.path.normpath(m.linkname)
            if self.inodes.get((st.st_dev, st.st_ino)) != want:
                self.add("link", rel, f"硬連結應該和 {show(want)} 是同一個檔案")
            return
        if kind != (stat.S_IFREG if m.isreg() else stat.S_IFDIR if m.isdir() else stat.S_IFLNK if m.issym() else
                    stat.S_IFIFO if m.isfifo() else stat.S_IFCHR if m.ischr() else stat.S_IFBLK if m.isblk() else 0):
            return self.add("type", rel)
        if (m.uid, m.gid) != (st.st_uid, st.st_gid):
            self.add("owner", rel, f"原本 {st.st_uid}:{st.st_gid}，包裡 {m.uid}:{m.gid}")
        if st.st_nlink > 1 and not m.isdir():
            if (st.st_dev, st.st_ino) in self.inodes:
                self.add("link", rel, "硬連結斷開")
            self.inodes[st.st_dev, st.st_ino] = rel
        if m.issym():
            if os.readlink(path) != m.linkname:
                self.add("link", rel)
            return
        if stat.S_IMODE(st.st_mode) != stat.S_IMODE(m.mode):
            self.add("mode", rel, f"原本 {stat.S_IMODE(st.st_mode):o}，包裡 {stat.S_IMODE(m.mode):o}")
        elif attrs_disk(path) != attrs_tar(m.pax_headers, m.mode):
            self.add("mode", rel, "ACL 或 xattr")
        if m.isdir():
            return                         # 資料夾的時間會因為暫存檔改變，不影響內容
        sec, _, frac = m.pax_headers.get("mtime", str(int(m.mtime))).partition(".")
        ns = int((frac + "0" * 9)[:9])
        if st.st_mtime_ns != (int(sec) * 10**9 - ns if sec.startswith("-") else int(sec) * 10**9 + ns):
            self.add("time", rel)
        if (m.ischr() or m.isblk()) and (os.major(st.st_rdev), os.minor(st.st_rdev)) != (m.devmajor, m.devminor):
            self.add("content", rel, "裝置編號不同")
        if m.isreg():
            self.content(tar, m, rel, path, st)

    def content(self, tar, m, rel, path, st):
        if st.st_size != m.size:
            return self.add("content", rel, f"大小：原本 {size(st.st_size)}，包裡 {size(m.size)}")
        packed = tar.extractfile(m)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOATIME)
        except OSError as e:
            return self.add("error", rel, e.strerror)
        with open(fd, "rb") as f:
            left = m.size
            while left:
                x = packed.read(min(CHUNK, left))
                try:
                    y = f.read(len(x))
                except OSError as e:
                    return self.add("error", rel, e.strerror)
                if not x or x != y:
                    return self.add("content", rel)
                left -= len(x)


def report(diff):
    """列出不同的地方；太多時完整清單另存"""
    bad = [(k, t) for k, t in KINDS if diff[k]]
    if not bad:
        return False
    if any(len(diff[k]) > SHOW for k, _ in bad):
        fd, log = tempfile.mkstemp(prefix="pack-data-", suffix=".txt")
        with os.fdopen(fd, "w", encoding="utf-8", errors="replace") as f:
            for k, title in bad:
                f.write(f"{title}：{len(diff[k])} 個\n")
                f.writelines(f"    {show(r)}{f'（{n}）' if n else ''}\n" for r, n in diff[k])
        if os.environ.get("SUDO_UID", "").isdigit():
            os.chown(log, int(os.environ["SUDO_UID"]), -1)
        print(f"完整清單：{log}")
    for k, title in bad:
        print(f"✘ {title}：{len(diff[k]):,} 個")
        for rel, note in diff[k][:SHOW]:
            print(f"    {show(rel)}{f'（{note}）' if note else ''}")
        if len(diff[k]) > SHOW:
            print(f"    …還有 {len(diff[k]) - SHOW:,} 個")
    return True


# ---------- DATA 以外的提醒 ----------
def reminders(c, user, home):
    out = [f"捷徑指到 DATA 外面，那邊沒有複製：{show(r)} → {show(t)}" for r, t in c.outside]
    me = os.getuid() == 0 and user != "root"

    def git(repo, *args):
        pre = ("sudo", "-n", "-u", user) if me else ()
        return run(*pre, "env", "GIT_OPTIONAL_LOCKS=0", "git", "-c", "core.fsmonitor=false", "-C", repo, *args).splitlines()

    dev = os.lstat(home).st_dev
    for d, dirs, files in os.walk(home):
        progress("找還沒 push 的 git 專案")
        if d.count("/") - home.count("/") >= 6:
            dirs[:] = []
        if ".git" in dirs or ".git" in files:
            todo = []
            for n, what in ((len(git(d, "status", "--porcelain")), "個檔案沒 commit"),
                            (len(git(d, "log", "--branches", "HEAD", "--not", "--remotes", "--format=%h")), "個 commit 沒 push"),
                            (len(git(d, "stash", "list")), "個 stash")):
                if n:
                    todo.append(f"{n} {what}")
            for f in git(d, "-c", "core.quotePath=false", "ls-files", "-o", "-i", "--exclude-standard", "--directory"):
                b = os.path.basename(f)
                if (b.startswith(".env") or b in ("config.yaml", "config.yml", ".config") or b.endswith((".key", ".pem"))) \
                        and not os.path.islink(os.path.join(d, f)):
                    todo.append(f"{show(f)} 不在 git 裡")
            if todo:
                out.append(f"{show(d)}：{'，'.join(todo[:5])}{'…' if len(todo) > 5 else ''}")
        keep = []
        for n in dirs:
            p = os.path.join(d, n)
            try:
                ok = not n.startswith(".") and n != "node_modules" and p != c.src and os.lstat(p).st_dev == dev
            except OSError:
                ok = False
            if ok:
                keep.append(n)
        dirs[:] = keep
    cron = run("crontab", "-l", *(("-u", user) if me else ()))
    if any(l.strip() and not l.lstrip().startswith("#") for l in cron.splitlines()) and "LINK_CRONTAB" not in cron:
        out.append("排程（crontab）沒有存進 DATA。先跑 crontab/link-crontab.sh，再重新打包")
    try:
        vols = [v for v in sorted(os.listdir("/var/lib/docker/volumes"))
                if os.path.isdir(f"/var/lib/docker/volumes/{v}/_data") and len(v) != 64 and os.listdir(f"/var/lib/docker/volumes/{v}/_data")]
    except OSError:
        vols = []
    if vols:
        out.append(f"docker 自己的 volume 不在 DATA 裡：{'、'.join(map(show, vols))}")
    clear()
    return out


# ---------- 流程 ----------
def ask(text):
    try:
        return input(text).strip().lower()
    except EOFError:
        return "n"


def work(src, dst, services, user, home):
    here = os.path.dirname(os.path.realpath(__file__))
    if not shutil.which("zstd"):
        print("• 需要壓縮工具 zstd：sudo apt-get install -y zstd", flush=True)
        subprocess.run(["apt-get", "install", "-y", "-q", "zstd"], stdout=subprocess.DEVNULL)
        if not shutil.which("zstd"):
            die("zstd 沒有裝成功")
    scan = Scan(src)
    if scan.count < 2:
        die("原本的 DATA 是空的")
    if scan.errors:
        die("有讀不到的檔案：\n" + "\n".join("    " + x for x in scan.errors[:SHOW]))
    free = dst.free()
    need, guess = scan.bytes + scan.count * 2048 + (64 << 20), ""
    if free < need:                        # 不壓縮放不下，抽樣估計壓縮後夠不夠
        need = min(need, scan.bytes * scan.ratio() * 1.1 + (64 << 20))
        guess = f"壓縮後估計 {size(need)}，"
        if free < need:
            die(f"{dst.name} 空間不夠：DATA {size(scan.bytes)}，{guess}{dst.name} 只剩 {size(free)}")

    for d in dst.unfinished():
        print(f"• {dst.name} 上有上次沒完成的 {show(d)}，不能用，可以刪掉")
    running = containers(src)
    print(f"DATA：{show(src)}（{scan.count:,} 個，{size(scan.bytes)}）\n{dst.about(guess, free)}\n\n接下來會：")
    print(f"  1. 停掉 {len(running)} 個容器：{'、'.join(n for _, n, _ in running)}" if running else "  1. 沒有容器在用 DATA，不用停")
    gone = [n for _, n, rm in running if rm]
    if gone:
        print(f"     {'、'.join(gone)} 停掉就會消失（--rm），之後要自己重新啟動")
    print("     停掉 cron，打包時所有排程都不會跑\n"
          f"  2. 打包壓縮到 {dst.name}，再從 {dst.name} 讀回來逐一比對。時間看{dst.speed}，開始後會顯示\n"
          f"  3. {'把停掉的開回來' if services.auto else '問要不要把停掉的開回來'}")
    if ask("開始嗎？[y/N] ") not in ("y", "yes"):
        die("已取消，什麼都沒改")

    dst.prepare()
    services.stop(src)
    while True:
        scan = Scan(src)
        if not scan.busy:
            break
        print("\n✘ 還有程式正在寫 DATA，這時候打包，資料可能是壞的。請把它們關掉：")
        for who, rel in list(scan.busy.items())[:SHOW]:
            print(f"    {who}：{show(rel)}")
        if ask("關好了按 Enter 再檢查一次，q 離開：") in ("q", "n"):
            die("還有程式在寫 DATA")

    name = time.strftime("DATA-%Y%m%d-%H%M%S")
    try:
        dst.mkdir(name + "-unfinished")
        since = time.time_ns()
        parts = pack(src, dst, scan.bytes)
        v = Verify(src, dst, parts, since)
        v.run()
        if report(v.diff):
            die("打包檔和原本的不一樣。先處理上面列的，再重新跑一次")
        small = {"restore.sh": open(os.path.join(here, "restore.sh")).read(),
                 "SHA256SUMS": "".join(f"{h}  {n}\n" for n, h, _ in parts),
                 "info.txt": f"files={scan.count - scan.sockets}\nbytes={scan.bytes}\ntar_bytes={v.tar_bytes}\nuid={os.lstat(src).st_uid}\n"}
        for n, text in small.items():
            with dst.create(n) as f:
                f.write(text.encode())
                dst.flush(f)
            with dst.open(n) as f:
                if f.read() != text.encode():
                    die(f"{n} 讀回來不一樣，{dst.broken}")
        dst.finish(parts, name)
    except BaseException as e:
        if dst.out:
            print(f"\n• 已刪掉 {dst.name} 上沒完成的 {name}-unfinished" if dst.remove() else f"\n• {dst.name} 上可能留有沒完成的 {name}-unfinished，不能用，可以刪掉")
        if isinstance(e, OSError):
            die(f"寫入或讀取失敗：{e.strerror}" + ("。USB 滿了，換大一點的" if e.errno == 28 else ""))
        raise

    notes = reminders(scan, user, home)
    if scan.sockets:
        print(f"• 略過 {scan.sockets} 個 socket，程式啟動時會自己重建")
    if notes:
        print("\n⚠ DATA 以外、刷機會不見的（只提醒）：")
        for n in notes:
            print(f"    {n}")
    total = sum(n for _, _, n in parts)
    print(f"\n✔ 可以刷機：{scan.count - scan.sockets:,} 個、{size(scan.bytes)} 都和原本的一樣，壓縮後 {size(total)}")
    print(dst.done(name))


def main():
    args = [a for a in sys.argv[1:] if a != "--restart"]
    auto, far = len(args) < len(sys.argv) - 1, bool(args and REMOTE.fullmatch(args[0]))
    if len(args) > 2 or any(a.startswith("-") for a in args):
        print(__doc__.strip())
        return 0 if args in (["--help"], ["-h"]) else 2
    if os.getuid() != 0:
        print("• 需要 sudo：有些檔案只有 root 讀得到，也要停掉服務", flush=True)
        agent = os.environ.get("SSH_AUTH_SOCK") if far else None     # sudo 會清掉它，連筆電時要用你的金鑰
        os.execvp("sudo", ["sudo", *(["/usr/bin/env", f"SSH_AUTH_SOCK={agent}"] if agent else []), "/usr/bin/python3", "-I", os.path.realpath(__file__),
                           *(["--restart"] if auto else []), *(a if far and not i else os.path.abspath(a) for i, a in enumerate(args))])

    def bye(sig, _):
        if sig == signal.SIGHUP:           # 終端機關掉了，之後印什麼都會出錯
            sys.stdout = open(os.devnull, "w")
        raise Stop("被中止")
    signal.signal(signal.SIGTERM, bye)
    signal.signal(signal.SIGHUP, bye)

    services, code, dst = Services(auto), 1, None
    if services.left:
        print("• 上次沒有正常結束，這些還停著：" + "、".join([*services.ids.values(), *([services.cron] if services.cron else [])]))
    try:
        user = os.environ.get("SUDO_USER") or "root"
        home = pwd.getpwnam(user).pw_dir
        src = os.path.realpath(args[1] if len(args) > 1 else f"{home}/DATA")
        if not os.path.isdir(src):
            die(f"找不到 {show(src)}")
        if far:
            dst = Laptop(args[0], user)
            dst.connect()
        else:
            system = disks(mount_of("/")[0]) | disks(mount_of(src)[0])
            usb = os.path.realpath(args[0]) if args else find_usb(system)
            if not os.path.isdir(usb):
                die(f"找不到 {show(usb)}")
            dev, fs, _ = mount_of(usb)
            mine = disks(dev)
            if not mine or mine & system:
                die(f"{show(usb)} 不是外接的 USB，刷機會一起清掉。可能是 USB 沒有掛上，請在檔案管理員點開它")
            dst = Usb(usb, fs)
        work(src, dst, services, user, home)
        code = 0
    except KeyboardInterrupt:
        clear()
        print("\n✘ 已中斷\n✘ 還不能刷機")
        code = 130
    except Stop as e:
        clear()
        print(f"\n✘ {e}\n✘ 還不能刷機")
    finally:
        try:
            if dst:
                dst.close()
        except (OSError, subprocess.SubprocessError, KeyboardInterrupt):
            pass
        finally:
            services.start(code == 0)
    return code


if __name__ == "__main__":
    for s in (sys.stdout, sys.stderr):
        s.reconfigure(encoding="utf-8", errors="replace")
    sys.exit(main())
