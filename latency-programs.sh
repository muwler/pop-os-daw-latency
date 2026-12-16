#!/bin/bash
# =============================================================================
# latency-programs.sh — List programs worth closing before recording
# Usage: latency-programs.sh   (also called by latency-on.sh and latency-status.sh)
#
#   Only a suggestion, nothing is closed. Measures for 2 seconds and lists programs
#   that use noticeable CPU, memory or disk, or have an active audio stream.
#   The DAWs, the desktop and the audio system itself are left out.
#   Disk activity can only be read for your own programs. Helper processes are
#   listed under the program behind them, e.g. speech-dispatcher under the browser.
# =============================================================================

if ! command -v python3 >/dev/null; then
    echo "   — python3 not installed"
    exit 0
fi

exec python3 -I - <<'PY'
import glob, json, os, re, subprocess, sys, time

# Colours as in latency-status.sh, but only in a terminal
GREEN, YELLOW, RESET = ("\033[0;32m", "\033[0;33m", "\033[0m") if sys.stdout.isatty() else ("", "", "")

SECONDS  = 2
CPU_PCT  = 5       # percent of one core
MEM_MB   = 1000
DISK_MBS = 1
MAX_ROWS = 8
IGNORE = re.compile(
    r"^(reaper|bitwig|yabridge|wine"                                # DAWs and plugin hosts
    r"|pipewire|wireplumber|pulseaudio|jackd"                       # audio system
    r"|cosmic-|xwayland|xdg-|dbus-|systemd|\(sd-pam\)|login|greetd" # desktop and system
    r"|latency-"                                                    # these scripts
    r"|gvfs|polkit|networkmanager|wpa_supplicant|system76-|sudo$)", re.I)
SPEECH = re.compile(r"^(speech-dispatch|sd_)")     # text-to-speech service and its modules
HELPER = re.compile(r"^(WebKit\w*Process|bwrap$|chrome_crashpad)")
INTERPRETER = re.compile(r"^(python[\d.]*|node|perl|ruby|bash|sh|dash)$")
TICK, PAGE, ME = os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE"), os.getpid()

def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()

def name_of(pid, comm):
    try:
        argv = [a for a in read(f"/proc/{pid}/cmdline").split("\0") if a]
    except OSError:
        argv = []
    if comm.startswith("qemu-system"):
        m = re.search(r"guest=([^,\0]+)", "\0".join(argv))
        return f"VM {m.group(1)}" if m else comm
    try:
        exe = os.path.basename(os.readlink(f"/proc/{pid}/exe").replace(" (deleted)", ""))
    except OSError:
        return comm
    if INTERPRETER.match(exe):
        script = next((a for a in argv[1:] if not a.startswith("-")), "")
        return os.path.basename(script) if "/" in script or "." in script else comm
    return exe

def desktop_names():                               # command or flatpak id -> name in the app menu
    names, home = {}, os.path.expanduser("~/.local/share")
    for d in (home, home + "/flatpak/exports/share", "/var/lib/flatpak/exports/share",
              "/usr/local/share", "/usr/share"):
        for path in sorted(glob.glob(d + "/applications/*.desktop")):
            try:
                entry = read(path).split("\n[Desktop Action")[0]
            except OSError:
                continue
            kv = dict(re.findall(r"^(Name|Exec|X-Flatpak|NoDisplay)\s*=\s*(.+)$", entry, re.M))
            if "Name" not in kv or kv.get("NoDisplay", "").strip() == "true":
                continue
            key = kv.get("X-Flatpak", "").strip()
            if not key:
                cmd = [w for w in kv.get("Exec", "").replace('"', "").split() if w != "env" and "=" not in w]
                key = os.path.basename(cmd[0]) if cmd else ""
            if key and key != "flatpak" and not INTERPRETER.match(key):
                names.setdefault(key, kv["Name"].strip())
    return names

def friendly(pid, raw):
    try:
        m = re.search(r"app-flatpak-(.+)-\d+\.scope", read(f"/proc/{pid}/cgroup"))
    except OSError:
        m = None
    return (m and MENU.get(m.group(1))) or MENU.get(raw, raw)

