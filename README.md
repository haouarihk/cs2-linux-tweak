# ULTIMATE GUIDE FOR CS2 ON LINUX

Step-by-step guide to get Counter-Strike 2 running with minimal input latency on
Linux. Covers audio tuning, CPU pinning, display latency, and the low-latency
layer. Written for dual-CCD AMD Ryzen 9 7950X3D with NVIDIA, but the audio
sections work on any machine.

---

## 1. Requirements

### Mandatory

| What | Why | Verify |
|---|---|---|
| **Wayland session** | XWayland adds a compositor hop; native Wayland gives you the lowest display path | `echo $XDG_SESSION_TYPE` → `wayland` |
| **Pipewire or PulseAudio** | audio stack (PipeWire strongly recommended) | `pactl info \| grep 'Server Name'` |
| **sudo access** | IRQ/CPU writes, systemd, sysctl | `sudo -n true` |
| **util-linux** (`taskset`) | CPU affinity pinning | `taskset --version` |
| **game-performance** or similar gamemode wrapper | governor boost + scheduler hints | `command -v game-performance` or install from your distro's repos |

### Recommended

| What | Why |
|---|---|
| **NVIDIA driver + nvidia-settings** | GPU power management tuning |
| **gamemode** (`gamemoderun`) | Extra scheduler/game optimizations if not using `game-performance` |
| **low-latency-layer** (Step 2) | Frame pacing and display latency improvements at the driver level |

### AMD Ryzen 9 7950X3D — BIOS Requirements

> **Disable Hyper-Threading / SMT in BIOS before using this guide.**
>
> With SMT enabled, Linux exposes 32 CPUs where thread siblings share a physical
> core. `taskset -c 0-7` would then pin to only **4 physical cores + 4 idle
> siblings** — half the pinning effort is wasted. With SMT off, every CPU
> number maps to its own physical core.
>
> BIOS: `Advanced → CPU Configuration → SMT Mode → Disabled` (location varies
> by board).

Expected topology with SMT off (auto-detected at runtime by the scripts):

```
        CCD0 — V-Cache                CCD1 — higher clocks
     96 MB L3, CPUs 0-7            32 MB L3, CPUs 8-15
   ┌─────────────────────┐       ┌─────────────────────────┐
   │ CS2 + audio graph   │       │ kernel threads          │
   │ live here           │       │ IRQ handlers            │
   │                     │       │ docker/containerd       │
   │                     │       │ everything else         │
   └─────────────────────┘       └─────────────────────────┘
```

---

## 2. Install the Low Latency Layer

