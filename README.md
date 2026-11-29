# L AOSPA custom

Magisk module for Paranoid Android Vauxite (Android 15) on the POCO F5
(`marble`, SM7475). It fixes the ambient-light sensor feed used by
auto-brightness and adds a few small, reversible system tweaks.

Everything is delivered as Magisk overlays (`system/...` inside the module);
nothing in `/system`, `/vendor` or `/odm` is modified on disk. Removing the
module and rebooting restores the stock files.

## Contents

| Path                                | What it is                                                                                                                                                                       |
| ----------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `system/vendor/bin/sensor-notifier` | LineageOS 23.2 `sensor-notifier` with `RawLightNotifier` (the ALS fix). Patched `dlopen` path.                                                       |
| `system/vendor/lib64/nt/l`          | LineageOS 23.2 `libssccalapi@2.0.so`, private copy with `RUNPATH`/`NEEDED` rewritten.                                                                |
| `system/vendor/lib64/nt/s`          | LineageOS 23.2 `libssc.so`, private copy for `nt/l`.                                                                                                 |
| `sepolicy.rule`                     | `qipcrtr` access for `vendor_sensor_notifier`; narrow `allow magisk proc_net` for the BBR sysctls.                                                   |
| `service.sh`                        | Relabels `nt/*` to `vendor_file`, restarts the notifier, enables BBR + `fq`.                                                                         |
| `post-fs-data.sh`                   | Restores exec bits, drops the rounded-corner disabling prop.                                                                                         |
| `system.prop`                       | `ro.surface_flinger.clear_slots_with_set_layer_buffer=true`, `ro.input.video_enabled=false`, `ro.surface_flinger.vsync_event_phase_offset_ns=-4000000`, `ro.surface_flinger.vsync_sf_event_phase_offset_ns=-4000000`. |
| `system/vendor/usr/keylayout/*.kl`  | Headset button mapping for `ukee` and `waipio` sound cards.                                                                                          |
| `build.ps1`, `.github/workflows`    | Local build script and CI that publishes a release zip on tag.                                                                                       |

## Tweaks

### Auto-brightness (ALS)

The stock PA build ships a `sensor-notifier` without the light extension, so
`tcs3701` (behind the panel) is published uncompensated: a white UI at 15%
brightness read as ~47 lux in a dark room, a dark UI as ~1.6 lux. That is the
"brightness jumps between photos" bug.

The binary here is the LineageOS 23.2 (marble) build, which includes
`RawLightNotifier` + `LightNotifier` and routes them through
`libssccalapi@2.0.so` (present in the HOS2 vendor). It replaces
`/vendor/bin/sensor-notifier` only; everything else keeps using the stock
vendor libraries.

Two extra bits are required for the vendor stack to accept it:

- `sepolicy.rule`: `vendor_sensor_notifier` needs `qipcrtr_socket` access,
  otherwise `init_current_sensors()` throws and the service crash-loops.
- `vendor/lib64/nt/l` + `nt/s`: the 23.2 `libssccalapi@2.0.so` (needed for a
  stable compensation) and its `libssc.so`, patched to load from this private
  dir. The notifier's `dlopen` string is patched to `/vendor/lib64/nt/l`, so
  the rest of the sensor stack keeps using the stock HOS2 libs.
- `service.sh`: Magisk mounts these files as `system_file`; the script relabels
  them to `vendor_file` at late_start and restarts the notifier, so no broad
  `system_file` allow is needed.

SELinux stays enforcing. The rules are limited to the notifier domain and to
`magisk` writing the two sysctl files.

### 60 Hz phase

This is the investigation behind the shipped `-4/-4` profile. Short version:
the stock 60 Hz path has zero extra deadline margin; shifting both phases
4 ms earlier gives it the same 5 ms of margin over the period as the tuned
120 Hz path (90 Hz has 6 ms), without render-ahead.

#### Symptom

