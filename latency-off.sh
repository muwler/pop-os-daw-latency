#!/bin/bash
# =============================================================================
# latency-off.sh — Restore normal settings after DAW/audio work
# Usage: latency-off.sh
#
#   Everything back to normal: Behringer UMC204HD in PipeWire, all sound cards
#   on (with the profile they had), system76-scheduler running,
#   SMT on (first), powersave, balanced, PipeWire auto, and the CPU may use
#   deep C-states again (the cpu_dma_latency holder is stopped).
# =============================================================================

if [ "$EUID" -eq 0 ]; then
    echo "✗ Run this script as your own user (not with sudo) — it calls sudo itself,"
    echo "  and PipeWire/WirePlumber must be reached in your user session."
    exit 1
fi

CARD_MODE="pw"
for arg in "$@"; do
    case "$arg" in
        -h|--help) sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "✗ Unknown argument: $arg (latency-off.sh takes no arguments)"; exit 1 ;;
    esac
done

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
# pactl set-card-profile makes WirePlumber remember a profile as the user's own choice.
# On a card with separate speaker and headphone profiles (UCM), a remembered speaker
# profile stops the switch to headphones when they are plugged in. So cards_off saves
# WirePlumber's list of remembered profiles, and cards_on puts each restored card's
# entry back as it was (or removes it, if the card had none).
WP_PROFILE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/wireplumber/default-profile"
WP_PROFILE_BAK="$HOME/.cache/latency/default-profile.bak"
wp_profiles_save() {
    [ -f "$WP_PROFILE_BAK" ] && return 0   # keep the first copy, from before any card was off
    if [ -f "$WP_PROFILE_FILE" ]; then cp "$WP_PROFILE_FILE" "$WP_PROFILE_BAK"; else : > "$WP_PROFILE_BAK"; fi
}
wp_profiles_restore() {   # arguments: the cards that were turned back on
    [ -f "$WP_PROFILE_FILE" ] && [ -f "$WP_PROFILE_BAK" ] || { rm -f "$WP_PROFILE_BAK"; return 0; }
    sleep 1   # let WirePlumber save the profile change first, so it cannot overwrite the fix
    systemctl --user stop wireplumber
    local tmp; tmp=$(mktemp)
    awk -v cards="$(printf '%s\n' "$@")" -v bak="$WP_PROFILE_BAK" '
        BEGIN {
            n = split(cards, c, "\n"); for (i = 1; i <= n; i++) if (c[i] != "") want[c[i]] = 1
            while ((getline l < bak) > 0) { k = substr(l, 1, index(l, "=") - 1); if (k in want) old[k] = l }
        }
        { k = substr($0, 1, index($0, "=") - 1) }
        k != "" && (k in want) { if (k in old) { print old[k]; done[k] = 1 }; next }
        { print }
        END { for (k in old) if (!(k in done)) print old[k] }' "$WP_PROFILE_FILE" > "$tmp" \
        && cat "$tmp" > "$WP_PROFILE_FILE"
    rm -f "$tmp" "$WP_PROFILE_BAK"
    systemctl --user start wireplumber
    sleep 1   # give WirePlumber time to set the profiles up again
}
cards_off() {
    mkdir -p "$(dirname "$CARD_STATE_FILE")"
    touch "$CARD_STATE_FILE"
    wp_profiles_save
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
    local n=0 card prof want restored=()
    while IFS=$'\t' read -r card prof; do
        [ -z "$card" ] && continue
        is_umc "$card" && continue
        [ "$prof" = "off" ] || continue
        want=""
        [ -f "$CARD_STATE_FILE" ] && want=$(awk -F'\t' -v c="$card" '$1==c {print $2; exit}' "$CARD_STATE_FILE")
        [ -z "$want" ] && want=$(best_profile "$card")
        [ -z "$want" ] && continue
        pactl set-card-profile "$card" "$want" && { n=$((n+1)); restored+=("$card"); }
    done < <(cards_active)
    rm -f "$CARD_STATE_FILE"
    if [ ${#restored[@]} -gt 0 ]; then wp_profiles_restore "${restored[@]}"; else rm -f "$WP_PROFILE_BAK"; fi
    OTHER_CARDS="active ($n turned back on)"
}

# --- Ask for the sudo password now, not halfway through the script ---
if ! sudo -v; then
    echo "✗ Requires sudo"; exit 1
fi

echo "🔋 Restoring normal power/audio settings..."

# --- SMT back on (first, so the governor reaches every thread afterwards) ---
SMT_CTRL=/sys/devices/system/cpu/smt/control
SMT_STATE=$(cat "$SMT_CTRL" 2>/dev/null || echo "notsupported")
echo "→ Turning SMT on..."
if [ "$SMT_STATE" = "off" ]; then
    echo on | sudo tee "$SMT_CTRL" > /dev/null
    sleep 1
    SMT_STATE=$(cat "$SMT_CTRL" 2>/dev/null)
    echo "   ✓ SMT: $SMT_STATE ($(nproc) CPUs online)"
elif [ "$SMT_STATE" = "on" ]; then
    echo "   ✓ SMT: on (was already on)"
else
    echo "   ⚠ SMT cannot be controlled here (status: $SMT_STATE)"
fi

# --- Save current brightness before changing the power profile ---
BRIGHTNESS_FILE=$(ls /sys/class/backlight/*/brightness 2>/dev/null | head -1)
if [ -n "$BRIGHTNESS_FILE" ]; then
    CURRENT_BRIGHTNESS=$(cat "$BRIGHTNESS_FILE")
    echo "→ Saving brightness: $CURRENT_BRIGHTNESS"
fi

# --- CPU Governor ---
echo "→ Restoring CPU governor to powersave..."
echo powersave | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor > /dev/null
echo "   ✓ CPU governor: powersave"

# --- Kernel Preemption ---
echo "→ Restoring kernel preemption..."
PREEMPT_FILE="/sys/kernel/debug/sched/preempt"

if sudo test -f "$PREEMPT_FILE"; then
    AVAILABLE_MODES=$(sudo cat "$PREEMPT_FILE" 2>/dev/null)
    
    if [[ "$AVAILABLE_MODES" == *"lazy"* ]]; then
        echo "lazy" | sudo tee "$PREEMPT_FILE" > /dev/null
        echo "   ✓ Kernel preemption: lazy"
        TARGET_PREEMPT="lazy"
    elif [[ "$AVAILABLE_MODES" == *"voluntary"* ]]; then
        echo "voluntary" | sudo tee "$PREEMPT_FILE" > /dev/null
        echo "   ✓ Kernel preemption: voluntary"
        TARGET_PREEMPT="voluntary"
    else
        echo "   ⚠ Unknown format. Leaving preemption as it is."
        TARGET_PREEMPT="unchanged"
    fi
else
    echo "   ⚠ Could not set preemption (debugfs not accessible)"
    TARGET_PREEMPT="not supported"
fi
sudo rm -f /tmp/latency_preempt_state

# --- System76 Power Profile ---
echo "→ Restoring system76-power to balanced..."
if command -v system76-power >/dev/null; then
    sudo system76-power profile balanced > /dev/null 2>&1
    echo "   ✓ Power profile: balanced"
else
    echo "   ⚠ system76-power command not found"
fi


# --- Restore brightness ---
if [ -n "$BRIGHTNESS_FILE" ] && [ -n "$CURRENT_BRIGHTNESS" ]; then
    echo "→ Restoring brightness to $CURRENT_BRIGHTNESS..."
    echo "$CURRENT_BRIGHTNESS" | sudo tee "$BRIGHTNESS_FILE" > /dev/null
    echo "   ✓ Brightness restored"
fi

# --- system76-scheduler running again (if -noschedule stopped it) ---
SCHED_UNIT=com.system76.Scheduler
if systemctl cat "$SCHED_UNIT" >/dev/null 2>&1; then
    echo "→ system76-scheduler..."
    systemctl is-active --quiet "$SCHED_UNIT" || sudo systemctl start "$SCHED_UNIT"
    SCHED_STATE=$(systemctl is-active "$SCHED_UNIT" 2>/dev/null || true)
    echo "   ✓ system76-scheduler: $SCHED_STATE"
else
    SCHED_STATE="not installed"
fi

# --- CPU may use deep C-states again ---
echo "→ Releasing cpu_dma_latency..."
systemctl --user stop latency-cpu-dma 2>/dev/null || true
echo "   ✓ C-states: normal"

# --- Restoring PipeWire to auto settings ---
echo "→ Restoring PipeWire to auto settings..."
# Runs as your normal user without sudo, so it can reach your PipeWire session
pw-metadata -n settings 0 clock.force-rate 0 >/dev/null 2>&1
pw-metadata -n settings 0 clock.force-quantum 0 >/dev/null 2>&1
echo "   ✓ Sample rate: auto"
echo "   ✓ Quantum: auto"

# --- Behringer: back into PipeWire, or out of PipeWire with -alsa ---
CONF_NAME="51-disable-umc204hd.conf"
WP_USER_DIR="$HOME/.config/wireplumber/wireplumber.conf.d"
WP_TARGET="$WP_USER_DIR/$CONF_NAME"
WP_CHANGED=0
if [ "$CARD_MODE" = "pw" ]; then
    echo "→ Behringer UMC204HD back into PipeWire..."
    if [ -f "$WP_TARGET" ]; then
        rm -f "$WP_TARGET"
        WP_CHANGED=1
    fi
    for sysconf in /etc/wireplumber/wireplumber.conf.d/$CONF_NAME /usr/share/wireplumber/wireplumber.conf.d/$CONF_NAME; do
        [ -f "$sysconf" ] && echo "   ⚠ $sysconf also exists and still keeps the card out of PipeWire"
    done
else
    echo "→ Behringer UMC204HD out of PipeWire (pure ALSA)..."
    if [ ! -f "$WP_TARGET" ]; then
        mkdir -p "$WP_USER_DIR"
        cat > "$WP_TARGET" <<'EOF2'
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
EOF2
        WP_CHANGED=1
    fi
fi
if [ "$WP_CHANGED" = 1 ]; then
    echo "   … restarting wireplumber"
    systemctl --user restart wireplumber
    MODE_WANT=$CARD_MODE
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
    if [ "$CARD_MODE" = "alsa" ]; then
        CARD_STATE="not connected (will be kept out of PipeWire when plugged in)"
    else
        CARD_STATE="not connected (will join PipeWire when plugged in)"
    fi
elif pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then
    CARD_STATE="in PipeWire"
else
    CARD_STATE="out of PipeWire (pure ALSA)"
fi
echo "   ✓ Card: $CARD_STATE"

# --- Other sound cards back on ---
echo "→ Turning other sound cards back on..."
cards_on
echo "   ✓ Other sound cards: $OTHER_CARDS"

echo ""
echo "✅ Normal mode restored:"
echo "   CPU:         powersave governor"
echo "   SMT:         $SMT_STATE"
echo "   Behringer:   $CARD_STATE"
echo "   Other cards: $OTHER_CARDS"
echo "   Preemption:  $TARGET_PREEMPT"
echo "   Power:       balanced"
echo "   Scheduler:   system76-scheduler $SCHED_STATE"
echo "   C-states:    normal"
echo "   Brightness:  preserved"
echo "   Sample rate: auto"
echo "   Quantum:     auto"
