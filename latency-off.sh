#!/bin/bash
# =============================================================================
# latency-off.sh — Gendan normale indstillinger efter DAW/lydarbejde
# Usage: latency-off.sh
#
#   Alt tilbage til normal: Behringer UMC204HD i PipeWire, alle lydkort
#   tændt (med den profil de havde), system76-scheduler kørende,
#   SMT til (først), powersave, balanced, PipeWire auto, CPU'en må igen
#   bruge dybe C-states (cpu_dma_latency-holderen stoppes).
# =============================================================================

if [ "$EUID" -eq 0 ]; then
    echo "✗ Kør scriptet som din egen bruger (ikke med sudo) — det bruger sudo selv,"
    echo "  og PipeWire/WirePlumber skal rammes i din brugersession."
    exit 1
fi

CARD_MODE="pw"
for arg in "$@"; do
    case "$arg" in
        -h|--help) sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "✗ Ukendt argument: $arg (latency-off.sh tager ingen argumenter)"; exit 1 ;;
    esac
done

# --- Andre lydkort (alt undtagen Behringer'en) ---
# Gemmer kortenes aktive profil, så latency-off.sh kan sætte dem tilbage.
CARD_STATE_FILE="$HOME/.cache/latency/cards.state"
is_umc() { echo "$1" | grep -qiE "BEHRINGER|UMC204"; }
cards_active() {   # udskriver: kortnavn<TAB>aktiv profil
    LC_ALL=C pactl list cards 2>/dev/null | awk '
        /^\tName: /           { name = substr($0, index($0, "Name: ") + 6) }
        /^\tActive Profile: / { print name "\t" substr($0, index($0, "Active Profile: ") + 16) }'
}
best_profile() {   # højeste-prioritet profil, helst en tilgængelig (ikke off/pro-audio)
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
            if (an == "" || p > ap) { ap = p; an = n }          # bedste uanset tilgængelighed
            if (line !~ /available: (yes|unknown)\)/) next
            if (bn == "" || p > bp) { bp = p; bn = n }          # bedste tilgængelige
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
        # Gem kun første gang, så en ekstra kørsel ikke gemmer "off"
        grep -q "^$card	" "$CARD_STATE_FILE" || printf '%s\t%s\n' "$card" "$prof" >> "$CARD_STATE_FILE"
        pactl set-card-profile "$card" off && n=$((n+1))
    done < <(cards_active)
    OTHER_CARDS="slået fra ($n kort)"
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
    OTHER_CARDS="aktive ($n slået til igen)"
}

# --- Sudo-adgangskode med det samme, ikke midt i scriptet ---
if ! sudo -v; then
    echo "✗ Kræver sudo"; exit 1
fi

echo "🔋 Restoring normal power/audio settings..."

# --- SMT til igen (først, så governor rammer alle tråde bagefter) ---
SMT_CTRL=/sys/devices/system/cpu/smt/control
SMT_STATE=$(cat "$SMT_CTRL" 2>/dev/null || echo "notsupported")
echo "→ Slår SMT til..."
if [ "$SMT_STATE" = "off" ]; then
    echo on | sudo tee "$SMT_CTRL" > /dev/null
    sleep 1
    SMT_STATE=$(cat "$SMT_CTRL" 2>/dev/null)
    echo "   ✓ SMT: $SMT_STATE ($(nproc) CPU'er online)"
elif [ "$SMT_STATE" = "on" ]; then
    echo "   ✓ SMT: on (var allerede til)"
else
    echo "   ⚠ SMT kan ikke styres her (status: $SMT_STATE)"
fi

# --- Gem nuværende lysstyrke før ændring af strømprofil ---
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
        echo "   ⚠ Ukendt format. Lader preemption være."
        TARGET_PREEMPT="Uændret"
    fi
else
    echo "   ⚠ Kunne ikke indstille preemption (debugfs ikke tilgængelig)"
    TARGET_PREEMPT="Ikke understøttet"
fi
sudo rm -f /tmp/latency_preempt_state

# --- System76 Power Profile ---
echo "→ Restoring system76-power to balanced..."
if command -v system76-power >/dev/null; then
    sudo system76-power profile balanced > /dev/null 2>&1
    echo "   ✓ Power profile: balanced"
else
    echo "   ⚠ system76-power kommando ikke fundet"
fi