Forcing the display to 60 Hz made UI transitions stutter while 90/120 were
smooth. Games and video were fine. The stock 60 Hz path is the AOSP fallback:
app phase `+1 ms`, SF phase `+1 ms`, HWC `presentationDeadline` equal to one
period (16.7 ms) — no extra margin.

#### How the phases work

AOSP `services/surfaceflinger/Scheduler/VsyncConfiguration.cpp`:

```cpp
PhaseOffsets::PhaseOffsets(Fps fps)
      : PhaseOffsets(fps,
                     sysprop::vsync_event_phase_offset_ns(1000000),     // app
                     sysprop::vsync_sf_event_phase_offset_ns(1000000),  // SF
                     ...);

VsyncConfigSet constructOffsets(nsecs_t vsyncDuration) const {
    if (vsyncDuration < 15ms) return getHighFpsOffsets(vsyncDuration);
    else                       return getDefaultOffsets(vsyncDuration);
}
```

- 60 Hz = 16.7 ms >= 15 ms -> default offsets (1 ms / 1 ms).
- 90/120 < 15 ms -> high-fps offsets (`debug.sf.high_fps_*` plus Qualcomm
  `advanced_sf_offsets.xml`).

Work durations:

```
sfWorkDuration  = period - sfOffset
appWorkDuration = period + (sfOffset - appOffset)   // + period if < period
```

The app window is therefore always at least one period. If `app > sf`, the
formula wraps and the app gets nearly two periods — Android's "render ahead",
which adds one frame of latency.

From the device dumps the HWC deadline follows:

```
deadline ≈ period - sfOffset + 1 ms
```

This fits every measured mode (60 stock, 60 deep, 90, 120, 60 tuned). It is
empirical: the exact `+1 ms` was not located in source.

#### Stock vs tuned paths

| Mode | app offset | SF offset | app window | SF window | deadline |
|---|---|---|---|---|---|
| 60 stock | +1 | +1 | 16.7 | 15.7 | 16.7 |
| 90 | +1 | -5 | 10.1 | 16.1 | 17.1 |
| 120 | +1 | -4 | 3.3 | 12.3 | 13.3 |

The 120 app window is tiny because the app renders quickly at 120; the tuned
path prioritises SF/composition and the deadline. 60 was left on the generic
default.

Why 60 is untuned:

- AOSP's 15 ms threshold is a hard branch; 60 never reaches the high-fps path.
- Qualcomm's `advanced_sf_offsets.xml` only lists 90/120/144/180.
- AOSPA's `device_xiaomi_marble` does not override the 60 phase.
- Pixel 4 uses app `+2 ms` / SF `+6 ms` at 60 Hz (Android Developers Blog,
  "High refresh rate rendering on Android"); vendors are expected to tune per
  panel, and many do not (Google issue 197649204).

#### Profiles tested

All profiles are set through
`ro.surface_flinger.vsync_event_phase_offset_ns` (app) and
`ro.surface_flinger.vsync_sf_event_phase_offset_ns` (SF), then a reboot.
Measurements: `dumpsys SurfaceFlinger` (phases/durations),
`dumpsys display` (deadline), `dumpsys gfxinfo` for launcher/SystemUI, and
`dumpsys SurfaceFlinger --timestats` during 12 app open/close cycles.

| Profile | app | SF | app window | SF window | deadline | launcher p99 / jank | SF jank | Notes |
|---|---|---|---|---|---|---|---|---|
| stock | +1 | +1 | 16.7 | 15.7 | 16.7 | 12–14 / 0.5–2% | — | stutter |
| 24% XML | +1 | -4 | 28.3 (render-ahead) | 20.7 | 21.7 | not measured | — | felt better, one extra frame |
| deep | +2 | +6 | 20.7 | 10.7 | 11.7 | not measured | — | felt like stock |
| **-4/-4** | **-4** | **-4** | **16.7** | **20.7** | **21.7** | **12–14 / 0–0.98%** | **~20%** | **chosen; best tail margin** |
| -1/-4 | -1 | -4 | 30.3 (render-ahead) | 20.7 | 21.7 | not measured | — | uniformly worse ("sand") |
| -2/-2 | -2 | -2 | 16.7 | 18.7 | 19.7 | 12 / 0.78% | 2.7% | lower SF counter, 2 ms less margin |

