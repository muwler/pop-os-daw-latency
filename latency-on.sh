#!/bin/bash
# =============================================================================
# latency-on.sh — Enable low latency audio mode for DAW work
# Usage: latency-on.sh [-alsa] [-noschedule] [-exclusive] [quantum] [samplerate]
#
#   Uden flag: low latency med ALLE lydkort tændt, Behringer UMC204HD i
#   PipeWire og system76-scheduler kørende (DAW'erne er undtaget).
#   CPU'en holdes altid ude af dybe C-states (/dev/cpu_dma_latency = 0) —
#   det samme som REAPERs "Disable power management", men for alle DAW'er.
#   Hvert flag gælder kun for denne kørsel — kør uden flaget for at ophæve det.
#
#   -alsa        Behringer'en UDE af PipeWire (ren ALSA direkte i DAW'en)
#   -noschedule  Stop system76-scheduler
#   -exclusive   Sluk alle andre lydkort (intern lydchip, HDMI)
#   Wireplumber genstartes kun hvis Behringer'ens tilstand faktisk skifter.
#
# Examples:
#   latency-on.sh               → PipeWire, 48000/512, alt tændt
#   latency-on.sh 128           → PipeWire, quantum 128
#   latency-on.sh 128 44100     → PipeWire, quantum 128, rate 44100
#   latency-on.sh -alsa         → Behringer til ren ALSA
#   latency-on.sh -alsa -exclusive -noschedule  → alt skåret væk
#
# SMT (hyperthreading) slås FRA til sidst. Governor-skiftet fejler på
# offline-tråde, så scriptet slår SMT midlertidigt til først — derfor kan
# scriptet også bare køres igen for at skifte quantum/rate.
# =============================================================================

set -e

if [ "$EUID" -eq 0 ]; then
    echo "✗ Kør scriptet som din egen bruger (ikke med sudo) — det bruger sudo selv,"
    echo "  og PipeWire/WirePlumber skal rammes i din brugersession."
    exit 1
fi

# --- Argumenter ---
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
        -*) echo "✗ Ukendt flag: $arg (findes: -alsa, -noschedule, -exclusive)"; exit 1 ;;
        *) POS+=("$arg") ;;
    esac
done

QUANTUM=${POS[0]:-512}
RATE=${POS[1]:-48000}
MS=$(awk "BEGIN {printf \"%.2f\", $QUANTUM/$RATE*1000}")

# --- SMT-hjælpere ---
SMT_CTRL=/sys/devices/system/cpu/smt/control
smt_state() { cat "$SMT_CTRL" 2>/dev/null || echo "notsupported"; }
smt_set() {
    local want=$1 cur
    cur=$(smt_state)
    case "$cur" in
        on|off) ;;
        *) echo "   ⚠ SMT kan ikke styres her (status: $cur)"; return 0 ;;
    esac
    [ "$cur" = "$want" ] && return 0
    echo "$want" | sudo tee "$SMT_CTRL" > /dev/null
    sleep 1   # giv kernen tid til at få CPU'erne online/offline
}

# --- WirePlumber-regel for Behringer ---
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
            echo "   ⚠ $sysconf findes også og holder stadig kortet ude af PipeWire"
        fi
    done

    if [ "$changed" = 1 ]; then
        echo "   … genstarter wireplumber"
        systemctl --user restart wireplumber
        MODE_WANT=$mode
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
        if [ "$mode" = "alsa" ]; then
            CARD_STATE="ikke tilsluttet (holdes ude af PipeWire når det sættes i)"
        else
            CARD_STATE="ikke tilsluttet (kommer med i PipeWire når det sættes i)"
        fi
    elif pw-cli ls Device 2>/dev/null | grep -qi "UMC204"; then
        CARD_STATE="i PipeWire"
    else
        CARD_STATE="ude af PipeWire (ren ALSA)"
    fi
    if [ "$mode" = "alsa" ] && [ "$CARD_STATE" = "i PipeWire" ]; then
        echo "   ⚠ Kortet er stadig synligt i PipeWire — tjek pw-cli ls Device"
    fi
}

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

echo "🎛️  Enabling low latency audio mode..."