# --- Gendan lysstyrke ---
if [ -n "$BRIGHTNESS_FILE" ] && [ -n "$CURRENT_BRIGHTNESS" ]; then
    echo "→ Restoring brightness to $CURRENT_BRIGHTNESS..."
    echo "$CURRENT_BRIGHTNESS" | sudo tee "$BRIGHTNESS_FILE" > /dev/null
    echo "   ✓ Brightness restored"
fi

# --- system76-scheduler kører igen (hvis -noschedule stoppede den) ---
SCHED_UNIT=com.system76.Scheduler
if systemctl cat "$SCHED_UNIT" >/dev/null 2>&1; then
    echo "→ system76-scheduler..."
    systemctl is-active --quiet "$SCHED_UNIT" || sudo systemctl start "$SCHED_UNIT"
    SCHED_STATE=$(systemctl is-active "$SCHED_UNIT" 2>/dev/null || true)
    echo "   ✓ system76-scheduler: $SCHED_STATE"
else
    SCHED_STATE="ikke installeret"
fi

# --- CPU må igen bruge dybe C-states ---
echo "→ Frigiver cpu_dma_latency..."
systemctl --user stop latency-cpu-dma 2>/dev/null || true
echo "   ✓ C-states: normale"

# --- Restoring PipeWire to auto settings ---
echo "→ Restoring PipeWire to auto settings..."
# Kører som normal bruger uden sudo, så den kan ramme din PipeWire-session
pw-metadata -n settings 0 clock.force-rate 0 >/dev/null 2>&1
pw-metadata -n settings 0 clock.force-quantum 0 >/dev/null 2>&1
echo "   ✓ Sample rate: auto"
echo "   ✓ Quantum: auto"

# --- Behringer: tilbage i PipeWire, eller ud af PipeWire med -alsa ---
CONF_NAME="51-disable-umc204hd.conf"
WP_USER_DIR="$HOME/.config/wireplumber/wireplumber.conf.d"
WP_TARGET="$WP_USER_DIR/$CONF_NAME"
WP_CHANGED=0
if [ "$CARD_MODE" = "pw" ]; then
    echo "→ Behringer UMC204HD tilbage i PipeWire..."
    if [ -f "$WP_TARGET" ]; then
        rm -f "$WP_TARGET"
        WP_CHANGED=1
    fi
    for sysconf in /etc/wireplumber/wireplumber.conf.d/$CONF_NAME /usr/share/wireplumber/wireplumber.conf.d/$CONF_NAME; do
        [ -f "$sysconf" ] && echo "   ⚠ $sysconf findes også og holder stadig kortet ude af PipeWire"
    done
else
    echo "→ Behringer UMC204HD ud af PipeWire (ren ALSA)..."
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
    echo "   … genstarter wireplumber"
    systemctl --user restart wireplumber
    MODE_WANT=$CARD_MODE
    # Vent til PipeWire har nået den forventede tilstand (max 5 sek)
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 0.5
        if pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then present=1; else present=0; fi
        [ "$MODE_WANT" = "alsa" ] && [ "$present" = 0 ] && break
        [ "$MODE_WANT" = "pw" ] && [ "$present" = 1 ] && break
        grep -qi "UMC204" /proc/asound/cards 2>/dev/null || break   # kortet ikke tilsluttet
    done
fi
if ! grep -qi "UMC204" /proc/asound/cards 2>/dev/null; then
    if [ "$CARD_MODE" = "alsa" ]; then
        CARD_STATE="ikke tilsluttet (holdes ude af PipeWire når det sættes i)"
    else
        CARD_STATE="ikke tilsluttet (kommer med i PipeWire når det sættes i)"
    fi
elif pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then
    CARD_STATE="i PipeWire"
else
    CARD_STATE="ude af PipeWire (ren ALSA)"
fi
echo "   ✓ Kort: $CARD_STATE"

# --- Andre lydkort tilbage ---
echo "→ Tænder andre lydkort igen..."
cards_on
echo "   ✓ Andre lydkort: $OTHER_CARDS"

echo ""
echo "✅ Normal mode restored:"
echo "   CPU:         powersave governor"
echo "   SMT:         $SMT_STATE"
echo "   Behringer:   $CARD_STATE"
echo "   Andre kort:  $OTHER_CARDS"
echo "   Preemption:  $TARGET_PREEMPT"
echo "   Power:       balanced"
echo "   Scheduler:   system76-scheduler $SCHED_STATE"
echo "   C-states:    normale"
echo "   Brightness:  preserved"
echo "   Sample rate: auto"
echo "   Quantum:     auto"
