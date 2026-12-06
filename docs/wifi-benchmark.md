# DuoDisplay over Wi-Fi vs. Apple Screen Sharing – paired two-Mac benchmark

Goal: compare, on the real Studio (sender) and Air (receiver) and the same Wi-Fi, under matched
conditions:

- 1.5.0.2 (the fixed network mode)
- this branch (adaptive bitrate, FEC, coarse recovery keyframes)
- Apple Screen Sharing in Standard mode

High Performance mode needs Apple silicon on both Macs. The Air is Intel, so it is not part of
this comparison.

This needs both Macs and a person. Nothing in it is automated against the live setup.

## Ground rules

| Item | Rule |
|---|---|
| Same network state for every run | Same Wi-Fi network, band and channel, same Mac positions, no big downloads, Bluetooth as usual. At start and end of every run, record conditions on both Macs with `scripts/bench-snapshot.sh <run>` and `scripts/bench-snapshot.sh <run> --end`. Discard a run if the Studio's channel or band changed, or its link rate changed by more than 2×. |
| Order | Interleave the three systems (A B C, then C A B, then B C A, …), 3 runs each per scene, so that a changing Wi-Fi link spreads over all three. |
| Resolution | DuoDisplay: Air in **Use as Display**, Studio stream quality **1×** (Air 1440×900 pt → 1440×900 px), 60 Hz, HEVC. Screen Sharing shares the Studio's physical display, at whatever resolution that display runs: before the Screen Sharing runs, set it to the scaled mode closest to 1440×900 (or 2880×1800 for 2×). Record both pixel sizes; compare bitrate per pixel if they differ. Show Screen Sharing on the Air in full screen, scaled to fit. |
| Quality settings | DuoDisplay bitrate cap at its default (net.maxMbps 40). Screen Sharing: View → Adaptive / "Best quality" setting noted per run (it changes how it adapts). |
| Content | `docs/bench/latency-page.html`, full screen in Safari on the streamed display. For DuoDisplay that's the virtual display shown on the Air; for Screen Sharing it's the Studio's main display. |
| Pointer | DuoDisplay local pointer on, as in normal use. |

## Scenes (2 minutes each)

1. **Idle**: the page as is (only the clock changes).
2. **Typing**: press Space about twice a second on the Studio keyboard (latency samples).
3. **Scrolling**: press S (smooth scrolling text, the hardest common case).
4. **Video**: a 1080p video playing in a window over half the screen.
5. **Quality**: press P, wait 5 s, take screenshots (see below).

## Measurements

| What | How | Needs |
|---|---|---|
| Input-to-display latency (both systems, one way, Studio → Air) | iPhone slow motion (240 fps) showing the **Studio keyboard and the Air screen** in one shot. Press Space; count frames from the key bottoming out to the top-left square flipping on the Air (1 frame = 4.2 ms). At least 20 presses per run. Report median, p95 and max. This is the same path for both systems: Screen Sharing mirrors the Studio screen, where the keypress is drawn. | Ben, iPhone |
| Frame rate / freezes | The same video: the frame counter on the Air should advance every 16.7 ms. Count repeated frames and stalls > 100 ms per 10 s. DuoDisplay also logs `Empfang: … fps …` on the Air and `Senden:` on the Studio. | — |
| Bandwidth | `bench-snapshot.sh` → nettop bytes of DuoDisplay / screensharingd (Studio) and Screen Sharing (Air) over the run. DuoDisplay's own stats line shows the target, sent Mbit/s and FEC %. | — |
| CPU / GPU | `bench-snapshot.sh` gives top CPU per process. GPU power and Media Engine load come from `sudo powermetrics --samplers gpu_power,ane_power -i 1000 -n 20`, which needs sudo, so only run it if Ben agrees. | sudo (optional) |
| Image quality | Scene 5: ⇧⌘3 on the Studio (source) and on the Air (received), crop the pattern, compute PSNR/SSIM on the Studio. Text legibility at 9–13 px is judged by eye, side by side. | Ben |
| Robustness | Typing scene with the Studio a room further away (weaker signal), and once while the Air downloads a large file (competing traffic). | Ben |

## What to record per run

The table we fill:

| Column | Source |
|---|---|
| run, system, scene | — |
| Studio and Air: band/channel/width, link rate, signal | bench-snapshot.sh |
| latency median / p95 / max (ms) | slow motion |
| freezes > 100 ms per minute | slow motion / logs |
| Mbit/s | nettop |
| CPU % (Studio, Air) | top |
| PSNR / SSIM | quality scene |
| notes (artifacts, blur after loss, pointer feel) | — |

## Order of the sessions (each one coordinated with Ben)

1. **Air-side compatibility.** Install the branch build on **both** Macs. FEC needs both, and an
   older version on one side falls back cleanly: no FEC, but adaptive bitrate still works. Check
   that the Intel Air's HEVC decoder handles everything, Thunderbolt included.
2. **Baseline:** 1.5.0.2 vs Screen Sharing, on today's Wi-Fi (2.4 GHz, 20 MHz).
3. **Branch** vs the same two.
4. **Optional:** the same after the network change suggested in the research report (Studio on
   Ethernet, or both Macs on 5 GHz). This shows how much is the link and how much is the software.
