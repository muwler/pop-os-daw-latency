# Low-latency audio on Pop!_OS (REAPER / Bitwig)

Scripts, kernel parameters and a system76-scheduler exclusion for running a DAW at
low latency on Pop!_OS with PipeWire.

Built and measured on one machine: an AMD Renoir laptop with a Behringer UMC204HD,
PipeWire 1.6 and WirePlumber 0.5. Treat it as a worked example rather than a universal
tool. See [Adapting it](#adapting-it-to-your-hardware).

## The short version

If your DAW gets xruns through PipeWire on Pop!_OS, check `system76-scheduler` first. Here
it was resetting the DAW's realtime audio thread to normal priority. The fix is
[`exclude-daw.kdl`](exclude-daw.kdl).

## 1. system76-scheduler exclusion

PipeWire gave REAPER's JACK thread (`data-loop.0`) realtime priority, FIFO 83, at startup.
The scheduler then set it back to `TS` (normal scheduling) when it adjusted the nice value
of PipeWire clients. Stopping the service made the thread stay on FIFO, and so did
excluding the DAW.

```kdl
exceptions {
    include name="reaper"
    include name="BitwigAudioEngine-X64-AVX2"
}
```

**The syntax matters.** Only `include name="..."` worked here. Bare process names and
`include descends=` had no effect.

Install the full file:

```bash
sudo install -D -m 644 -o root -g root exclude-daw.kdl \
    /etc/system76-scheduler/process-scheduler/exclude-daw.kdl
sudo systemctl restart com.system76.Scheduler
```

Restart the DAW afterwards, then check that the audio thread is realtime (`FF` or `RR`,
not `TS`):

```bash
ps -L -p "$(pgrep -x reaper | head -1)" -o rtprio,cls,comm | grep -E 'data-loop|reaper/audio'
```

Bitwig's process names contain a CPU suffix such as `-X64-AVX2`. Check yours with
`ls /opt/bitwig-studio/bin` and edit the file if they differ.

Related upstream issue: [pop-os/system76-scheduler#114](https://github.com/pop-os/system76-scheduler/issues/114).

## 2. Kernel boot parameters

```
threadirqs usbcore.autosuspend=-1 rcu_nocbs=all
```

| Parameter | What it does |
|---|---|
| `threadirqs` | Runs interrupt handlers as threads, so realtime audio threads can be prioritised against them |
| `usbcore.autosuspend=-1` | Turns off USB autosuspend, so the audio interface is not put to sleep |
| `rcu_nocbs=all` | Moves RCU callbacks off the CPUs' softirq context and into kernel threads |

Pop!_OS manages these with `kernelstub`:

```bash
sudo kernelstub -a "threadirqs usbcore.autosuspend=-1 rcu_nocbs=all"   # add
sudo kernelstub -p                                                      # show
sudo kernelstub -d "threadirqs usbcore.autosuspend=-1 rcu_nocbs=all"   # remove
```

Reboot, then confirm with `cat /proc/cmdline`.

`preempt=full` is left out on purpose: the scripts switch preemption at runtime, so the
laptop only uses it while recording. The effect of each parameter was not measured
separately.

## 3. The scripts

```bash
latency-on.sh              # PipeWire, quantum 128 at 48000 Hz (the default)
latency-on.sh 256 44100    # another quantum and, optionally, sample rate
latency-on.sh -alsa        # interface taken out of PipeWire, for direct ALSA in the DAW
latency-status.sh          # show the current state
latency-programs.sh        # list programs worth closing
latency-off.sh             # back to normal
```

Run them as your normal user. They call `sudo` themselves.

| Flag | Effect | Without it |
|---|---|---|
| `-alsa` | Interface removed from PipeWire, whose quantum defaults to 1024 to save CPU | Interface in PipeWire, quantum 128 |
| `-noschedule` | Stops system76-scheduler | Scheduler running, DAWs excluded |
| `-exclusive` | Turns off all other sound cards | All cards on |

Flags apply to one run only. Running `latency-on.sh` again without a flag undoes it.

| | `latency-on.sh` | `latency-off.sh` |
|---|---|---|
| CPU governor | performance | powersave |
| Kernel preemption | full | lazy or voluntary |
| system76-power | performance | balanced |
| SMT | off | on |
| PipeWire rate and quantum | forced | automatic |
| Deep C-states | blocked | allowed |

`latency-on.sh` and `latency-status.sh` both call `latency-programs.sh`. It measures for two
seconds and lists programs worth closing:
those with an active audio stream, at least 5% of a core, 1 MB/s of disk activity or 1 GB of
memory. It never closes anything. DAWs, the desktop and the audio system are left out. Helper
processes are listed under the program behind them: a browser that has started
`speech-dispatcher` shows up as "text-to-speech". Disk activity is only visible for your own
programs. This part needs `python3`.

C-states are blocked by a small user service, `latency-cpu-dma`, that holds
`/dev/cpu_dma_latency` open at 0. Your user needs write access to that file. On this machine
that comes from the `audio` group.

Low-latency mode uses more power and makes more heat, so run `latency-off.sh` when done.

### Install

```bash
sudo install -m 755 -o root -g root latency-*.sh /usr/local/bin/
```

Do not install `51-disable-umc204hd.conf` by hand. `latency-on.sh -alsa` adds it, and it is
removed again by the next run without the flag.

`52-disable-hdmi.conf` is optional and permanently disables HDMI/DisplayPort audio. **It
matches a PCI address, so change it to your own card first** (`pactl list cards short`):

```bash
install -D -m 644 52-disable-hdmi.conf ~/.config/wireplumber/wireplumber.conf.d/52-disable-hdmi.conf
systemctl --user restart wireplumber
```

`53-thinkpad-no-ucm.conf` turns off UCM for the laptop's own sound card. With UCM the card
has one profile for the speaker and another for headphones. `latency-off.sh` restores the
saved profile with `pactl set-card-profile`, WirePlumber then remembers it as a manual
choice, and headphones are no longer picked up when plugged in. Without UCM, Speaker and
Headphones are ports on one output and switch automatically. **It also matches a PCI
address, so change it to your own card first:**

```bash
install -D -m 644 53-thinkpad-no-ucm.conf ~/.config/wireplumber/wireplumber.conf.d/53-thinkpad-no-ucm.conf
systemctl --user restart wireplumber
```

## Results

| Setup | Result |
|---|---|
| PipeWire, 128 samples | From about 40 to about 5 xruns/min on the interface input, and about 2/min in REAPER (about 22,500 cycles/min) |
| ALSA, 64 samples | Stable |

The PipeWire figures are for all the changes up to that point together, including moving the
interface to its own USB controller. They were taken before the C-state block was added,
which removed the last remaining problems.

## Other things that mattered

- **USB:** the interface shared a USB-C hub with a 12 Mbit/s audio device. It now has a
  controller to itself. Check with `lsusb -t`.
- **REAPER's JACK settings:** set RT priority to a fixed value such as 50, not "automatic
  from JACK". With automatic, REAPER's `mediaafx` threads got no realtime priority.
- **REAPER's inputs:** with 8 inputs and auto-connect, REAPER also connected to the laptop's
  internal microphones, which caused resyncs. Use only as many as you need.

Tried without measurable benefit:

- `chrt -f -p 90` on the USB interrupt thread.

Tried and removed again:

- A WirePlumber rule with `api.alsa.headroom = 0` and `disable-batch = true`.

## Adapting it to your hardware

- **Another audio interface:** the scripts look for `UMC204` and `BEHRINGER`, and the
  WirePlumber rule uses the full device name. Replace them in all three scripts and in
  `51-disable-umc204hd.conf`. `latency-status.sh` also looks for `U192k` in the log.
- **Another distribution:** without system76-power or system76-scheduler, those steps are
  skipped. Set the boot parameters through your own bootloader instead of `kernelstub`.

If a sound card stays silent afterwards, run `latency-off.sh`. WirePlumber remembers a card
profile that was set to `off`, even across reboots.