# --- SMT midlertidigt til, så ændringerne kan laves sikkert ---
SMT_BEFORE=$(smt_state)
if [ "$SMT_BEFORE" = "off" ]; then
    echo "→ SMT midlertidigt til mens der ændres..."
    smt_set on
fi

# --- CPU Governor (efter SMT on, så alle tråde får den) ---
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
    echo "   ⚠ system76-power ikke fundet – springer over"
fi


# --- system76-scheduler: kører normalt (DAW'erne er undtaget via exclude-daw.kdl);
#     -noschedule stopper den. Uden flaget startes den igen, hvis den var stoppet.
SCHED_UNIT=com.system76.Scheduler
if systemctl cat "$SCHED_UNIT" >/dev/null 2>&1; then
    if [ "$NO_SCHED" = 1 ]; then
        echo "→ Stopper system76-scheduler (-noschedule)..."
        systemctl is-active --quiet "$SCHED_UNIT" && sudo systemctl stop "$SCHED_UNIT"
    else
        echo "→ system76-scheduler kører (DAW'er undtaget)..."
        systemctl is-active --quiet "$SCHED_UNIT" || sudo systemctl start "$SCHED_UNIT"
    fi
    SCHED_STATE=$(systemctl is-active "$SCHED_UNIT" 2>/dev/null || true)   # is-active giver exit 3 når stoppet
    echo "   ✓ system76-scheduler: $SCHED_STATE"
else
    SCHED_STATE="ikke installeret"
fi

# --- Behringer: ALSA eller PipeWire ---
echo "→ Behringer UMC204HD: $([ "$CARD_MODE" = "alsa" ] && echo "ren ALSA" || echo "i PipeWire")..."
wp_set_mode "$CARD_MODE"
echo "   ✓ Kort: $CARD_STATE"

# --- Andre lydkort ---
if [ "$EXCLUSIVE" = 1 ]; then
    echo "→ Slår andre lydkort fra (-exclusive)..."
    cards_off
else
    echo "→ Andre lydkort tændt..."
    cards_on
fi
echo "   ✓ Andre lydkort: $OTHER_CARDS"

# --- CPU ude af dybe C-states (/dev/cpu_dma_latency = 0) ---
# Kravet gælder kun mens filen holdes åben, så en lille bruger-service holder
# den åben (gruppen audio må skrive). latency-off.sh stopper den.
DMA_UNIT=latency-cpu-dma
echo "→ Holder CPU'en ude af dybe C-states (cpu_dma_latency=0)..."
if [ ! -w /dev/cpu_dma_latency ]; then
    DMA_STATE="ingen skriveadgang (kræver gruppen audio)"
    echo "   ⚠ /dev/cpu_dma_latency: $DMA_STATE"
else
    if ! systemctl --user is-active --quiet "$DMA_UNIT"; then
        systemctl --user reset-failed "$DMA_UNIT" 2>/dev/null || true
        systemd-run --user --quiet --collect --unit="$DMA_UNIT" \
            bash -c 'exec 3>/dev/cpu_dma_latency && printf 0 >&3 && exec sleep infinity' || true
        sleep 0.3
    fi
    if systemctl --user is-active --quiet "$DMA_UNIT"; then
        DMA_STATE="holdt på 0"
        echo "   ✓ cpu_dma_latency: $DMA_STATE"
    else
        DMA_STATE="kunne ikke startes"
        echo "   ⚠ cpu_dma_latency: $DMA_STATE (se: journalctl --user -u $DMA_UNIT)"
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

# --- SMT fra til sidst ---
echo "→ Slår SMT fra..."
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
echo "   Andre kort:  $OTHER_CARDS"
echo "   Sample rate: ${RATE}Hz"
echo "   Quantum:     $QUANTUM samples (${MS}ms)"
echo ""
echo "Aktuel force-rate:    $(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-rate" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")"
echo "Aktuel force-quantum: $(pw-metadata -n settings 0 2>/dev/null | grep "clock.force-quantum" | sed -n "s/.*value:'\([^']*\)'.*/\1/p")"
echo ""
echo "   Run latency-off.sh when done to restore normal settings."
