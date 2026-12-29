# Operator Test Checklist

Use this checklist on the target Mac with the original Apogee ONE connected.
Run live checks outside the Codex sandbox.

## Build

```sh
make one-control
make app
make test
make package
```

Expected results:

- `.build/one-control` exists.
- `.build/OneMaestro.app` exists.
- The simulated CLI and app tests pass, even with the ONE disconnected.
- `.build/OneMaestro.zip` exists.

Last checked on May 4, 2026: `make package` completed and refreshed
`.build/OneMaestro.zip`.

## Device Status

```sh
.build/one-control status --json
.build/one-control output --json
.build/one-control input --json
.build/one-control monitor --json
```

Expected results:

- Core Audio device name is `ONE`.
- Manufacturer is `Apogee`.
- USB vendor is `0x0c60`.
- USB product is `0x0003`.
- Input sources include `int-mic`, `ext-mic`, `ext-48v-mic`, and `inst`.
- Output, input, and monitor JSON commands return `ok: true`.

## No-Op Write Safety

```sh
.build/one-control self-test
```

Expected result:

- Every line reports `ok`.
- Final line is `self-test: passed`.

Last checked on May 4, 2026: self-test passed with main output at `-20 dB`,
input selector `3`, and input gains `17`, `33`, `33`, and `0 dB` for features
`5`, `11`, `13`, and `9`.

## Input Controls

Pick the source you can safely test:

```sh
.build/one-control input --source ext-48v-mic
.build/one-control input --gain-db 58
```

Expected results:

- Recording through the selected ONE input still works.
- `status --json` reports the selected source and gain.

## Direct Monitor Volume

Preview a change without writing it.

```sh
.build/one-control monitor --json --dry-run --volume-db -48
```

Check that `dryRun` is true and `changed` is false. With the ONE connected,
the selected source should match `status --json`. The active mix level should
be 48 and the inactive one should be 63.

Keep headphone/speaker level conservative. For the currently selected external
mic source:

```sh
.build/one-control monitor --volume-db -63
.build/one-control monitor --volume-db -54
.build/one-control monitor --volume-db -36
.build/one-control monitor --volume-db -18
.build/one-control monitor --volume-db 0
```

Expected results:

- `-63 dB` is silent or near-silent.
- `-54 dB`, `-36 dB`, and `-18 dB` increase in audible level.
- `-54 dB` is quiet-audible.
- `0 dB` is loud.
- Recording remains unaffected.

## App Smoke Test

```sh
open .build/OneMaestro.app
```

Expected results:

- The window shows `ONE`.
- Refresh works.
- Output mute and sliders remain responsive.
- With the ONE selected in macOS, compare Output with Control Center before and
  after opening OneMaestro. Opening and closing the app preserves the level.
- At a comfortable listening level, drag Output down slowly and quickly while
  playing audio. Playback gets quieter without pauses. The Mac volume keys and
  the app follow each other to within the driver's rounding.
- With playback stopped and headphones removed, check that 0% and 100% match
  the system slider and restore the previous level before resuming playback.
- Check Diagnostics with Refresh. The USB and macOS dB readings can differ.
- With the appropriate input connected, check the displayed Input Gain limits.
  The tested ONE reports 0 to 45 dB for Int Mic and Inst, and 10 to 63 dB for
  both external mic modes. Verify a small gain change with Refresh.
- At a comfortable level, drag Input Gain and Monitor individually, pausing
  mid-drag before releasing. Each adjustment should take effect while moving.
  Check that Mac playback continues and its volume stays unchanged.
- Check that the Monitor slider covers −63 to 0 dB and that its presets update
  direct monitoring. Restore the starting levels.
- Diagnostics disclosure shows USB IDs, Core Audio UID, UAC entity IDs, and
  monitor request status.

## Reconnect

With the app open:

1. Unplug the ONE.
2. Wait at least four seconds.
3. Reconnect the ONE.

Expected results:

- The app shows a disconnected state after unplug.
- The app returns to ready state after reconnect.
- Previously selected UI values remain visible from persisted app state.
