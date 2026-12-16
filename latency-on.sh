#!/bin/bash
# =============================================================================
# latency-on.sh — Enable low latency audio mode for DAW work
# Usage: latency-on.sh [-alsa] [-noschedule] [-exclusive] [quantum] [samplerate]
#
#   Without flags: low latency with ALL sound cards on, the Behringer UMC204HD in
#   PipeWire and system76-scheduler running (the DAWs are excluded).
#   The CPU is always kept out of deep C-states (/dev/cpu_dma_latency = 0) —
#   the same as REAPER's "Disable power management", but for every DAW.
#   Each flag applies to this run only — run without the flag to undo it.
#
#   -alsa        Behringer OUT of PipeWire (pure ALSA, directly in the DAW)
#   -noschedule  Stop system76-scheduler
#   -exclusive   Turn off all other sound cards (internal audio chip, HDMI)
#   WirePlumber is only restarted if the Behringer's state actually changes.
#
# Examples:
#   latency-on.sh               → PipeWire, 48000/128, everything on
#   latency-on.sh 256           → PipeWire, quantum 256
#   latency-on.sh 128 44100     → PipeWire, quantum 128, rate 44100
#   latency-on.sh -alsa         → Behringer to pure ALSA
#   latency-on.sh -alsa -exclusive -noschedule  → everything stripped away
#
# SMT (hyperthreading) is turned OFF last. Changing the governor fails on
# offline threads, so the script turns SMT on temporarily first — that is why
# you can simply run it again to change quantum/rate.
# =============================================================================

set -e

if [ "$EUID" -eq 0 ]; then
    echo "✗ Run this script as your own user (not with sudo) — it calls sudo itself,"
    echo "  and PipeWire/WirePlumber must be reached in your user session."
    exit 1
fi

# --- Arguments ---
CARD_MODE="pw"
NO_SCHED=0
EXCLUSIVE=0
POS=()
for arg in "$@"; do
    case "$arg" in
        -alsa|--alsa) CARD_MODE="alsa" ;;
        -noschedule|--noschedule) NO_SCHED=1 ;;
        -exclusive|--exclusive) EXCLUSIVE=1 ;;
        -h|--help) sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "✗ Unknown flag: $arg (available: -alsa, -noschedule, -exclusive)"; exit 1 ;;
        *) POS+=("$arg") ;;
    esac
done

QUANTUM=${POS[0]:-128}
RATE=${POS[1]:-48000}
MS=$(awk "BEGIN {printf \"%.2f\", $QUANTUM/$RATE*1000}")

# --- SMT helpers ---
SMT_CTRL=/sys/devices/system/cpu/smt/control
smt_state() { cat "$SMT_CTRL" 2>/dev/null || echo "notsupported"; }
smt_set() {
    local want=$1 cur
    cur=$(smt_state)
    case "$cur" in
        on|off) ;;
        *) echo "   ⚠ SMT cannot be controlled here (status: $cur)"; return 0 ;;
    esac
    [ "$cur" = "$want" ] && return 0
    echo "$want" | sudo tee "$SMT_CTRL" > /dev/null
    sleep 1   # give the kernel time to bring the CPUs online/offline
}

# --- WirePlumber rule for the Behringer ---
CONF_NAME="51-disable-umc204hd.conf"
WP_USER_DIR="$HOME/.config/wireplumber/wireplumber.conf.d"
WP_TARGET="$WP_USER_DIR/$CONF_NAME"
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

write_wp_conf() {
    if [ -f "$SCRIPT_DIR/$CONF_NAME" ]; then
        cp "$SCRIPT_DIR/$CONF_NAME" "$WP_TARGET"
    else
        cat > "$WP_TARGET" <<'EOF'
monitor.alsa.rules = [
  {
    matches = [
      { device.name = "alsa_card.usb-BEHRINGER_UMC204HD_192k-00" }
    ]
    actions = {
      update-props = {
        device.disabled = true
      }
    }
  }
]
EOF
    fi
}

