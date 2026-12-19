#!/bin/bash
# =============================================================================
# latency-status.sh — Show current audio/latency system status at a glance
# =============================================================================

RESET='\033[0m'
BOLD='\033[1m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'

echo -e "${BOLD}╔══════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}║        Audio Latency Status              ║${RESET}"
echo -e "${BOLD}╚══════════════════════════════════════════╝${RESET}"
echo ""

# Sudo is used to read preemption — ask right away
sudo -v 2>/dev/null

# --- CPU Governor ---
echo -e "${CYAN}── CPU Governor ──────────────────────────────${RESET}"
GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)
if [ "$GOV" = "performance" ]; then
    echo -e "   ${GREEN}✓ $GOV${RESET} (good for audio)"
else
    echo -e "   ${YELLOW}⚠ ${GOV:-unknown}${RESET} (may cause xruns — run latency-on.sh)"
fi

# --- SMT ---
echo -e "${CYAN}── SMT (hyperthreading) ──────────────────────${RESET}"
SMT=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo "notsupported")
if [ "$SMT" = "off" ]; then
    echo -e "   ${GREEN}✓ off${RESET} ($(nproc) CPUs online — low latency)"
elif [ "$SMT" = "on" ]; then
    echo -e "   ${YELLOW}⚠ on${RESET} ($(nproc) CPUs online — normal mode)"
else
    echo -e "   — $SMT"
fi

# --- Kernel Preemption ---
echo -e "${CYAN}── Kernel Preemption ─────────────────────────${RESET}"
if sudo test -r /sys/kernel/debug/sched/preempt 2>/dev/null; then
    PREEMPT=$(sudo cat /sys/kernel/debug/sched/preempt 2>/dev/null)
    if echo "$PREEMPT" | grep -q "(full)"; then
        echo -e "   ${GREEN}✓ full${RESET} (best for audio)"
    elif echo "$PREEMPT" | grep -q "(lazy)"; then
        echo -e "   ${YELLOW}⚠ lazy${RESET} (power saving — normal mode)"
    elif echo "$PREEMPT" | grep -q "(voluntary)"; then
        echo -e "   ${YELLOW}⚠ voluntary${RESET} (normal mode)"
    else
        # Fallback if the parenthesis match fails
        echo -e "   ${YELLOW}⚠ Active mode unclear: $PREEMPT${RESET}"
    fi
else
    echo -e "   ${YELLOW}⚠ unknown / no access${RESET}"
fi

# --- System76 Power Profile ---
echo -e "${CYAN}── Power Profile ─────────────────────────────${RESET}"
if command -v system76-power >/dev/null; then
    PROFILE=$(system76-power profile 2>/dev/null | grep "Power Profile" | awk '{print $3}')
    if [ "$PROFILE" = "Performance" ]; then
        echo -e "   ${GREEN}✓ $PROFILE${RESET}"
    else
        echo -e "   ${YELLOW}⚠ ${PROFILE:-unknown}${RESET}"
    fi
else
    echo -e "   — system76-power not installed"
fi

# --- system76-scheduler ---
echo -e "${CYAN}── system76-scheduler ────────────────────────${RESET}"
SCHED_STATE=$(systemctl is-active com.system76.Scheduler 2>/dev/null)
DAW_EXCL=/etc/system76-scheduler/process-scheduler/exclude-daw.kdl
SCHED_OK=1
if ! systemctl cat com.system76.Scheduler >/dev/null 2>&1; then
    echo "   — not installed"
elif [ "$SCHED_STATE" != "active" ]; then
    echo -e "   ${GREEN}✓ stopped${RESET}"
elif [ -f "$DAW_EXCL" ]; then
    echo -e "   ${GREEN}✓ running, DAWs excluded${RESET} (exclude-daw.kdl)"
else
    SCHED_OK=0
    echo -e "   ${RED}✗ running WITHOUT exclude-daw.kdl${RESET} — REAPER/Bitwig will lose realtime"
    echo "     sudo install -D -m 644 exclude-daw.kdl $DAW_EXCL && sudo systemctl restart com.system76.Scheduler"
