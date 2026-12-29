# OneMaestro

A small macOS utility for controlling the original Apogee ONE USB interface on
modern macOS, without relying on the legacy Apogee Maestro app.

The app uses Core Audio for Mac playback volume. It talks directly to the ONE
for hardware controls including mute, input source, input gain, and direct
monitoring volume.

![OneMaestro main window](docs/assets/onemaestro-main.png)

## Status

This is a working local prototype for the original Apogee ONE USB
(`0x0c60:0x0003`). It has been tested against one connected unit on macOS Tahoe
26.3.1.

Implemented:

- Main output level and mute
- Input source selection: `Int Mic`, `Ext Mic`, `Ext 48V Mic`, and `Inst`
- Input gain for the selected source
- Direct monitor volume through the confirmed direct-input monitor mix send
- Core Audio output-volume tracking, so the app follows macOS volume changes
- A compact diagnostics panel for USB, Core Audio, UAC, and monitor request state

Known limits:

- This is not an App Store-sandboxed app.
- The CLI opens the ONE through `IOUSBHost`; run one helper command at a time.
- Direct monitor volume has no hardware readback path, so the app persists the
  last requested value.
- Phantom power and Hi-Z are exposed as input source modes, not independent
  toggles, until separate hardware controls are verified.

## Requirements

- macOS with Swift, clang, and the Apple developer command line tools
- Original Apogee ONE USB interface connected
- A local build; no binary release is published yet

## Build

```sh
make one-control
make app
make test
make package
```

`make test` runs the CLI and SwiftUI regression tests with simulated hardware.
It works without a connected ONE.

Build outputs:

- `.build/one-control`
- `.build/OneMaestro.app`
- `.build/OneMaestro.zip`

Open the app:

```sh
open .build/OneMaestro.app
```

## CLI

Useful read commands:

```sh
.build/one-control status
.build/one-control status --json
.build/one-control output --json
.build/one-control input --json
.build/one-control monitor --json
.build/one-control monitor --volume-db -48 --dry-run --json
```

Examples that change hardware state:

```sh
.build/one-control input --source inst
.build/one-control output --macos-volume-db -24
.build/one-control monitor --volume-db -48
```

The helper checks all requested changes and level ranges before sending the
first write. A USB failure during a sequence can still leave earlier changes
in effect.

`.build/one-control self-test` writes current values back to the same controls,
then verifies readback. It takes no arguments and rejects `--dry-run`.

## Output level

Output uses the ONE's native macOS volume scale from 0% to 100%. When the ONE
is the default output, the slider follows the Mac volume keys. The driver may
round to the nearest supported level. The slider leaves the separate USB
hardware level alone, so the two dB readings in Diagnostics can differ.

During streaming, OneMaestro tracks playback volume through Core Audio and
pauses periodic USB queries. Use Refresh to check other hardware settings.
If the ONE is visible only over USB, Output controls hardware gain in dB.

In the CLI, `output --macos-volume-db` sets Core Audio volume and
`output --volume-db` sets the ONE's hardware gain.

## Hardware sliders

Input Gain uses the selected input's hardware range and step size. On the
tested ONE, Int Mic and Inst cover 0 to 45 dB, and the external microphone
modes cover 10 to 63 dB. Monitor adjusts the separate direct input mix.
Neither slider adjusts Mac playback volume.

During a drag, Input Gain, Monitor and USB-only Output reuse a USB connection
and apply the latest position while you move. If the input changes outside
OneMaestro during a drag, the app rejects the stale adjustment. Use Refresh
to read the new source and its gain range.

## Monitoring

`monitor --volume-db` uses the audible, confirmed direct-input monitor mix send
from the legacy `ONEUSB::UpdateLLM()` path. Raw hardware values are inverted:
`0` is loud and `63` is silent or near-silent, so the CLI exposes a conventional
`-63..0 dB` user range.

`monitor --volume-db -48 --dry-run` reads the selected input and previews the
two mix levels without writing them. If the input is unavailable, the preview
shows only the raw attenuation.

The older `bRequest=0x06` attenuation path is still available as
`--legacy-volume-db`/`--legacy-attenuation-db`; the device accepts it, but live
tests did not find an audible monitoring change.

The app exposes monitor presets at `-63`, `-54`, `-36`, and `-18 dB`.

## Hardware Notes

Current observed device:

- USB vendor: Apogee (`0x0c60`)
- USB product: ONE (`0x0003`)
- USB Audio Class: UAC1, full-speed USB, 24-bit PCM at 44.1/48 kHz
- Streams advertised by descriptors: 2-channel output, 1-channel input

On this Mac, Core Audio exposes `ONE` as an Apogee USB audio device with 1 input
channel and 2 output channels. In the Codex sandbox, Core Audio enumeration and
`IOUSBHost` writes may be blocked; run live hardware checks outside the sandbox.

## Documentation

- [Project plan](docs/apogee-one-maestro-plan.md)
- [Reverse-engineering notes](docs/legacy-one-reverse-engineering.md)
- [Operator test checklist](docs/operator-test-checklist.md)

## Publishing Checklist

Before making the GitHub repository public:

- Decide whether to attach `.build/OneMaestro.zip` as a release artifact.
- Run the [operator test checklist](docs/operator-test-checklist.md) on the
  target Mac with the ONE connected.
- Add any hardware compatibility notes from additional ONE units.

## License

MIT. See [LICENSE](LICENSE).