wp_set_mode() {
    local mode=$1 changed=0
    if [ "$mode" = "alsa" ]; then
        mkdir -p "$WP_USER_DIR"
        if [ -f "$WP_TARGET" ] && { [ ! -f "$SCRIPT_DIR/$CONF_NAME" ] || cmp -s "$SCRIPT_DIR/$CONF_NAME" "$WP_TARGET"; }; then
            :
        else
            write_wp_conf
            changed=1
        fi
    else
        if [ -f "$WP_TARGET" ]; then
            rm -f "$WP_TARGET"
            changed=1
        fi
    fi

    for sysconf in /etc/wireplumber/wireplumber.conf.d/$CONF_NAME /usr/share/wireplumber/wireplumber.conf.d/$CONF_NAME; do
        if [ "$mode" = "pw" ] && [ -f "$sysconf" ]; then
            echo "   ⚠ $sysconf also exists and still keeps the card out of PipeWire"
        fi
    done

    if [ "$changed" = 1 ]; then
        echo "   … restarting wireplumber"
        systemctl --user restart wireplumber
        MODE_WANT=$mode
        # Wait until PipeWire has reached the expected state (max 5 s)
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            sleep 0.5
            if pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then present=1; else present=0; fi
            [ "$MODE_WANT" = "alsa" ] && [ "$present" = 0 ] && break
            [ "$MODE_WANT" = "pw" ] && [ "$present" = 1 ] && break
            grep -qi "UMC204" /proc/asound/cards 2>/dev/null || break   # card not connected
        done
    fi

    if ! grep -qi "UMC204" /proc/asound/cards 2>/dev/null; then
        if [ "$mode" = "alsa" ]; then
            CARD_STATE="not connected (will be kept out of PipeWire when plugged in)"
        else
            CARD_STATE="not connected (will join PipeWire when plugged in)"
        fi
    elif pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then
        CARD_STATE="in PipeWire"
    else
        CARD_STATE="out of PipeWire (pure ALSA)"
    fi
    if [ "$mode" = "alsa" ] && [ "$CARD_STATE" = "in PipeWire" ]; then
        echo "   ⚠ The card is still visible in PipeWire — check pw-cli ls Device"
    fi
}

# --- Other sound cards (everything except the Behringer) ---
# Saves each card's active profile so latency-off.sh can restore it.
CARD_STATE_FILE="$HOME/.cache/latency/cards.state"
is_umc() { echo "$1" | grep -qiE "BEHRINGER|UMC204"; }
cards_active() {   # prints: card name<TAB>active profile
    LC_ALL=C pactl list cards 2>/dev/null | awk '
        /^\tName: /           { name = substr($0, index($0, "Name: ") + 6) }
        /^\tActive Profile: / { print name "\t" substr($0, index($0, "Active Profile: ") + 16) }'
}
best_profile() {   # highest-priority profile, preferably an available one (not off/pro-audio)
    LC_ALL=C pactl list cards 2>/dev/null | awk -v c="$1" '
        /^\tName: /     { cur = substr($0, index($0, "Name: ") + 6); inp = 0; next }
        cur != c        { next }
        /^\tProfiles:/  { inp = 1; next }
        /^\t[^\t]/      { inp = 0 }
        inp && /^\t\t/ {
            line = $0; sub(/^\t\t/, "", line)
            n = substr(line, 1, index(line, ": ") - 1)
            if (n == "off" || n == "pro-audio") next
            match(line, /priority: [0-9]+/); p = substr(line, RSTART + 10, RLENGTH - 10) + 0
            if (an == "" || p > ap) { ap = p; an = n }          # best regardless of availability
            if (line !~ /available: (yes|unknown)\)/) next
            if (bn == "" || p > bp) { bp = p; bn = n }          # best available
        }
        END { print (bn != "" ? bn : an) }'
}
cards_off() {
    mkdir -p "$(dirname "$CARD_STATE_FILE")"
    touch "$CARD_STATE_FILE"
    local n=0
    while IFS=$'\t' read -r card prof; do
        [ -z "$card" ] && continue
        is_umc "$card" && continue
        [ "$prof" = "off" ] && continue
        # Save only the first time, so an extra run does not save "off"
        grep -q "^$card	" "$CARD_STATE_FILE" || printf '%s\t%s\n' "$card" "$prof" >> "$CARD_STATE_FILE"
        pactl set-card-profile "$card" off && n=$((n+1))
    done < <(cards_active)
    OTHER_CARDS="turned off ($n cards)"
}
cards_on() {
    local n=0 card prof want
    while IFS=$'\t' read -r card prof; do
        [ -z "$card" ] && continue
        is_umc "$card" && continue
        [ "$prof" = "off" ] || continue
        want=""
        [ -f "$CARD_STATE_FILE" ] && want=$(awk -F'\t' -v c="$card" '$1==c {print $2; exit}' "$CARD_STATE_FILE")
        [ -z "$want" ] && want=$(best_profile "$card")
        [ -z "$want" ] && continue
        pactl set-card-profile "$card" "$want" && n=$((n+1))
    done < <(cards_active)
    rm -f "$CARD_STATE_FILE"
    OTHER_CARDS="active ($n turned back on)"
}

