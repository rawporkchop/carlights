# Tools

Everything used to build and check this project, apart from the firmware and app themselves.

> **Never transmit on the car.** Everything here that touches a car's CAN bus is read-only, and
> the CANable must run the read-only firmware below. Stock CANable firmware's silent mode doesn't
> work: on this car it took down lane keeping and the door locks until it was unplugged.

## In this folder

| Tool | What it's for |
|---|---|
| [`canable2-fw/`](canable2-fw) | **CANable 2.0 "silentfix" firmware**, a git submodule of [rawporkchop/canable2-fw](https://github.com/rawporkchop/canable2-fw) on branch `silentfix`. Fixes silent mode, confirms every command, adds a `?` status command, and in the `READONLY` build refuses every transmit command. Also holds the sniffing tools listed below. |
| [`canable-firmware/`](canable-firmware) | The exact binary on the CANable used for this build (read-only build of commit `42d5066`), with its SHA-256. |
| [`ble_roundtrip.swift`](ble_roundtrip.swift) | Mac check of the board's Bluetooth scenes protocol. It saves the board's scenes, uploads test scenes, checks they read back byte for byte and that scene 2 stays selected, then restores the originals. |
| [`civic-model/`](civic-model) | Blender scripts that build the app's 3D car and its floor reflection from the free Sketchfab Civic (CC BY 4.0, credited there). |

After cloning, fetch the submodule with:

```sh
git submodule update --init
```

### Inside `canable2-fw/`

| Tool | What it's for |
|---|---|
| `tools/canable_safe_sniffer.py` | Read-only CAN sniffer. It checks that the firmware reports silent, read-only mode before and during capture, and stops if it ever doesn't. It shows only the bits that change, so opening a door makes the door bit stand out. It can also log to CSV. |
| `tools/BCANMonitor/` | Live macOS (SwiftUI) dashboard of the decoded body-CAN signals: power mode, doors, locks, security, fob. It has the same read-only safety checks as the sniffer. |
| `tools/slcan_selftest.py` | **Bench-only** self-test of the silentfix firmware: checks the replies, the `?` status, and that transmit commands are refused. |
| `docs/civic_si_2026_bcan.md` | Notes on the 2026 Civic Si B-CAN signals (IDs, bytes and bits) that the decoder in `firmware/carlights/carstate.h` is based on. |

### In the firmware folder

| Tool | What it's for |
|---|---|
| `firmware/test/replay.cpp` | Runs the car-state decoder over recorded CSV captures on a computer, so it can be checked against real data without the car. |
| `firmware/test/routines_test.cpp` | Host tests for the routine stack, scene document, chunked upload and download. |

```sh
c++ -std=c++17 -I firmware/carlights firmware/test/routines_test.cpp -o /tmp/routines_test && /tmp/routines_test
```

## Flashing the CANable

The binary in `canable-firmware/` is what's on the adapter. To flash it, hold the CANable's BOOT button while plugging it in, then run:

```sh
shasum -a 256 -c tools/canable-firmware/SHA256SUMS
sudo dfu-util -w -d 0483:df11 -c 1 -i 0 -a 0 -s 0x08000000:leave -D tools/canable-firmware/canable2-42d5066-silentfix-RO.bin
```

- **Before flashing, back up the adapter's current firmware.** That's what was done for this build.
- **Never change the chip's option bytes or read-out protection.**
- **After flashing**, run `slcan_selftest.py` on the bench, not connected to the car, and check that it reports `MODE=SILENT` and `RO=1`.

To build it from source instead, see `canable2-fw/README.md`. It needs the Arm GNU toolchain and `make`.

## Outside tools

| Tool | Used for |
|---|---|
| [SavvyCAN](https://www.savvycan.com) | First look at the bus. Use it only with the silentfix firmware, never with stock firmware's "listen only". |
| Arduino CLI (bundled with Arduino IDE 2) + ESP32 core **3.3.0** | Building and flashing the ESP32-C3 firmware. Core 3.3.0 delivers every BLE write twice; the firmware works around it (see `QueueCallbacks` in `carlights.ino`). |
| `dfu-util`, Arm GNU toolchain, `make` | Building and flashing the CANable firmware. |
| Xcode 26 + [XcodeGen](https://github.com/yonaskolb/XcodeGen) | Building the iOS app (`ios/project.yml`). |
| Python 3 + `pyserial` | Sniffer and self-test (`python3 -m pip install pyserial`). |
| A multimeter | Finding the CAN pair (about 2.5 V on each wire with the car awake, about 60 Ω between them with it off), and checking the fuse tap is always-on. |

## Privacy

Raw CAN captures include your phone's Bluetooth name, which the car broadcasts. Don't commit them or
share them as they are. This repo has none.
