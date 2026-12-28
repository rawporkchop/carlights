# CarLights

An RGBW LED strip controller for the car: an ESP32-C3 SuperMini running
`firmware/`, controlled over Bluetooth LE by the iPhone app in `ios/`.

BLE rather than Wi-Fi because wireless CarPlay already uses the iPhone's
Wi-Fi. BLE runs alongside it, so the phone can drive CarPlay and the lights at
the same time.

## Wiring

| Channel | GPIO | MOSFET drives      |
|---------|------|--------------------|
| Red     | 10   | strip R (−)        |
| Green   | 7    | strip G (−)        |
| Blue    | 20   | strip B (−)        |
| White   | 6    | strip W (−)        |

- **MOSFETs:** one logic-level N-channel MOSFET per channel, switching the
  ground side.
  - Pick one that is fully on with 3.3 V at the gate, such as an AO3400,
    IRLML6244 or IRLB8721. A plain IRF/IRLZ44N is not a good choice.
  - Wiring: gate ← GPIO through 100 Ω, plus 10 kΩ from gate to source;
    source → ground; drain → the strip's colour wire.
- **Strip power:** strip `+12V` goes to fused car 12 V (fuse sized for the
  strip).
- **Board power:** power the board from 5 V supplied by an automotive-rated
  12 V→5 V buck converter, into the 5V pin or USB. Car 12 V reads 14.4 V while
  the engine runs and spikes higher, so never feed it to the board directly.
- **Ground:** the board, the buck converter and the MOSFET sources share one
  ground.
- **Pins to leave alone** (GPIO4 is CAN RXD and GPIO21 is the unconnected
  CAN TX placeholder, see below):
  - GPIO8 is the onboard LED, which the firmware uses for status.
  - GPIO9 is the BOOT button.
  - GPIO18 and GPIO19 carry USB.

The status LED blinks briefly every 2 s while the board is advertising and
stays off while a phone is connected.

### Car CAN bus (receive only) and sleep

| Transceiver pin | Goes to |
|---|---|
| CANH / CANL | car B-CAN H / L (125 kbit/s) |
| RXD | GPIO4: CAN receive *and* deep-sleep wake |
| TXD | **3.3 V**, not the ESP32, so the node can never drive the bus |
| VCC / GND | board 3.3 V / GND (use a 3.3 V transceiver, or level-shift RXD) |

The CAN controller runs listen-only. The driver requires a TX pin, so it is
given GPIO21, which must stay unconnected. In listen-only mode GPIO21 only ever
outputs recessive (high). In listen-only
mode it never sends frames, ACKs or error flags.

How it sleeps and wakes:
1. **Sleeping:**
   - Once no CAN frame, BLE write or serial command has arrived for 10 s, the
     board fades the strip out over 1 s, saves its state and enters deep
     sleep.
   - The MOSFET gates are held low while it sleeps.
   - It never sleeps while a computer is on its USB port, so flashing and the
     serial console keep working. `autosleep off` also stops it from sleeping,
     until the next reset.
2. **Waking:**
   - Only GPIO0–5 can wake the C3; this design uses GPIO4.
   - While the car's bus sleeps, RXD idles high. The first frame after the car
     wakes its bus (unlock, door, ACC) pulls GPIO4 low, and the C3 boots
     within a few hundred ms.
3. **After waking:** the board restores the saved colour, restarts CAN and
   decodes power mode, doors, locks, security and fob presses. It prints each
   change as `car: ...` on the serial console. `can` shows the current car
   state.

If RXD is stuck low (an unpowered transceiver, or a short to GND), the board
can't wake on CAN: a wake-on-low would fire immediately. In that case it prints
a warning and sleeps with a 60 s timer wake instead. `can` shows the current
level on GPIO4, which should read HIGH while the bus is idle.

Bench test: unplug USB from the computer and power the board some other way.
Wait 10 s for it to sleep, then briefly connect GPIO4 to GND to wake it. You can
also type `sleep` to force sleep; the USB serial port drops when it does.