# --- Ask for the sudo password now, not halfway through the script ---
if ! sudo -v; then
    echo "✗ Requires sudo"; exit 1
fi

echo "🎛️  Enabling low latency audio mode..."

# --- SMT on temporarily, so the changes can be made safely ---
SMT_BEFORE=$(smt_state)
if [ "$SMT_BEFORE" = "off" ]; then
    echo "→ Turning SMT on temporarily while making changes..."
    smt_set on
fi

# --- CPU Governor (after SMT on, so every thread gets it) ---
echo "→ Setting CPU governor to performance..."
echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor > /dev/null
echo "   ✓ CPU governor: performance"

# --- Kernel Preemption ---
echo "→ Setting kernel preemption to full..."
if sudo test -f /sys/kernel/debug/sched/preempt; then
    echo full | sudo tee /sys/kernel/debug/sched/preempt > /dev/null
    echo "full" > /tmp/latency_preempt_state
    echo "   ✓ Kernel preemption: full"
else
    echo "   ⚠ Could not set preemption (debugfs not accessible)"
fi

# --- System76 Power Profile ---
echo "→ Setting system76-power to performance..."
if command -v system76-power >/dev/null; then
    sudo system76-power profile performance > /dev/null
    echo "   ✓ Power profile: performance"
else
    echo "   ⚠ system76-power not found – skipping"
fi


# --- system76-scheduler: normally running (the DAWs are excluded via exclude-daw.kdl);
#     -noschedule stops it. Without the flag it is started again if it was stopped.
SCHED_UNIT=com.system76.Scheduler
if systemctl cat "$SCHED_UNIT" >/dev/null 2>&1; then
    if [ "$NO_SCHED" = 1 ]; then
        echo "→ Stopping system76-scheduler (-noschedule)..."
        systemctl is-active --quiet "$SCHED_UNIT" && sudo systemctl stop "$SCHED_UNIT"
    else
        echo "→ system76-scheduler running (DAWs excluded)..."
        systemctl is-active --quiet "$SCHED_UNIT" || sudo systemctl start "$SCHED_UNIT"
    fi
    SCHED_STATE=$(systemctl is-active "$SCHED_UNIT" 2>/dev/null || true)   # is-active exits with 3 when stopped
    echo "   ✓ system76-scheduler: $SCHED_STATE"
else
    SCHED_STATE="not installed"
fi

# --- Behringer: ALSA or PipeWire ---
echo "→ Behringer UMC204HD: $([ "$CARD_MODE" = "alsa" ] && echo "pure ALSA" || echo "in PipeWire")..."
wp_set_mode "$CARD_MODE"
echo "   ✓ Card: $CARD_STATE"

# --- Other sound cards ---
if [ "$EXCLUSIVE" = 1 ]; then
    echo "→ Turning off other sound cards (-exclusive)..."
    cards_off
else
    echo "→ Other sound cards on..."
    cards_on
fi
echo "   ✓ Other sound cards: $OTHER_CARDS"

# --- CPU out of deep C-states (/dev/cpu_dma_latency = 0) ---
# The request only applies while the file is held open, so a small user service holds
# it open (the audio group may write). latency-off.sh stops it.
DMA_UNIT=latency-cpu-dma
echo "→ Keeping the CPU out of deep C-states (cpu_dma_latency=0)..."
if [ ! -w /dev/cpu_dma_latency ]; then
    DMA_STATE="no write access (requires the audio group)"
    echo "   ⚠ /dev/cpu_dma_latency: $DMA_STATE"
else
    if ! systemctl --user is-active --quiet "$DMA_UNIT"; then
        systemctl --user reset-failed "$DMA_UNIT" 2>/dev/null || true
        systemd-run --user --quiet --collect --unit="$DMA_UNIT" \
            bash -c 'exec 3>/dev/cpu_dma_latency && printf 0 >&3 && exec sleep infinity' || true
        sleep 0.3
    fi
    if systemctl --user is-active --quiet "$DMA_UNIT"; then
        DMA_STATE="held at 0"
        echo "   ✓ cpu_dma_latency: $DMA_STATE"
    else
        DMA_STATE="could not be started"
        echo "   ⚠ cpu_dma_latency: $DMA_STATE (see: journalctl --user -u $DMA_UNIT)"
    fi