fi

# --- C-states (cpu_dma_latency) ---
echo -e "${CYAN}── CPU C-states ──────────────────────────────${RESET}"
if systemctl --user is-active --quiet latency-cpu-dma; then
    DMA_OK=1
    echo -e "   ${GREEN}✓ cpu_dma_latency held at 0${RESET} (no deep C-states)"
else
    DMA_OK=0
    echo -e "   ${YELLOW}⚠ normal C-states${RESET} (normal mode — run latency-on.sh)"
fi

# --- PipeWire ---
echo -e "${CYAN}── PipeWire ───────────────────────────────────${RESET}"
PW_RUNNING=$(systemctl --user is-active pipewire 2>/dev/null)
if [ "$PW_RUNNING" = "active" ]; then
    echo -e "   ${GREEN}✓ PipeWire running${RESET}"
else
    echo -e "   ${RED}✗ PipeWire not running!${RESET}"
fi

# More robust extraction of values
FORCE=$(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-quantum" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")
FORCE_RATE=$(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-rate" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")
RATE=$(pw-metadata -n settings 0 2>/dev/null | grep "clock.rate'" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")
QUANTUM=$(pw-metadata -n settings 0 2>/dev/null | grep "clock.quantum'" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")

echo -e "   Sample rate:    ${BOLD}${RATE:-?}Hz${RESET}"
if [ -n "$FORCE_RATE" ] && [ "$FORCE_RATE" != "0" ]; then
    echo -e "   Forced rate:    ${GREEN}${BOLD}${FORCE_RATE}Hz${RESET}"
fi
echo -e "   Quantum:        ${BOLD}${QUANTUM:-?} samples${RESET}"

if [ -n "$FORCE" ] && [ "$FORCE" != "0" ]; then
    ACTIVE_RATE=${FORCE_RATE:-${RATE:-48000}}
    MS=$(awk "BEGIN {printf \"%.2f\", $FORCE/$ACTIVE_RATE*1000}")
    echo -e "   Forced quantum: ${GREEN}${BOLD}${FORCE} samples (${MS}ms)${RESET}"
else
    echo -e "   Forced quantum: ${YELLOW}none (PipeWire auto)${RESET}"
fi

# --- Behringer UMC204HD ---
echo -e "${CYAN}── Behringer UMC204HD ────────────────────────${RESET}"
WP_RULE="$HOME/.config/wireplumber/wireplumber.conf.d/51-disable-umc204hd.conf"
if ! grep -qi "UMC204" /proc/asound/cards 2>/dev/null; then
    echo -e "   ${RED}✗ Not connected (not in /proc/asound/cards)${RESET}"
elif pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then
    echo -e "   ${BOLD}PipeWire${RESET} (the card is in PipeWire — latency-on.sh)"
else
    echo -e "   ${BOLD}Pure ALSA${RESET} (kept out of PipeWire — latency-on.sh -alsa)"
fi
if [ -f "$WP_RULE" ]; then
    echo "   ALSA rule (51-disable): installed — the card is kept out of PipeWire"
else
    echo "   ALSA rule (51-disable): not installed — PipeWire may use the card"
fi

# --- Other sound cards ---
echo -e "${CYAN}── Other sound cards ─────────────────────────${RESET}"
LC_ALL=C pactl list cards 2>/dev/null | awk '
    /^\tName: /           { name = substr($0, index($0, "Name: ") + 6) }
    /^\tActive Profile: / { if (name !~ /BEHRINGER|UMC204/) print name "\t" substr($0, index($0, "Active Profile: ") + 16) }' |
while IFS=$'\t' read -r card prof; do
    if [ "$prof" = "off" ]; then
        echo -e "   ${GREEN}off${RESET}  $card"
    else
        echo -e "   ${YELLOW}on${RESET}   $card ($prof)"
    fi
done
[ -f "$HOME/.cache/latency/cards.state" ] && echo "   (saved profiles — latency-off.sh turns them back on)"

# --- DAW realtime (REAPER / Bitwig) ---
# Lists every realtime thread (SCHED_FIFO/RR) in the DAW, grouped by name
# (numbered workers such as Bitwig's audio-1..audio-16 are counted as one line).
# Equivalent to: ps -L -p $(pgrep -f 'reaper|Bitwig' | paste -sd,) -o rtprio,cls,comm | grep -E 'FF|RR'
rt_threads() {
    ps -L -p "$1" -o rtprio=,cls=,comm= 2>/dev/null | awk '
        $2=="FF" || $2=="RR" { n = $3; sub(/-[0-9]+$/, "-*", n)   # audio-1..audio-16 -> audio-*
                               k = n " (" $2 " " $1 ")"; c[k]++ }
        END { for (k in c) print (c[k] > 1 ? k " ×" c[k] : k) }' | sort
}
print_rt_list() {
    echo "$1" | while read -r t; do echo "     $t"; done
}

echo -e "${CYAN}── REAPER ────────────────────────────────────${RESET}"
REAPER_RT="none"
REAPER_PIDS=$(pgrep -x reaper | paste -sd,)
REAPER_PID=${REAPER_PIDS%%,*}
if [ -z "$REAPER_PID" ]; then
    echo "   — not running"
else
    # JACK/PipeWire: audio is processed in data-loop.0. Pure ALSA: REAPER's own reaper/audio.
    RT_LINE=$(ps -L -p "$REAPER_PID" -o rtprio=,cls=,comm= 2>/dev/null | awk '$3=="data-loop.0"{print $1" "$2" JACK"; exit}')
    [ -z "$RT_LINE" ] && RT_LINE=$(ps -L -p "$REAPER_PID" -o rtprio=,cls=,comm= 2>/dev/null | awk '$3=="reaper/audio"{print $1" "$2" ALSA"; exit}')
    RT_PRIO=$(echo "$RT_LINE" | awk '{print $1}'); RT_CLS=$(echo "$RT_LINE" | awk '{print $2}'); RT_VIA=$(echo "$RT_LINE" | awk '{print $3}')
    if [ -z "$RT_LINE" ]; then
        echo "   — no audio thread found (the audio device may be closed — press play in REAPER)"
        REAPER_RT="n/a"
    elif [ "$RT_CLS" = "FF" ] || [ "$RT_CLS" = "RR" ]; then
        echo -e "   ${GREEN}✓ audio thread realtime${RESET} (prio $RT_PRIO, $RT_CLS, via $RT_VIA)"
        REAPER_RT="ok"
    else
        echo -e "   ${RED}✗ audio thread NOT realtime${RESET} ($RT_CLS, via $RT_VIA) — check exclude-daw.kdl and restart REAPER"
        REAPER_RT="bad"
    fi
    REAPER_LIST=$(rt_threads "$REAPER_PIDS")
    if [ -n "$REAPER_LIST" ]; then
        echo "   Realtime threads:"
        print_rt_list "$REAPER_LIST"
    else
        echo -e "   ${YELLOW}⚠ no realtime threads at all${RESET}"
    fi
fi

echo -e "${CYAN}── Bitwig ────────────────────────────────────${RESET}"
BITWIG_RT="none"
BITWIG_PIDS=$(pgrep -f -i 'bitwig' | grep -vx "$$" | paste -sd,)
if [ -z "$BITWIG_PIDS" ]; then
    echo "   — not running"
else
    BITWIG_LIST=$(rt_threads "$BITWIG_PIDS")
    if [ -n "$BITWIG_LIST" ]; then
        N=$(echo "$BITWIG_LIST" | awk '{ if ($NF ~ /^×[0-9]+$/ && match($NF, /[0-9]+$/)) n += substr($NF, RSTART); else n++ } END {print n}')
        echo -e "   ${GREEN}✓ $N realtime thread(s)${RESET}"
        print_rt_list "$BITWIG_LIST"
        BITWIG_RT="ok"
    else
        echo -e "   ${RED}✗ no realtime threads${RESET} (audio engine may be stopped — or check exclude-daw.kdl and restart Bitwig)"
        BITWIG_RT="bad"
    fi
fi

# --- Recent Xruns ---
# Only lines from the Behringer count. Resyncs from the laptop's internal audio chip
# (hw:Generic*, hw:acp*) are shown separately — they do not affect the UMC.
echo -e "${CYAN}── Recent Xruns (last 10 min) ────────────────${RESET}"
XRUN_LOG=$(journalctl --user -u pipewire --since "10 minutes ago" 2>/dev/null | grep -iE "xrun|underrun|follower delay")
UMC_LOG=$(echo "$XRUN_LOG" | grep -iE "U192k|UMC204|BEHRINGER")
XRUNS=$(echo -n "$UMC_LOG" | grep -c .)
OTHER=$(( $(echo -n "$XRUN_LOG" | grep -c .) - XRUNS ))
if [ "$XRUNS" = "0" ]; then
    echo -e "   ${GREEN}✓ No xruns on UMC204HD${RESET} (in the PipeWire log)"
else
    echo -e "   ${RED}✗ $XRUNS xrun(s) on UMC204HD in last 10 minutes${RESET}"
    echo "$UMC_LOG" | tail -3 | while read -r line; do
        echo -e "   ${RED}$line${RESET}"
    done
fi
if [ "$OTHER" -gt 0 ]; then
    echo -e "   ${YELLOW}ⓘ $OTHER resync(s) from other devices (e.g. internal audio chip) — harmless for the UMC${RESET}"
fi
echo "   Tip: xruns in JACK clients (REAPER) only show in pw-top (ERR) and REAPER's own counter."

# --- Programs worth closing (measures for 2 seconds) ---
echo -e "${CYAN}── Other Programs ────────────────────────────${RESET}"
PROGRAMS="$(dirname "$(readlink -f "$0")")/latency-programs.sh"
if [ -x "$PROGRAMS" ]; then
    "$PROGRAMS"
else
    echo "   — latency-programs.sh not installed"
fi

# --- Audio Devices ---
echo -e "${CYAN}── Audio Devices ─────────────────────────────${RESET}"
wpctl status 2>/dev/null | grep -E "Audio|sink|source|input|output" | head -20 | while read -r line; do
    echo "   $line"
done

echo ""
echo -e "${BOLD}─────────────────────────────────────────────${RESET}"

# --- Summary ---
if [ "$GOV" = "performance" ] && [ -n "$FORCE" ] && [ "$FORCE" != "0" ]; then
    if [ "$SMT" = "on" ]; then
        echo -e "   ${YELLOW}${BOLD}⚠ Low latency mode active but SMT is on — run: latency-on.sh${RESET}"
    elif [ "$REAPER_RT" = "bad" ]; then
        echo -e "   ${RED}${BOLD}✗ REAPER's audio thread is not realtime — check exclude-daw.kdl and restart REAPER${RESET}"
    elif [ "$BITWIG_RT" = "bad" ]; then
        echo -e "   ${RED}${BOLD}✗ Bitwig has no realtime threads — check exclude-daw.kdl and restart Bitwig${RESET}"
    elif [ "$DMA_OK" = 0 ]; then
        echo -e "   ${YELLOW}${BOLD}⚠ Low latency mode active but cpu_dma_latency is not held — run: latency-on.sh${RESET}"
    elif [ "$SCHED_OK" = 0 ]; then
        echo -e "   ${YELLOW}${BOLD}⚠ Low latency mode active but system76-scheduler is running without the DAW exclusion${RESET}"
    elif [ "$XRUNS" = "0" ]; then
        echo -e "   ${GREEN}${BOLD}✓ System is in low latency mode${RESET}"
    else
        echo -e "   ${YELLOW}${BOLD}⚠ Low latency mode active but xruns detected${RESET}"
    fi
else
    echo -e "   ${YELLOW}${BOLD}⚠ Not in low latency mode — run: latency-on.sh${RESET}"
fi
echo ""