`firmware/test/replay.cpp` runs the same decoder over sniffer CSV logs on the
Mac:

```sh
cd firmware/test
c++ -std=c++17 -I ../carlights replay.cpp -o /tmp/replay
/tmp/replay ../../../logs/driver_door.csv
```

## Firmware

The firmware uses the Arduino core for ESP32 3.3.0, which the Arduino IDE
installs, and its built-in BLE library (the NimBLE stack on the C3). There are
no extra libraries.

```sh
CLI="/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli"
FQBN=esp32:esp32:esp32c3:CDCOnBoot=cdc
cd firmware
"$CLI" compile --fqbn $FQBN --output-dir build carlights
"$CLI" upload  --fqbn $FQBN -p /dev/cu.usbmodemXXXX carlights
"$CLI" monitor -p /dev/cu.usbmodemXXXX -c baudrate=115200
```

If the upload can't find the board, hold BOOT, tap RESET, release BOOT, then
upload again.

**Behaviour:**
- **PWM:** 2 kHz at 13 bits, with gamma 2.2 so that low brightness levels
  stay smooth.
- **Fades:** each change fades over the configured time. Fading happens in
  perceptual space, so it looks even.
- **Saved state:** the last state is saved to flash 3 s after the last change,
  which avoids wearing out the flash while you drag a slider. At power-on the
  board fades up to the saved state over 0.8 s.

**Serial console (115200):** type `help`. Commands:
- `?` shows the current state.
- `on` and `off` switch the strip on or off.
- `c R G B W` sets the colour.
- `b BRI` sets the brightness.
- `f MS` sets the fade time.
- `test` turns each channel on fully for 1 s, which checks the wiring.
- `info` shows the firmware version and pin map.

## BLE protocol

The board advertises as `CarLights` with the service
`384fe3c3-6530-4631-9b6e-e4c9c087b2f2`.

| Characteristic | UUID | Properties |
|---|---|---|
| state | `69d3fffc-838f-48be-86bc-c4f57791c058` | read, write, write without response, notify |
| info  | `db9d36d9-f57d-43c0-b5bd-8bffecb8ecc5` | read (UTF-8 version/pin string) |

The state value is 8 bytes:

| Byte | Meaning |
|---|---|
| 0 | flags: bit 0 = on; the other bits must be 0 |
| 1–4 | red, green, blue, white (0–255) |
| 5 | brightness (0–255), applied to all four channels |
| 6–7 | fade time in ms, little-endian |

- A 6-byte write keeps the current fade time.
- The board ignores writes with any other length or with reserved bits set.
- It sends a notification only for changes that did not come from BLE (for
  example, the serial console).

There is no pairing yet, so anyone nearby running a BLE app could change the
colours.

## iPhone app

The app is SwiftUI with CoreBluetooth, for iOS 17 and later. The Xcode project
is generated from `ios/project.yml`:

```sh
cd ios
xcodegen generate
open CarLights.xcodeproj
```

**First launch:**
- The app finds the first CarLights board and remembers it.
- From then on it reconnects automatically whenever the board powers up.
- To switch boards, use ⋯ → Forget this board.
- The controls stay disabled until the board's current state has been read,
  so the app never overwrites it with its defaults.

**TestFlight** (team 7Q2UN5YS5T, bundle ID `com.rawporkchop.carlights`):
1. In App Store Connect, go to My Apps → + → New App: iOS, bundle ID
   `com.rawporkchop.carlights`. You can first register the bundle ID by
   building to your phone in Xcode once.
2. In Xcode, choose the "Any iOS Device" destination, then Product → Archive →
   Distribute App → App Store Connect → Upload.
3. In App Store Connect → TestFlight, add yourself as an internal tester once
   the build has finished processing.
4. Bump `CURRENT_PROJECT_VERSION` in `project.yml` for each new upload.
