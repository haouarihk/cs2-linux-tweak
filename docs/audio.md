# Audio tuning

CS2 sends audio through SDL → PulseAudio API (via pipewire-pulse or native
PulseAudio). The latency depends entirely on your audio stack. This guide
supports both PipeWire and PulseAudio.

## PipeWire (recommended)

PipeWire uses a graph model with configurable quantum. Lower quantum = lower
latency. The sweet spot is **quantum 64** — tested stable with zero crackle or
underruns.

### Using the audio script

> Remember to restart the game to regain audio if the game was running.

```bash
# apply (quantum 64 — recommended)
bash scripts/audio-low-latency.sh 64
```

Undo:

```bash
bash scripts/audio-revert.sh
```

### What the script does

1. Finds your default output (onboard HDA, USB DAC, HDMI audio). The device
   rule is skipped for Bluetooth and other non-ALSA outputs
2. Disables the input-limiter filter-chain if present (adds latency)
3. Writes a WirePlumber rule targeting your sink:
   - `node.latency = 64/48000` — tells PipeWire to buffer only 64 samples
   - `api.alsa.disable-batch = true` — forces small URBs (big win for USB devices)
   - `api.alsa.period-size = 64` — matches the quantum
4. Restarts pipewire + wireplumber
5. Forces `clock.quantum` and `clock.force-quantum` to 64

The forced quantum lasts until PipeWire restarts, so run the script again after
a reboot.

> **Use 64, not 128.** On modern hardware 64 is stable and gives a meaningful
> improvement over 128 (~20 ms vs ~9 ms). If you ever hear crackling, step
> up to 128 — but try 64 first.

### Verify your sink is detected

```bash
wpctl status          # look under "Sinks:" — should show your default output
```

The script targets your default sink. To target a different one, make it the
default and run the script again:

```bash
wpctl status                  # find the ID of the sink you want
wpctl set-default <ID>
```

Then check the rule:

```bash
cat ~/.config/wireplumber/wireplumber.conf.d/51-cs2-low-latency.conf
```

## Device-specific notes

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

## PulseAudio (native)

If you are running native PulseAudio (not pipewire-pulse), edit
`/etc/pulse/daemon.conf` directly:

```bash
# back up your config first
sudo cp /etc/pulse/daemon.conf /etc/pulse/daemon.conf.bak

# set these values
sudo sed -i \
  -e 's/^;* *default-fragments *=.*/default-fragments = 2/' \
  -e 's/^;* *default-fragment-size-msec *=.*/default-fragment-size-msec = 2/' \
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

### Reverting PulseAudio changes

```bash
sudo cp /etc/pulse/daemon.conf.bak /etc/pulse/daemon.conf
pulseaudio -k && pulseaudio --start
```

## Choosing between PipeWire and PulseAudio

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