fi

# --- PipeWire Sample Rate ---
echo "→ Setting PipeWire sample rate to $RATE..."
pw-metadata -n settings 0 clock.force-rate "$RATE" > /dev/null
echo "   ✓ Sample rate: ${RATE}Hz"

# --- PipeWire Quantum ---
echo "→ Setting PipeWire quantum to $QUANTUM..."
pw-metadata -n settings 0 clock.force-quantum "$QUANTUM" > /dev/null
echo "   ✓ Quantum: $QUANTUM samples = ${MS}ms"

# --- SMT off last ---
echo "→ Turning SMT off..."
smt_set off
SMT_NOW=$(smt_state)
echo "   ✓ SMT: $SMT_NOW"

# --- Summary ---
echo ""
echo "✅ Low latency mode active:"
echo "   CPU:         performance governor"
echo "   Preemption:  full"
echo "   Power:       performance"
echo "   SMT:         $SMT_NOW"
echo "   Scheduler:   system76-scheduler $SCHED_STATE"
echo "   C-states:    cpu_dma_latency $DMA_STATE"
echo "   Behringer:   $CARD_STATE"
echo "   Other cards: $OTHER_CARDS"
echo "   Sample rate: ${RATE}Hz"
echo "   Quantum:     $QUANTUM samples (${MS}ms)"
echo ""
echo "Current force-rate:    $(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-rate" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")"
echo "Current force-quantum: $(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-quantum" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")"
echo ""
echo "   Run latency-off.sh when done to restore normal settings."

# --- Programs worth closing ---
# Only a suggestion, nothing is closed. Measures for 2 seconds and lists programs
# that use noticeable CPU, memory or disk, or have an active audio stream.
# The DAWs, the desktop and the audio system itself are left out.
# Disk activity can only be read for your own programs. Helper processes are
# listed under the program behind them, e.g. speech-dispatcher under the browser.
suggest_closing() {
    command -v python3 >/dev/null || return 0
    echo ""
    echo "→ Checking which other programs are competing for resources..."
    python3 -I - <<'PY'
import glob, json, os, re, subprocess, time

SECONDS  = 2
CPU_PCT  = 5       # percent of one core
MEM_MB   = 1000
DISK_MBS = 1
MAX_ROWS = 8
IGNORE = re.compile(
    r"^(reaper|bitwig|yabridge|wine"                                # DAWs and plugin hosts
    r"|pipewire|wireplumber|pulseaudio|jackd"                       # audio system
    r"|cosmic-|xwayland|xdg-|dbus-|systemd|\(sd-pam\)|login|greetd" # desktop and system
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

def speech_clients():                              # pids connected to speech-dispatcher
    try:
        out = subprocess.run(["ss", "-xpH"], capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    rows = [(m.group(1), m.group(2), m.group(3), [int(p) for p in re.findall(r"pid=(\d+)", l)])
            for l in out.splitlines()
            if (m := re.search(r"(\S+) (\d+)\s+\S+ (\d+)(?:\s|$)", l))]
    peers = {peer for addr, _, peer, _ in rows if addr.endswith("/speechd.sock") and peer != "0"}
    return [p for _, inode, _, pids in rows if inode in peers for p in pids]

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
        if pid in (2, ME, os.getppid()) or f[1] == "2":   # kernel threads and this script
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
speech_owner, speech_sure = None, True
daemon = next((p for p in b if raw[p].startswith("speech-dispatch")), None)
if daemon:
    speech_owner = next((p for p in speech_clients() if is_app(p)), None)
    if speech_owner is None:
        near = {friendly(p, raw[p]): p for p in b
                if is_app(p) and abs(int(b[p][1]) - int(b[daemon][1])) <= TICK}
        if len(near) == 1:
            speech_owner, speech_sure = next(iter(near.values())), False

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
        x["audio"] = "text-to-speech" + ("" if speech_sure else " (probably)")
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
    print("   ✓ Nothing stands out")
else:
    print("💡 Consider closing before recording:")
    for _, name, why in sorted(rows, reverse=True)[:MAX_ROWS]:
        print(f"   {name[:28]:<28} {why}")
PY
}
suggest_closing || true