Measurement notes:

- The launcher transition p99 was 12 ms (510 frames, 0–0.98% jank). A full
  16.7 ms period covers it.
- App cold-start first frames are much slower (p99 57–105 ms for
  Settings/Calculator/Gallery); they are covered by the starting window and
  are not fixed by the phase. They remain the source of occasional "creaks"
  on cold opens.
- `sfSchedulingJankyFrames` is an internal scheduling classification, not
  necessarily a visible drop. It was ~20% at -4 and 2.7% at -2 in settled
  runs; the visible launcher/SystemUI jank was similar.
- Run-to-run noise is significant; the first run after boot is a warm-up and
  should be discarded.

#### Why -4/-4

- `app == sf` -> `appWorkDuration = period` (16.7 ms), so no render-ahead and
  no extra frame of latency.
- SF window = 20.7 ms and deadline = 21.7 ms: 5 ms over the period, versus
  3 ms at -2/-2. The extra tail margin is what removes the occasional
  single-frame miss on transitions and the overscroll spring.
- The launcher p99 is the same as -2 (12 ms), but p99 does not describe the
  rare late frames; the subjective A/B on the same build put -4 ahead.
- The SF phase matches the `-4 ms` offset used by the tuned 120 Hz path; the
  app phase stays equal to SF, so there is no render-ahead.

Caveats:

- Input-to-photon latency was not measured; a negative app phase moves the
  app vsync before the hardware vsync. The effect was accepted subjectively.
- `sfSchedulingJankyFrames` was ~20% at -4 versus 2.7% at -2. That counter is
  an internal scheduling classification, not a visible dropped frame; the
  launcher/SystemUI jank counts were the same. It is treated as a counter
  artifact/noise, but it is the main objective argument for -2.
- The deadline formula is empirical.
- The difference is small (2 ms) and the preference is partly subjective.

#### Reproduce / tune another device

1. Confirm the mode and phases:
   `dumpsys SurfaceFlinger | grep -E 'app phase|SF phase|app duration|SF duration'`
   `dumpsys display | grep presentationDeadlineNanos`
2. Measure the transition p99:
   `dumpsys gfxinfo com.android.launcher3 reset`, open/close a few apps,
   `dumpsys gfxinfo com.android.launcher3 | grep percentile`.
3. Measure composition time:
   `dumpsys SurfaceFlinger --timestats -enable`, interact,
   `--timestats -dump | grep -E 'averageFrameDuration|jankyFrames'`.
4. Pick `SF` so that `deadline = period - sf + 1 ms` is above the period with
   enough margin, and `SF window = period - sf` is above the composition time.
5. Pick `app = sf` for no render-ahead (app window = period), or `app > sf`
   for render-ahead (app window > period, one extra frame of latency).
6. Set the props, reboot, verify the dump, and A/B against the previous
   profile. Discard the first run after boot.

### Hardware rounded corners

- **What:** `post-fs-data.sh` deletes the ODM property
  `vendor.display.enable_rounded_corner`.
- **Why:** the ODM ships that property with a value that disables the display
  composer's rounded-corner path. Removing it lets the composer draw the
  panel corners in hardware instead of masking them on the GPU. It also
  avoids the clipping/aliasing that the fallback path produces on the
  waterfall edges. Removing the module restores the ODM property.

### V4L input scan off

- **What:** `ro.input.video_enabled=false` in `system.prop`.
- **Why:** `libinputreader.so` opens a V4L2 video-input device when this
  property is enabled. `marble` has no such device, so the probe is dead
  weight: it adds input-open latency and log noise. Turning it off keeps the
  input reader from scanning a node that will never appear.

