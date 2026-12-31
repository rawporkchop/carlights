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
   - Once no CAN frame, BLE write or serial command has arrived for the sleep
     time (60 s by default; 10 s to 5 min, set in the app's ⋯ menu), the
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
Wait for the sleep time (60 s by default) for it to sleep, then briefly connect GPIO4 to GND to wake it. You can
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

The Bluetooth PIN lives in `firmware/.env`, which is gitignored. Copy
`firmware/.env.example`, pick your own 6 digits, and build with
`firmware/build.sh`, which passes the PIN to the compiler. Without it the
build stops with an error, so a board never ships with a known PIN.

```sh
cp firmware/.env.example firmware/.env   # then edit BLE_PIN
firmware/build.sh                         # compile
firmware/build.sh /dev/cu.usbmodemXXXX    # compile and flash
CLI="/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli"
"$CLI" monitor -p /dev/cu.usbmodemXXXX -c baudrate=115200
```

If the upload can't find the board, hold BOOT, tap RESET, release BOOT, then
upload again.

**Behaviour:**
- **PWM:** 2 kHz at 13 bits, with gamma 2.2 so that low brightness levels
  stay smooth.
- **Fades:** each change fades over the configured time. Fading happens in
  perceptual space, so it looks even.
- **Saved state:** the routine stack and the mode are saved to flash when they
  arrive. After power-on or a wake from sleep, the board fades into whatever
  routine is active.
- **Edits don't restart routines (0.6.1):** when the app uploads a change, a
  routine whose trigger, delays and on/off switch are unchanged keeps its
  timers, even if it moved. Changing a colour or reordering cards doesn't cut
  short an out delay or restart an in delay.

**Serial console (115200):** type `help`. Commands:
- `?` shows the routines and the car state.
- `routines` lists the stack; active routines are marked `*`.
- `mode auto|off` switches the mode.
- `sim ...` fakes car state for bench tests (see below).
- `can` shows the CAN status and the decoded car state.
- `test` turns each channel on fully for 1 s, which checks the wiring.
- `info` shows the firmware version and pin map.
- `sleep` forces deep sleep; `autosleep on|off` turns automatic sleep on or off.
- `unpair` forgets every paired phone; `info` shows how many are paired and the wrong PINs since boot.

## Routines, scenes and BLE protocol

The board is the **source of truth**. It stores every scene, which scene is
active, and the mode. Phones download all of it when they connect and upload
only what you change. The board evaluates the active scene's routines by
itself against the car's CAN data, so it works with no phone nearby.

**Routines:**
- **A routine** reads "while <trigger> is <state>, show <R G B W at
  brightness>". It has an in-delay (how long the condition must hold first), an
  out-delay (how long it stays after the condition stops) and a fade time.
- **Priority:** each loop the board ticks every routine's timers, then walks
  the stack from the top and shows the first active routine, skipping the rest.
- **No active routine:** the strip fades to off.
- **Code:** `firmware/carlights/routines.h` (routines) and
  `firmware/carlights/scenes.h` (scenes and transfer), with host tests in
  `firmware/test/routines_test.cpp`.

| Trigger (source byte) | States (state byte) |
|---|---|
| 0 always | — |
| 1 any door, 2 driver, 3 passenger, 4 rear-left, 5 rear-right | 0 open, 1 closed, 2 locked, 3 unlocked |
| 6 power | 0 off, 1 accessory on (ACC/ON/running), 2 ignition on, 3 engine running |
| 7 alarm | 0 armed, 1 disarmed |
| 8 drive mode (0.7.3) | 0 normal, 1 sport, 2 individual |

For "any door", open and unlocked mean at least one door. Closed and locked
mean all four (and all four known). Car data that isn't known yet never matches.

**Bluetooth:** the board advertises as `oliverkl` with the service
`a919c11d-90bb-4000-b145-6d0291ecd904`.

| Characteristic | UUID | Format |
|---|---|---|
| control | `77628690-0961-4c2b-8ab8-d1d1d256ae35` | read, write, notify; 2 bytes: mode (0 off, 1 auto), active scene (0-based) |
| scenes | `b5a65667-b8ed-487c-acd6-4317007ff3f6` | write with response, notify; chunked transfer, see below |
| status | `8a2892eb-2905-4630-b61d-60323a45e787` | read, notify; 16 bytes, see below |
| info | `db9d36d9-f57d-43c0-b5bd-8bffecb8ecc5` | read; firmware name, version, pins |

**Scene document:**
- Byte 0: version (1).
- Byte 1: number of scenes, n (1–9).
- Then n scenes, each one byte k (0–16) followed by k 14-byte routines, encoded
  as:
  - source, state
  - R, G, B, W
  - brightness
  - in-delay ms, out-delay ms, fade ms (each u16, little-endian)
  - flags (bit 0 = enabled)

**Upload** (phone to board), one write each:
1. `01 len16`: begin.
2. `02 off16 data…`: a chunk. Chunks must arrive in order.
3. `03`: commit.

The board validates the whole document, saves it and activates it. Any bad
message leaves the old document in place.

**Download** (board to phone): the phone writes `10 off16 max8`, and the board
notifies `11 total16 off16 data…`, at most `max` bytes. Repeat until
`off + len = total`.

**Keepalive:** the app writes `20` to the scenes characteristic every 4 s
while it is open in the foreground. The board sleeps once the sleep time has
passed since the last write, so it stays awake while you edit and can sleep once the app is closed.
Before sleeping, the board disconnects the phone, so the app locks editing
straight away.

**Sleep time:** the app writes `30 s16` to the scenes characteristic: the
seconds of quiet before the board sleeps, little-endian. The board clamps it to
10–300 s, saves it in flash and reports the value it uses in status bytes
13–14. Firmware before 0.4.2 sends a 13-byte status and has a fixed 10 s.

**Status** (16 bytes, notified at most 10 times a second, and only on change):

| Byte | Contents |
|---|---|
| 0 | bit 0 = CAN frames in the last 2 s |
| 1 | power mode (0xFF unknown) |
| 2 | doors open: bits 0–3 = driver, passenger, rear-left, rear-right; bits 4–7 = known |
| 3 | doors unlocked: same layout as byte 2 |
| 4 | security (0xFF unknown) |
| 5 | index of the routine shown (0xFF none) |
| 6 | mode |
| 7–10 | R, G, B, W shown |
| 11 | brightness shown |
| 12 | active scene |
| 13–14 | sleep time in seconds, little-endian |
| 15 | drive mode: 0 normal, 1 sport, 2 individual, 3 other, FF unknown (0.7.3) |

**Upgrading from 0.3.x:** firmware 0.4.0 turns the single routine stack saved
by 0.3.x into scene 1.

**Bluetooth firmware update (0.6.0):** `firmware/build.sh` also copies the
app image and its version into `ios/CarLights/Firmware/` (gitignored: it
contains the PIN). Build the iOS app afterwards, and when the board runs an
older version, ⋯ › Update board sends it over Bluetooth in about a minute.
The first firmware with this feature has to go over USB.

The ota characteristic (`5e1b7c3a-2f4d-4e8b-9a61-0c7d3f2b8e14`, paired links
only) carries:

| Phone to board | Meaning |
|---|---|
| `01 size32 md5[16]` | begin |
| `02 off32 data…` | a chunk, in order (write without response) |
| `03` | finish |
| `04` | abort |

| Board to phone (notify) | Meaning |
|---|---|
| `81 rc` | begun |
| `82 written32` | progress, every 16 KB |
| `83 rc` | finished; restarting into it if rc is 0 |
| `8F rc written32` | failed and aborted |

rc: 0 ok, 1 out of order, 2 too big, 3 flash write failed, 4 checksum or image
check failed, 5 couldn't start.

Safety:
- The image goes to the spare app slot. The board only boots it if the whole
  image arrived and its MD5 and format check out. A dropped link or a bad image
  leaves the running firmware in place.
- The new firmware runs on trial until a paired phone connects. If the board
  restarts before that, the bootloader goes back to the previous firmware.
- Only a PIN-paired phone can send an update, and the board stays awake
  while one is running.

**Raw CAN log (0.7.0):** ⋯ › CAN log… streams every frame the board
receives to the phone, so you can sniff the bus without swapping in the
CANable. It works like `canable_safe_sniffer.py`:
- Choose a learning time (5–60 s). The app learns which bits change on their
  own, then shows only bits that change after that: open a door and its bit
  appears. "All frames" shows every frame instead.
- Every frame is saved to a CSV file with the sniffer's columns
  (`time_s,id,extended,rtr,len,data_hex`). Files are in the Files app
  (On My iPhone › CarLights) and under Saved logs in the log screen, where you
  can share or delete them. Times come from the board's clock.
- Keep the app on screen: iOS pauses Bluetooth in the background, so the log
  stops when the app leaves the screen, and the screen won't auto-lock while
  logging. The log also stops if the link drops; the file keeps what arrived.
- The board stays listen-only: logging only reads frames it already receives.
- Logs can contain personal data the car broadcasts (such as a paired phone's
  Bluetooth name). Keep them out of the repo.

The log characteristic (`c3e0f4a2-7b19-4d6e-8f35-2a9b1d0e6c47`, paired links
only): write `01` to start and `00` to stop. It stops by itself on disconnect
and when an update begins. The board packs frames into notifications as
described in `canlog.h`:
`A1 t0_ms32 drops16` followed by frames `dt8 id32 len8 data[len]`, where bit 31
of the id means extended and bit 30 means a remote frame. `drops` counts frames
the board couldn't send (its 256-frame queue overflowed, or the CAN controller
missed them); the app shows it as "lost". B-CAN runs at about 420 frames/s
(~6 KB/s), so the board asks for a 15–30 ms connection interval while logging.

