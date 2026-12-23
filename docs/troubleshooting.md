# Troubleshooting

| Symptom | Fix |
|---|---|
| master.sh: "SMT is ON" | disable HT in BIOS, reboot. Escape hatch: `FORCE=1 ./master.sh` |
| crackling/popping audio | `scripts/audio-low-latency.sh 128` (try 64 first, step up only if needed) |
| IRQs show "managed/fixed > 0" | normal — some MSI-X interrupts are pinned by the kernel and cannot move |
| `nice -20` fails | run `./master.sh`, log out and in; `ulimit -e` should print `40` |
| game feels slower than before | some titles prefer CCD1 clocks — test `taskset -c 8-15` in launch options |
| after suspend, IRQs drift back | `cs2-resume.service` re-applies — check `systemctl status cs2-resume` |
| Wayland scaling looks blurry | make sure `SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1` is set |
| low latency layer not activating | verify with `env \| grep LOW_LATENCY_LAYER` — it must be in the same shell that launches steam |
| display tearing on NVIDIA | check `nvidia_drm.modeset=1` is on the kernel command line |