### Earlier SF buffer-slot release

- **What:** `ro.surface_flinger.clear_slots_with_set_layer_buffer=true`.
- **Why:** with the property set, SurfaceFlinger drops the other buffer slots
  when a new layer buffer is set, so the previous buffers are released
  earlier. That shortens the buffer-queue lifetime and reduces the chance of
  a stale frame or buffer stuffing. Remove the property to return to the
  stock behaviour.

### Headset buttons

- **What:** `ukee-mtp-snd-card_Button_Jack.kl` and
  `waipio-mtp-snd-card_Button_Jack.kl` map `226 HEADSETHOOK`, `114
  VOLUME_UP`, `115 VOLUME_DOWN`.
- **Why:** the headset button jack is decoded through these keylayout files.
  The module ships the mapping so the hook and volume buttons work on builds
  where the stock file is missing or mis-mapped. On the current build the
  stock file already contains the same mapping, so this is a no-op safety
  net rather than an active fix.

### TCP BBR

`service.sh` sets `net.ipv4.tcp_congestion_control=bbr` and
`net.core.default_qdisc=fq` at late_start. The Glow kernel (5.10) has BBR
built in, so no kernel change is involved. The only SELinux addition is
`allow magisk proc_net file { write open }`, because the script runs in the
Magisk shell domain. Remove those two lines from `service.sh` (and the rule)
if you want the stock CUBIC behaviour back.

## Device workarounds (not shipped)

These are device-side settings, not files in the module. They are documented
because they were needed to work around ROM/kernel bugs on this device.

### HDR off for the Telegram/YouTube freeze

- **What:** disable HDR10, HLG and HDR10+ globally:

  ```bash
  adb shell cmd display set-user-disabled-hdr-types 2 3 4
  ```

  Check or revert:

  ```bash
  adb shell cmd display get-user-disabled-hdr-types
  adb shell cmd display set-user-disabled-hdr-types
  ```

- **Why:** with an HDR video playing, opening the volume overlay intermittently
  froze the UI. The captured ANR was in SystemUI's `VolumeDialogImpl`: input
  waited 5 s, the volume surface had an unsignaled fence, and dmesg showed
  `kgsl kgsl-3d0: GPU CX wait timeout` with `gmu-vddcx N` and
  `kgsl-iommu-vddcx N`. The HDR layer was active at the time
  (`numHdrLayers(1)`, `desiredRatio(5.00)`). This points to a GPU/display
  composition hang in the HDR path, not to the vsync phase tuning.
- **Result:** after disabling these HDR types the freeze stopped reproducing
  in normal use. This is a workaround, not a root-cause fix; it is global
  (all apps) and HDR video is tone-mapped to SDR.
- **Persistence:** the value is stored in global settings
  (`user_disabled_hdr_formats`) and survives reboots. It is not a prop and is
  not part of the module zip.
- **Alternatives:** `ifpc=0` is untested; the proper fix belongs in the
  vendor/KGSL/display stack.

## Install

Flash the release zip in Magisk (or `magisk --install-module <zip>`) and
reboot. The notifier is restarted automatically at boot by `service.sh`.

To remove: disable or delete the module in Magisk and reboot.

## Provenance

- `LineageOS/android_device_xiaomi_marble` `lineage-23.2` `light/RawLightNotifier.cpp`
- `LineageOS/android_device_xiaomi_sm8450-common` `lineage-23.2` `sensors/sensor-notifier`
- BBR sysctls and the `fq` qdisc are standard Linux 5.10 interfaces.

## Other modules

- Dolby: [Dolby Atmos Sony Xperia 5 V](https://github.com/reiryuki/Dolby-Atmos-Sony-Xperia-5-V-Magisk-Module)
  (DAX 3.7, config 3.4.0).