def speech_clients():      # pids connected to speech-dispatcher, and whether it is in use at all
    try:
        ss = subprocess.run(["ss", "-xpH"], capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return [], True                            # cannot tell: assume it is in use
    if ss.returncode:
        return [], True
    rows = [(m.group(1), m.group(2), m.group(3), [int(p) for p in re.findall(r"pid=(\d+)", l)])
            for l in ss.stdout.splitlines()
            if (m := re.search(r"(\S+) (\d+)\s+\S+ (\d+)(?:\s|$)", l))]
    peers = {peer for addr, _, peer, _ in rows if addr.endswith("/speechd.sock") and peer != "0"}
    return [p for _, inode, _, pids in rows if inode in peers for p in pids], bool(peers)

def sample():
    procs = {}
    for path in glob.glob("/proc/[0-9]*/stat"):
        pid = int(path.split("/")[2])
        try:
            s = read(path)
        except OSError:
            continue
        comm = s[s.index("(") + 1:s.rindex(")")]
        f = s[s.rindex(")") + 2:].split()
        if pid in (2, ME) or f[1] == "2":          # kernel threads and this check
            continue
        disk = None
        try:
            io = dict(l.split(": ") for l in read(f"/proc/{pid}/io").splitlines())
            disk = int(io["read_bytes"]) + int(io["write_bytes"])
        except (OSError, KeyError, ValueError):
            pass
        procs[pid] = (comm, f[19], int(f[11]) + int(f[12]), int(f[21]) * PAGE, disk, int(f[1]))
    return procs

def pss(pid, rss):                                 # shared memory counted fairly
    try:
        m = re.search(r"^Pss:\s+(\d+)", read(f"/proc/{pid}/smaps_rollup"), re.M)
        return int(m.group(1)) * 1024 if m else rss
    except OSError:
        return rss

def audio_names():
    names = set()
    for what in ("sink-inputs", "source-outputs"):
        try:
            out = subprocess.run(["pactl", "-f", "json", "list", what], capture_output=True, timeout=3,
                                 env={**os.environ, "LC_ALL": "C"}).stdout
            for s in json.loads(out or b"[]"):
                p = s.get("properties", {})
                n = p.get("application.process.binary") or p.get("application.name")
                if n and not s.get("corked"):      # corked = paused
                    names.add(os.path.basename(n))
        except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
            pass
    return names

t0, a = time.monotonic(), sample()
time.sleep(SECONDS)
b, dt = sample(), time.monotonic() - t0

MENU = desktop_names()
raw  = {pid: name_of(pid, p[0]) for pid, p in b.items()}

def ignored(pid):
    return bool(IGNORE.match(raw[pid]) or IGNORE.match(b[pid][0]))

def is_app(pid):
    return pid in b and not (ignored(pid) or SPEECH.match(raw[pid]) or HELPER.match(raw[pid]))

# Who is behind the text-to-speech service? Best evidence is an open connection to it.
# Otherwise: the only program that started a process within a second of it.
speech_owner, speech_label = None, "text-to-speech"
daemon = next((p for p in b if raw[p].startswith("speech-dispatch")), None)
if daemon:
    clients, in_use = speech_clients()
    speech_owner = next((p for p in clients if is_app(p)), None)
    if speech_owner is None and not in_use:
        near = {friendly(p, raw[p]): p for p in b
                if is_app(p) and abs(int(b[p][1]) - int(b[daemon][1])) <= TICK}
        if len(near) == 1:
            speech_owner, speech_label = next(iter(near.values())), "text-to-speech (probably)"
        else:                                      # it never exits by itself
            speech_label = "left running, not in use (stop it: pkill -f speech-dispatcher)"

def owner(pid):                                    # the program a process belongs to
    if SPEECH.match(raw[pid]):
        return speech_owner or daemon or pid
    p = pid
    while p in b and HELPER.match(raw[p]):
        p = b[p][5]
    return p if is_app(p) else pid

apps, by_raw = {}, {}
def app(name):
    return apps.setdefault(name, {"cpu": 0.0, "rss": 0, "disk": 0.0, "audio": None, "pids": []})

for pid, (comm, start, cpu, rss, disk, _) in b.items():
    if ignored(pid):
        continue
    boss = owner(pid)
    name = friendly(boss, raw[boss])
    by_raw.setdefault(raw[pid].lower(), name)
    x = app(name)
    x["rss"] += rss
    x["pids"].append((pid, rss))
    old = a.get(pid)
    if old and old[1] == start:
        x["cpu"] += (cpu - old[2]) / TICK / dt * 100
        if disk is not None and old[4] is not None:
            x["disk"] += (disk - old[4]) / dt / 1e6

for n in audio_names():
    if IGNORE.match(n):
        continue
    x = app(by_raw.get(n.lower(), n))
    if not SPEECH.match(n):
        x["audio"] = "audio"
    elif not x["audio"]:
        x["audio"] = speech_label
if "easyeffects" in by_raw:                        # processes all audio while it runs
    app(by_raw["easyeffects"])["audio"] = "audio"

rows = []
for name, x in apps.items():
    mem = x["rss"] / 1e6
    if mem >= MEM_MB:
        mem = sum(pss(p, r) for p, r in x["pids"]) / 1e6
    why = []
    if x["audio"]:            why.append(x["audio"])
    if x["cpu"] >= CPU_PCT:   why.append(f"CPU {x['cpu']:.0f}% of a core")
    if x["disk"] >= DISK_MBS: why.append(f"disk {x['disk']:.0f} MB/s")
    if mem >= MEM_MB:         why.append(f"{mem / 1000:.1f} GB memory")
    if why:
        score = 50 * (x["audio"] == "audio") + x["cpu"] + 5 * min(x["disk"], 20) + mem / 200
        rows.append((score, name, ", ".join(why)))

if not rows:
    print(f"   {GREEN}✓ Nothing stands out{RESET}")
else:
    print(f"   {YELLOW}⚠ Consider closing before recording:{RESET}")
    for _, name, why in sorted(rows, reverse=True)[:MAX_ROWS]:
        print(f"     {YELLOW}{name[:28]:<28}{RESET} {why}")
PY