**New characteristics and iOS's cache (0.7.2):** iOS remembers a paired
board's characteristics and only looks again when the board sends Service
Changed. Firmware that adds, removes or changes a characteristic must bump
`GATT_LAYOUT` in `carlights.ino`; at boot the board then flags the change, and
NimBLE tells each paired phone as soon as it reconnects. The board saves each
phone's Service Changed subscription with its pairing (`bonds.h`), and only
that one: the app subscribes to everything else on every connection, and
storing those would overflow NimBLE's 8 slots with a second phone, which
NimBLE handles by deleting the oldest pairing. Phones paired under older
firmware get the notice directly on their first connection. The app also
retries a stalled scene download, so a notice arriving mid-sync can't leave it
stuck.

**Pairing (0.5.0):**
- Every characteristic needs an encrypted link whose key came from PIN
  pairing, so nobody nearby can read the car's lock state or change the
  lights. The first time, iOS asks for the PIN from `firmware/.env`, and after
  that it reconnects without asking.
- Pairings are saved in flash, so they survive deep sleep. The ESP32 core keeps
  NimBLE's pairings in RAM only, so `bonds.h` saves them itself. The board
  keeps up to 3 phones.
- **Wrong PINs:** after 5 in one wake, the board only lets in phones that are
  already paired, until it next sleeps. Only a paired phone keeps it awake.