The [low latency layer](https://github.com/Korthos-Software/low_latency_layer)
sits between the game and the display driver, smoothing frame delivery and
reducing input-to-photon latency.

```bash
git clone https://github.com/Korthos-Software/low_latency_layer.git
cd low_latency_layer
# follow the README for your distro — typically:
make
sudo make install
```

Once installed, it is activated via environment variables in your launch options
(Step 4).

---

## 3. Make sure you are on Wayland

XWayland adds extra latency. Most modern distros default to Wayland on NVIDIA
now, but verify:

```bash
echo $XDG_SESSION_TYPE          # should say "wayland"
echo $WAYLAND_DISPLAY           # should say "wayland-0" or similar
```

If you are still on X11:
- GNOME: Settings → System → Displays → set Fractional Scaling, then log out.
  The Wayland session is the default session offered.
- KDE Plasma: System Settings → Display → compositor → enable Wayland, reboot.

> **NVIDIA users**: you may need `nvidia_drm.modeset=1` on the kernel
> command line and `NVD_BACKEND=direct` set in your environment for
> hardware-accelerated Wayland to work properly. Check your distro wiki.

---

## 4. Set the Launch Options

Open **Steam → Library → Counter-Strike 2 → Properties → General → Launch
Options** and paste:

```
SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1 LOW_LATENCY_LAYER=1 LOW_LATENCY_LAYER_REFLEX=1 SDL_VIDEO_DRIVER=wayland SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=0 mangohud game-performance %command% -novid -asyncrefresh
```

**On AMD Ryzen 9 7950X3D (SMT off)**, also add the CPU pinning + priority prefix to
lock CS2 onto the V-Cache CCD at the highest nice priority:

```
SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1 LOW_LATENCY_LAYER=1 LOW_LATENCY_LAYER_REFLEX=1 SDL_VIDEO_DRIVER=wayland SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=0 mangohud taskset -c 0-7 nice -n -20 game-performance %command% -novid -asyncrefresh
```

| Variable | What it does |
|---|---|
| `SDL_VIDEO_DRIVER=wayland` | forces SDL to use the native Wayland backend |
| `SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=0` | disables libdecor (client-side CSD adds a frame) |
| `SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1` | disables fractional scaling blurring |
| `LOW_LATENCY_LAYER=1` | activates the low latency display layer |
| `LOW_LATENCY_LAYER_REFLEX=1` | enables Reflex-style frame pacing |
| `game-performance` | gamemode / governor / scheduler hints |
| `mangohud` | FPS/GPU/CPU overlay — install via your distro repos or the Steam store |
| `taskset -c 0-7` | pins to V-Cache CCD (7950X3D only) |
| `nice -n -20` | highest nice priority for the game process |
| `-asyncrefresh` | uncapped refresh handling |

> **Non-7950X3D users**: drop the `taskset -c 0-7` prefix; everything else
> works on any machine.

---

## 5. Optimize Processes to Run on the Secondary CCD (CPUs 8–15)

The scripts in this repository sweep kernel threads, IRQs, workqueues, and
container workloads off the V-Cache CCD (CPUs 0–7) and onto the frequency CCD
(CPUs 8–15). This leaves the game cores undisturbed.

**Do NOT use kernel boot parameters** like `isolcpus`, `nohz_full`, or
`rcu_nocbs`. These were tested on my machine and caused severe scheduler
issues (76 threads stacked onto a single core). The userspace approach below
achieves the same goal safely.

### Using the master script

> Remember to restart the game, to regain audio. if the game was running

```bash
cd ~/projects/cs2-tweaks
./master.sh              # one sudo prompt, applies everything
./master.sh --status     # health check, no sudo needed
./master.sh --revert     # undo everything
```

`master.sh` does:
1. CPU isolation — sweeps kthreads, IRQs, workqueues to CPUs 8–15
2. Governor + EPP — forces `performance` on all cores (no frequency ramp delay)
3. THP — sets transparent hugepages to `madvise` (kills compaction stutter)
4. Docker — pins container workloads to CPUs 8–15 (if docker is installed)
5. GPU — NVIDIA persistence mode + PowerMizer max performance
6. Audio — low-latency PipeWire or PulseAudio config (see Step 6)
7. Installs boot + suspend systemd services so it persists across reboots

### Manual — if you prefer to run pieces individually

```bash
# CPU isolation + governor + THP + IRQ steering (root)
sudo bash scripts/cpu-isolate.sh apply

# GPU tuning (best-effort, needs graphical session)
scripts/gpu-tune.sh

# Check live state anytime
./master.sh --status
```

### Verify in-game

```bash
grep Cpus_allowed_list /proc/$(pidof cs2)/status
# should show: Cpus_allowed:	00ff
#              Cpus_allowed_list:	0-7
```

---

## 6. Optimize Audio

CS2 sends audio through SDL → PulseAudio API (via pipewire-pulse or native
PulseAudio). The latency depends entirely on your audio stack. This guide
supports both PipeWire and PulseAudio.

### 6a. PipeWire (recommended)

PipeWire uses a graph model with configurable quantum. Lower quantum = lower
latency. The sweet spot is **quantum 64** — tested stable with zero crackle or
underruns.

#### Using the audio script

> Remember to restart the game to regain audio if the game was running.

```bash
# apply (quantum 64 — recommended)
bash scripts/audio-low-latency.sh 64
```

Undo:

```bash
bash scripts/audio-revert.sh
```

#### What the script does

1. Auto-detects your active audio sink (works with onboard HDA, USB DACs,
   HDMI audio — whatever your default output is)
2. Disables the input-limiter filter-chain if present (adds latency)
3. Writes a WirePlumber rule targeting your sink:
   - `node.latency = 64/48000` — tells PipeWire to buffer only 64 samples
   - `api.alsa.disable-batch = true` — forces small URBs (big win for USB devices)
   - `api.alsa.period-size = 64` — matches the quantum
4. Restarts pipewire + wireplumber
5. Forces `clock.quantum` and `clock.force-quantum` to 64

> **Use 64, not 128.** On modern hardware 64 is stable and gives a meaningful
> improvement over 128 (~20 ms vs ~9 ms). If you ever hear crackling, step
> up to 128 — but try 64 first.

#### Verify your sink is detected

```bash
wpctl status          # look under "Sinks:" — should show your default output
```

The script automatically targets whatever sink is listed first. If you have
multiple sinks and want to target a specific one, run:

```bash
wpctl status          # find your sink, e.g. alsa_output.pci-0000_0c_00.1.hdmi-stereo
```

Then check the active rule:

```bash
cat ~/.config/wireplumber/wireplumber.conf.d/51-cs2-low-latency.conf
```

### Device-specific notes

The same script works on all devices. Here is what to expect on common output
types:

| Device type | Typical stock latency | After script (quantum 64) | Notes |
|---|---|---|---|
| **Onboard HDA** (Realtek, ALC897 etc.) | 20–30 ms | ~10–15 ms | Already fast; `disable-batch` has little effect on HDA but is harmless |
| **USB DAC** (FiiO, Topping, Schiit) | 15–40 ms | ~8–15 ms | `disable-batch` helps — USB isochronous queues shrink significantly |
| **USB gaming headset** (Razer, SteelSeries, HyperX) | 50–80 ms | ~9–13 ms | Full-speed USB adds the most; `disable-batch` + small period-size make the biggest difference |
| **HDMI / DisplayPort audio** | 30–50 ms | ~15–20 ms | Limited by display controller buffering |
| **Bluetooth** (SBC/AAC) | 80–150 ms | 80–150 ms | Bluetooth codec latency is fixed; PipeWire quantum has minimal effect |

> **In general**: the more latency your device adds in hardware/firmware, the
> more `disable-batch` and small period-sizes help. Onboard HDA is already
> fast and mostly benefits from the quantum reduction alone.

### 6b. PulseAudio (native)

If you are running native PulseAudio (not pipewire-pulse), edit
`/etc/pulse/daemon.conf` directly:

```bash
# back up your config first
sudo cp /etc/pulse/daemon.conf /etc/pulse/daemon.conf.bak

# set these values
sudo sed -i \
  -e 's/^;?default-fragments =.*/default-fragments = 2/' \
  -e 's/^;?default-fragment-size-msec =.*/default-fragment-size-msec = 2/' \
  /etc/pulse/daemon.conf

# restart PulseAudio
pulseaudio -k
pulseaudio --start
```

Verify:

```bash
pactl info | grep "Default Sink"
pacmd list-sinks | grep -E "sample-spec|latency"
```

> **Target**: `default-fragments = 2`, `default-fragment-size-msec = 2` gives
> 4 ms of latency in the PulseAudio layer. Lower than that risks xruns.

#### Reverting PulseAudio changes

```bash
sudo cp /etc/pulse/daemon.conf.bak /etc/pulse/daemon.conf
pulseaudio -k && pulseaudio --start
```

### Choosing between PipeWire and PulseAudio

| | PipeWire | PulseAudio |
|---|---|---|
| Recommended | **yes** | legacy fallback |
| Quantum control | `pw-metadata` (runtime) | `daemon.conf` (restart) |
| WirePlumber rules | per-device fine-tuning | not available |
| Bluetooth | native, no extra config | needs pulseaudio-bluetooth |
| Typical latency | **~9 ms** (quantum 64) | ~4 ms (daemon.conf) |

PipeWire is the better option because it gives fine-grained per-device control
via WirePlumber rules and handles Bluetooth natively. PulseAudio is simpler
to configure if you do not need per-device tuning.

---

## 7. Optional: cs2-launch.sh watcher

If you prefer not to use launch options for pinning, run the watcher script
in a terminal before starting CS2:

```bash
scripts/cs2-launch.sh          # waits for cs2, pins to V-Cache CCD
scripts/cs2-launch.sh 0-7 300  # custom range + 300s timeout
```

It polls for the `cs2` process, then applies `taskset -apc` + `renice -20`
live.

---

## 8. Undo everything

```bash
# full revert
./master.sh --revert

# or undo audio only
scripts/audio-revert.sh
```

The revert removes systemd services, restores THP/governor/IRQ defaults,
removes the WirePlumber rule, re-enables the limiter chain (if it was present),
and undoes Docker pinning.

---

## 9. Troubleshooting

| Symptom | Fix |
|---|---|
| master.sh: "SMT is ON" | disable HT in BIOS, reboot. Escape hatch: `FORCE=1 ./master.sh` |
| crackling/popping audio | `scripts/audio-low-latency.sh 128` (try 64 first, step up only if needed) |
| IRQs show "managed/fixed > 0" | normal — some MSI-X interrupts are pinned by the kernel and cannot move |
| `nice -20` fails in cs2-launch.sh | re-login after first `master.sh` apply (limits apply to new sessions) |
| game feels slower than before | some titles prefer CCD1 clocks — test `taskset -c 8-15` in launch options |
| after suspend, IRQs drift back | `cs2-resume.service` re-applies — check `systemctl status cs2-resume` |
| Wayland scaling looks blurry | make sure `SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1` is set |
| low latency layer not activating | verify with `env \| grep LOW_LATENCY_LAYER` — it must be in the same shell that launches steam |
| display tearing on NVIDIA | check `nvidia_drm.modeset=1` is on the kernel command line |

---

## Files

```
cs2-tweaks/
├── README.md                    this guide
├── master.sh                    one-shot apply / revert / status
└── scripts/
    ├── lib.sh                   shared helpers: X3D CCD auto-detection, SMT check
    ├── cpu-isolate.sh           kthreads/IRQs/docker/governor/THP/limits (apply|restore)
    ├── gpu-tune.sh              NVIDIA persistence + PowerMizer
    ├── cs2-launch.sh            watcher: pins a running cs2 process
    ├── audio-low-latency.sh     PipeWire/WirePlumber low-latency profile [quantum]
    └── audio-revert.sh          restores stock audio config
```

## Uninstall

```bash
./master.sh --revert && rm -rf ~/projects/cs2-tweaks /var/lib/cs2-tweaks
```