- **Forgetting phones:** the app's ⋯ › Forget all phones writes `31` to the
  scenes characteristic, and the serial command `unpair` does the same. The
  board then drops every pairing. iOS keeps its own copy, so forget oliverkl
  in Settings › Bluetooth before pairing again.
- **Upgrading from 0.4.x:** the first connection after flashing asks for the
  PIN.

**Serial bench commands:** with no CAN bus, `sim` fakes the car state:
- `sim driver open|closed|locked|unlocked`; the other doors are `passenger`,
  `rl` and `rr`.
- `sim power off|acc|on|run`
- `sim alarm armed|disarmed`
- `sim drive normal|sport|individual`

**Drive mode (0.7.3):** from `0x0EF99550` byte 0, sent every 100 ms: high
nibble 0 = Normal, 2 = Sport, F = Individual (02 / 22 / F2 in the log). Found
with the app's CAN log by switching modes; byte 3 bit 1 pulses for ~200 ms at
each change. `0x12F99350` byte 3 (04 / 07 / 0E) and `0x12F99050` byte 0
(04 / 08 / 00) carry the same thing but only when it changes, so a board
that wakes later would miss them. The app only offers the trigger when the
board runs 0.7.3 or later; older firmware would reject the routine.

`routines` lists the stack and marks active routines with `*`. `mode auto|off`
switches the mode.

## iPhone app

The app is SwiftUI with CoreBluetooth and Liquid Glass, for iOS 26 and later.
The Xcode project is generated from `ios/project.yml`:

```sh
cd ios
xcodegen generate
open CarLights.xcodeproj
```

**The screen:**
- **Header:** a glass power button switches between auto (follow the actions)
  and off. While the board can't be reached (it's asleep, or out of range), the
  button shows a moon and can't be pressed.
- **Car:** a top-down car whose doors swing open, with a lock state beside each
  door and the power mode below.
- **Action stack:** the car and the stack scroll together. The cards are glass,
  highest priority at the top.
  - Long-press a card to drag it.
  - Tap a card to edit its trigger, colour wheel, brightness, white, in-delay,
    out-delay and fade.
  - The ⋯ menu duplicates or deletes it.
  - **Clear all**, at the top right of the stack, empties the scene after a
    confirmation.
- **Scenes:** a glass scene bar along the bottom, `− 1 2 … +`. It starts with
  one scene.
  - **+** adds a copy of the active scene.
  - **−** removes the active scene after a confirmation.
- **Background:** follows the colour the LEDs are showing, dimmed.

**Syncing:**
- On connect, the app downloads everything from the board. Until that finishes,
  the stack shows a skeleton of the last-known scenes with a shimmer, adapted
  from LIMIT/DAW's `ShimmerSweepOverlay`.
- While the board is asleep or out of reach, it shows the skeleton without the
  shimmer, and nothing can be edited.
- Once synced, edits upload 0.3 s after you stop. Only the parts that changed
  are sent: the scenes and/or the control.
- The card the board is currently showing gets a glowing outline.

**Demo mode:** for simulator screenshots, launching with `-demo` fakes a board
and fills in sample actions. Add `-expand` to open the first card, `-animdemo` to open and close it in a loop, `-asleep` to
show an unreachable board, or `-loading` to show the shimmering skeleton.

**TestFlight** (team 7Q2UN5YS5T, bundle ID `com.oliverkl.carlights`):
1. In App Store Connect, go to My Apps → + → New App: iOS, bundle ID
   `com.oliverkl.carlights`. You can first register the bundle ID by
   building to your phone in Xcode once.
2. In Xcode, choose the "Any iOS Device" destination, then Product → Archive →
   Distribute App → App Store Connect → Upload.
3. In App Store Connect → TestFlight, add yourself as an internal tester once
   the build has finished processing.
4. Bump `CURRENT_PROJECT_VERSION` in `project.yml` for each new upload.
