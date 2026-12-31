// CarLights: RGBW LED strip controller for the ESP32-C3 SuperMini.
//
// The phone app authors a stack of routines ("while <car state>, show <colour>")
// and uploads them over Bluetooth LE; the board evaluates them against the
// car's CAN bus on its own, phone or no phone. See routines.h.
//
// Hardware: one low-side logic-level N-MOSFET per channel (GPIO high = channel
// on), common-anode 12 V RGBW strip.
//   R = GPIO10, G = GPIO7, B = GPIO20, W = GPIO6
//
// Car CAN (B-CAN, 125 kbit/s) is received, never transmitted:
//   transceiver RXD -> GPIO4 (CAN receive and deep-sleep wake)
//   transceiver TXD -> tied to 3.3 V, not connected to the ESP32
// The board deep-sleeps once the bus has been idle for a while (60 s by
// default, 10 s to 5 min, set from the app), and the first
// frame after the car wakes its bus (unlock, door, ACC) pulls GPIO4 low and
// wakes it again. It never sleeps while a computer is on its USB port.
//
// BLE (see README.md):
// The board is the source of truth for every scene, the active scene and the
// mode; phones download them on connect and upload their edits.
//   control (read/write/notify)  2 bytes: mode (0 off, 1 auto), active scene
//   scenes  (write/notify)       chunked upload/download, see scenes.h
//   status  (read/notify)        16 bytes: car state + what the LEDs show
//   info     (read)              firmware name, version, pins
//   ota      (write/notify)      firmware update, see below
//   log      (write/notify)      raw CAN frames for the app's log, see canlog.h
//
// USB serial (115200, type "help") for bench tests, including "sim" to fake
// car state without a bus.

#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <Preferences.h>
#include <Update.h>
#include <esp_ota_ops.h>
#include <driver/gpio.h>
#include <driver/twai.h>
#include <esp_sleep.h>
#include <freertos/queue.h>
#include <math.h>

#include "carstate.h"
#include "routines.h"
#include "scenes.h"
#include "bonds.h"
#include "canlog.h"

#define FW_NAME    "CarLights"
#define BLE_NAME   "oliverkl"  // what phones show; the app finds the board by service UUID

// The Bluetooth PIN comes from firmware/.env (BLE_PIN=123456), passed in by
// firmware/build.sh, so it never lands in the repo.
#ifndef BLE_PIN
#error "No BLE_PIN: put BLE_PIN=<6 digits> in firmware/.env and build with firmware/build.sh"
#endif
static_assert(BLE_PIN >= 0 && BLE_PIN <= 999999, "BLE_PIN must be 6 digits");
// Wrong PINs allowed per wake before the board stops accepting new phones.
static const uint8_t PAIR_FAIL_LIMIT = 5;
#define FW_VERSION "0.7.3"

// ---------------------------------------------------------------- hardware --
static const uint8_t CH_PINS[4] = {10, 7, 20, 6};  // R, G, B, W
static const char CH_NAMES[4] = {'R', 'G', 'B', 'W'};
static const uint8_t PIN_STATUS_LED = 8;  // onboard LED, lit when LOW
static const uint32_t PWM_FREQ_HZ = 2000;
static const uint8_t PWM_BITS = 13;
static const uint32_t PWM_MAX = (1u << PWM_BITS) - 1;
static const float GAMMA = 2.2f;

// ---------------------------------------------------------------- CAN bus --
// Only GPIO0-5 can wake the C3 from deep sleep.
static const gpio_num_t PIN_CAN_RX = GPIO_NUM_4;
// The driver insists on a TX pin. GPIO21 is left unconnected: in listen-only
// mode the controller only ever outputs recessive (high) on it.
static const gpio_num_t PIN_CAN_TX_UNUSED = GPIO_NUM_21;
// Idle time before deep sleep, set from the app (scenes op 0x30) and kept in
// flash. The board enforces the range, so no write can keep it awake for long.
static const uint16_t SLEEP_DEFAULT_S = 60;
static const uint16_t SLEEP_MIN_S = 10;
static const uint16_t SLEEP_MAX_S = 300;
static uint16_t sleepAfterIdleS = SLEEP_DEFAULT_S;
// (a lambda, not a function: Arduino would put its generated prototypes here)
static auto clampSleep = [](uint32_t s) -> uint16_t { return s < SLEEP_MIN_S ? SLEEP_MIN_S : s > SLEEP_MAX_S ? SLEEP_MAX_S : s; };
// CAN bit stuffing limits a dominant (low) run to ~17 bits (136 us at 125k),
// so RXD low for longer than this is a wiring fault, not traffic.
static const uint32_t CAN_STUCK_LOW_US = 2000;
static const uint64_t STUCK_RETRY_SLEEP_US = 60ULL * 1000000ULL;

// -------------------------------------------------------------------- BLE --
#define SERVICE_UUID  "a919c11d-90bb-4000-b145-6d0291ecd904"
#define CONTROL_UUID  "77628690-0961-4c2b-8ab8-d1d1d256ae35"
#define OTA_UUID      "5e1b7c3a-2f4d-4e8b-9a61-0c7d3f2b8e14"
#define SCENES_UUID   "b5a65667-b8ed-487c-acd6-4317007ff3f6"
#define STATUS_UUID   "8a2892eb-2905-4630-b61d-60323a45e787"
#define INFO_UUID     "db9d36d9-f57d-43c0-b5bd-8bffecb8ecc5"
#define LOG_UUID      "c3e0f4a2-7b19-4d6e-8f35-2a9b1d0e6c47"

// ------------------------------------------------------------------ state --
enum Mode : uint8_t { MODE_OFF = 0, MODE_AUTO = 1 };
static const int SHOWN_FORCE = -2;  // forces the output to be re-applied
static const uint32_t STATUS_MIN_INTERVAL_MS = 100;

static Mode mode = MODE_AUTO;
static routines::Stack stack;  // the active scene's routines
static uint8_t sceneDoc[scenes::MAX_DOC];
static size_t sceneDocLen = 0;
static scenes::Index sceneIx;
static uint8_t activeScene = 0;
static scenes::Upload upload;
static int shownIdx = SHOWN_FORCE;  // routine currently on the LEDs, -1 = none
static routines::Look shownLook = {{0, 0, 0, 0}, 0};

static float level[4];  // current perceptual level per channel, 0..1
static float fadeFrom[4], fadeTo[4];
static uint32_t fadeStartMs, fadeDurMs;
static bool fading = false;
static int32_t lastDuty[4] = {-1, -1, -1, -1};
static bool testRunning = false;

static Preferences prefs;

static BLEServer *server;
static BLECharacteristic *controlChar, *scenesChar, *statusChar;
static volatile bool bleConnected = false;
static volatile bool bleAuthed = false;     // link encrypted with a PIN-paired key
static volatile uint8_t pairFails = 0;      // wrong PINs since boot
static volatile bool pinAttempt = false;    // this connection is doing PIN pairing
static volatile bool kickPeer = false;      // drop the link (locked out, or bonds cleared)
static volatile bool markValid = false;     // a paired phone connected: keep this firmware
static volatile bool needAdvertise = false;
static volatile bool bleActivity = false;

static car::State carState;
static bool canRunning = false;
static char canError[64] = "";
static bool autoSleep = true;
static uint32_t lastActivityMs = 0;  // last CAN frame, BLE write or serial command
static uint32_t lastFrameMs = 0;

// Raw CAN log for the app (canlog.h). The phone asks on the BLE host task;
// loop() does the work.
static volatile int8_t logRequest = -1;  // -1 nothing, 0 stop, 1 start
static bool logOn = false;
static canlog::Ring<256> logRing;  // about half a second of B-CAN traffic
static uint32_t logDrops = 0, logMissedBase = 0, logSentMs = 0;
static BLECharacteristic *logChar;

// BLE writes arrive on the BLE host task; loop() handles them in order.
struct BleMsg {
  uint8_t kind;  // 0 = control, 1 = scenes
  uint8_t len;
  uint8_t data[200];
};
static QueueHandle_t bleQueue;

// ----------------------------------------------------------------- output --
static void writeOutputs() {
  for (int i = 0; i < 4; i++) {
    int32_t duty = lroundf(powf(level[i], GAMMA) * PWM_MAX);
    if (duty != lastDuty[i]) {
      ledcWrite(CH_PINS[i], duty);
      lastDuty[i] = duty;
    }
  }
}

static void fadeTo4(const float to[4], uint32_t ms) {
  for (int i = 0; i < 4; i++) {
    fadeFrom[i] = level[i];
    fadeTo[i] = to[i];
  }
  fadeStartMs = millis();
  fadeDurMs = ms;
  fading = true;
}

static void showLook(const routines::Look &l, uint32_t fadeMs) {
  float to[4];
  for (int i = 0; i < 4; i++) to[i] = (l.rgbw[i] / 255.0f) * (l.brightness / 255.0f);
  shownLook = l;
  fadeTo4(to, fadeMs);
}

static void serviceFade() {
  if (!fading) return;
  uint32_t elapsed = millis() - fadeStartMs;
  float k = (fadeDurMs == 0) ? 1.0f : fminf(1.0f, elapsed / (float)fadeDurMs);
  for (int i = 0; i < 4; i++) level[i] = fadeFrom[i] + (fadeTo[i] - fadeFrom[i]) * k;
  writeOutputs();
  if (k >= 1.0f) fading = false;
}

// --------------------------------------------------------------- routines --
static void serviceRoutines() {
  int idx = stack.update(carState, millis());  // timers tick even while off
  if (mode == MODE_OFF) idx = -1;
  if (idx == shownIdx) return;
  // Entering a routine uses its fade; leaving to nothing uses the old one's.
  uint32_t fade = 500;
  if (idx >= 0) fade = stack.at(idx).fadeMs;
  else if (shownIdx >= 0 && shownIdx < stack.count()) fade = stack.at(shownIdx).fadeMs;
  static const routines::Look dark = {{0, 0, 0, 0}, 0};
  showLook(idx >= 0 ? stack.at(idx).look : dark, fade);
  if (idx != shownIdx && shownIdx != SHOWN_FORCE) Serial.printf("routine: %d -> %d\n", shownIdx, idx);
  shownIdx = idx;
}

static void activateScene() {
  if (activeScene >= sceneIx.count) activeScene = 0;
  stack.deserialize(sceneDoc + sceneIx.offset[activeScene], sceneIx.length[activeScene], millis());
  shownIdx = SHOWN_FORCE;
}

static void publishControl(bool notify) {
  uint8_t v[2] = {mode, activeScene};
  controlChar->setValue(v, 2);
  if (notify && bleAuthed) controlChar->notify();
}

static void loadScenes() {
  size_t n = prefs.getBytesLength("scenes");
  if (n && n <= sizeof(sceneDoc) && prefs.getBytes("scenes", sceneDoc, n) == n && scenes::parse(sceneDoc, n, sceneIx)) {
    sceneDocLen = n;
  } else {
    // 0.3.x kept a single routine stack: it becomes scene 1.
    uint8_t old[routines::Stack::MAX_SERIALIZED];
    size_t m = prefs.getBytesLength("routines");
    if (m && m <= sizeof(old) && prefs.getBytes("routines", old, m) == m) {
      sceneDocLen = scenes::singleScene(old, m, sceneDoc);
    } else {
      sceneDoc[0] = scenes::VERSION; sceneDoc[1] = 1; sceneDoc[2] = 0;  // one empty scene
      sceneDocLen = 3;
    }
    if (!scenes::parse(sceneDoc, sceneDocLen, sceneIx)) {
      sceneDoc[0] = scenes::VERSION; sceneDoc[1] = 1; sceneDoc[2] = 0;
      sceneDocLen = 3;
      scenes::parse(sceneDoc, sceneDocLen, sceneIx);
    }
  }
  uint8_t m = prefs.getUChar("mode", MODE_AUTO);
  mode = m == MODE_OFF ? MODE_OFF : MODE_AUTO;
  activeScene = prefs.getUChar("active", 0);
  activateScene();
  Serial.printf("scenes: %u (%u bytes), active %u with %u routines\n", sceneIx.count, (unsigned)sceneDocLen,
                activeScene + 1, stack.count());
}

static void setControl(Mode m, uint8_t scene, bool notify) {
  if (scene >= sceneIx.count) scene = sceneIx.count - 1;
  bool sceneChanged = scene != activeScene;
  if (m != mode) prefs.putUChar("mode", m);
  if (sceneChanged) prefs.putUChar("active", scene);
  mode = m;
  activeScene = scene;
  if (sceneChanged) activateScene();
  publishControl(notify);
}

static void setMode(Mode m) { setControl(m, activeScene, true); }

static void printRoutines() {
  Serial.printf("mode=%s, scene %u of %u, %u routines, showing %d\n", mode == MODE_AUTO ? "auto" : "off",
                activeScene + 1, sceneIx.count, stack.count(), shownIdx);
  for (uint8_t i = 0; i < stack.count(); i++) {
    const routines::Routine &r = stack.at(i);
    Serial.printf("  %u%s src=%u state=%u rgbw=%u,%u,%u,%u bri=%u in=%u out=%u fade=%u%s\n", i,
                  r.active() ? "*" : " ", r.when.source, r.when.state, r.look.rgbw[0], r.look.rgbw[1], r.look.rgbw[2],
                  r.look.rgbw[3], r.look.brightness, r.inDelayMs, r.outDelayMs, r.fadeMs, r.enabled ? "" : " (disabled)");
  }
}

// ----------------------------------------------------------------- status --
// [0] flags (bit0 = CAN frames in the last 2 s)  [1] power mode (0xFF unknown)
// [2] doors open: bits0-3 driver,pass,RL,RR; bits4-7 known
// [3] doors unlocked: same layout  [4] security (0xFF unknown)
// [5] routine shown (0xFF none)  [6] mode  [7..10] R G B W  [11] brightness
// [12] active scene  [13..14] sleep-after-idle seconds, little endian
static const size_t STATUS_LEN = 16;

static void buildStatus(uint8_t *b) {
  b[0] = (canRunning && carState.frames && millis() - lastFrameMs < 2000) ? 0x01 : 0x00;
  b[1] = carState.powerMode < 0 ? 0xFF : (uint8_t)carState.powerMode;
  b[2] = b[3] = 0;
  for (int i = 0; i < car::DOOR_COUNT; i++) {
    if (carState.doorOpen[i] >= 0) b[2] |= (1 << (i + 4)) | (carState.doorOpen[i] << i);
    if (carState.unlocked[i] >= 0) b[3] |= (1 << (i + 4)) | (carState.unlocked[i] << i);
  }
  b[4] = carState.security < 0 ? 0xFF : (uint8_t)carState.security;
  b[5] = shownIdx >= 0 ? shownIdx : 0xFF;
  b[6] = mode;
  memcpy(b + 7, shownLook.rgbw, 4);
  b[11] = shownLook.brightness;
  b[12] = activeScene;
  b[13] = sleepAfterIdleS & 0xFF;
  b[14] = sleepAfterIdleS >> 8;
  b[15] = carState.driveMode < 0 ? 0xFF : (uint8_t)carState.driveMode;  // 0 normal, 1 sport, 2 individual, 3 other
}

static void serviceStatus() {
  static uint8_t last[STATUS_LEN];
  static uint32_t lastMs = 0;
  if (!statusChar || millis() - lastMs < STATUS_MIN_INTERVAL_MS) return;
  uint8_t b[STATUS_LEN];
  buildStatus(b);
  if (!memcmp(b, last, STATUS_LEN)) return;
  memcpy(last, b, STATUS_LEN);
  lastMs = millis();
  statusChar->setValue(b, STATUS_LEN);
  if (bleAuthed) statusChar->notify();
}

// ------------------------------------------------------------ BLE handlers --
// --------------------------------------------------- Bluetooth firmware update --
// Phone to board on the ota characteristic (paired links only):
//   01 size32 md5[16]   begin       02 off32 data...   a chunk, in order
//   03                  finish      04                 abort
// Board to phone (notify): 81 rc (begin), 82 written32 (every 16 KB),
//   83 rc (finished; restarting if 0), 8F rc written32 (failed, aborted).
// rc: 0 ok, 1 out of order, 2 too big, 3 flash write failed, 4 checksum or
//   image check failed, 5 couldn't start.
// The image goes to the spare app slot. Only a complete image whose MD5 and
// format check out is made the boot slot; anything else leaves the running
// firmware alone. The new firmware runs on trial until a paired phone
// connects; if it restarts before that, the bootloader rolls back.
struct OtaReply { uint8_t len; uint8_t b[6]; };
static QueueHandle_t otaReplies;
static volatile bool otaActive = false;
static volatile bool otaRestart = false;
static volatile bool otaFinish = false;  // finish requested; done in loop()
static uint32_t otaSize = 0, otaWritten = 0;

static void otaReply(std::initializer_list<uint8_t> bytes) {
  OtaReply r = {};
  for (uint8_t b : bytes) if (r.len < sizeof(r.b)) r.b[r.len++] = b;
  xQueueSend(otaReplies, &r, 0);
}
static void otaReply32(uint8_t op, uint32_t v, int rc = -1) {
  if (rc < 0) otaReply({op, (uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24)});
  else otaReply({op, (uint8_t)rc, (uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24)});
}
static void otaFail(uint8_t rc) {
  if (otaActive) Update.abort();
  otaActive = false;
  otaReply32(0x8F, otaWritten, rc);
}

// Runs in the Bluetooth host task, so a slow flash write holds the link back
// (link-layer flow control) instead of dropping data.
class OtaCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    const uint8_t *d = (const uint8_t *)v.c_str();
    size_t n = v.length();
    if (!bleAuthed || n == 0) return;
    bleActivity = true;
    switch (d[0]) {
      case 0x01: {
        if (n != 21) return otaReply({0x81, 1});
        if (otaActive) Update.abort();
        otaActive = false;
        logRequest = 0;  // the update gets the whole link
        otaSize = d[1] | d[2] << 8 | d[3] << 16 | (uint32_t)d[4] << 24;
        otaWritten = 0;
        char md5[33];
        for (int i = 0; i < 16; i++) snprintf(md5 + 2 * i, 3, "%02x", d[5 + i]);
        const esp_partition_t *spare = esp_ota_get_next_update_partition(nullptr);
        if (!spare || otaSize == 0 || otaSize > spare->size) return otaReply({0x81, 2});
        if (!Update.begin(otaSize, U_FLASH) || !Update.setMD5(md5)) {
          Update.abort();
          return otaReply({0x81, 5});
        }
        otaActive = true;
        Serial.printf("ota: receiving %lu bytes\n", (unsigned long)otaSize);
        return otaReply({0x81, 0});
      }
      case 0x02: {
        if (!otaActive || n < 6) return otaFail(1);
        uint32_t off = d[1] | d[2] << 8 | d[3] << 16 | (uint32_t)d[4] << 24;
        size_t len = n - 5;
        if (off != otaWritten || otaWritten + len > otaSize) return otaFail(1);
        if (Update.write((uint8_t *)d + 5, len) != len) return otaFail(3);
        uint32_t before = otaWritten;
        otaWritten += len;
        if (otaWritten / 16384 != before / 16384) otaReply32(0x82, otaWritten);
        return;
      }
      case 0x03:
        if (!otaActive || otaWritten != otaSize) return otaFail(1);
        // Verifying the image needs more stack than the BLE host task has
        // (5 KB), so loop() (8 KB) does it.
        otaActive = false;
        otaFinish = true;
        return;
      case 0x04:
        if (otaActive) Update.abort();
        otaActive = false;
        Serial.println("ota: aborted by the phone");
        return;
    }
  }
  void onWrite(BLECharacteristic *, ble_gap_conn_desc *) override {}  // see QueueCallbacks
};
static BLECharacteristic *otaChar;

// Keep rollback armed after an update: confirm only once a paired phone
// connects (see markValid), not at boot as the core would.
extern "C" bool verifyRollbackLater() { return true; }

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *, ble_gap_conn_desc *d) override {
    bleConnected = true;
    bleAuthed = false;
    pinAttempt = false;
    // After too many wrong PINs, only phones that already paired get in.
    if (pairFails >= PAIR_FAIL_LIMIT && !bonds::isBonded(d->peer_id_addr)) kickPeer = true;
    // No bleActivity here: only a paired phone keeps the board awake.
  }
  void onDisconnect(BLEServer *) override {
    if (otaActive) {  // same task as OtaCallbacks, so no race
      Update.abort();
      otaActive = false;
    }
    bleConnected = false;
    bleAuthed = false;
    logRequest = 0;
    needAdvertise = true;
  }
  // NimBLE asks for the passkey only when a phone is pairing with the PIN.
  uint32_t onPassKeyRequest() override {
    pinAttempt = true;
    return BLE_PIN;
  }
  void onAuthenticationComplete(ble_gap_conn_desc *d) override {
    if (d->sec_state.encrypted && d->sec_state.authenticated) {
      bleAuthed = true;
      bleActivity = true;  // a fresh connection gets the full idle window
      pairFails = 0;
      markValid = true;
    } else {
      // Only a failed PIN entry counts towards the lockout. A phone using a
      // key the board no longer has (after Forget all phones) also fails
      // here, and must not lock its owner out of pairing again.
      if (pinAttempt) pairFails = pairFails + 1;
      kickPeer = true;
    }
  }
};

class LogCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    if (!bleAuthed || v.length() != 1 || otaActive) return;
    bleActivity = true;
    logRequest = v[0] == 1 ? 1 : 0;
  }
  void onWrite(BLECharacteristic *, ble_gap_conn_desc *) override {}  // see QueueCallbacks
};

class QueueCallbacks : public BLECharacteristicCallbacks {
 public:
  explicit QueueCallbacks(uint8_t kind) : kind_(kind) {}
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    bleActivity = true;
    BleMsg m;
    m.kind = kind_;
    m.len = v.length() <= sizeof(m.data) ? v.length() : 0xFF;  // 0xFF = too long
    memcpy(m.data, v.c_str(), min((size_t)v.length(), sizeof(m.data)));
    xQueueSend(bleQueue, &m, 0);
  }
  // ESP32 core 3.3.0 (NimBLE) calls onWrite(c) AND onWrite(c, desc) for each
  // write, and the default onWrite(c, desc) calls onWrite(c) again: every
  // write would arrive twice. Swallow the second call.
  void onWrite(BLECharacteristic *, ble_gap_conn_desc *) override {}

 private:
  uint8_t kind_;
};

static void serviceBle() {
  BleMsg m;
  while (xQueueReceive(bleQueue, &m, 0) == pdTRUE) {
    if (m.len == 0xFF) {
      Serial.println("ble: write too long, ignored");
      continue;
    }
    if (m.kind == 0) {
      if (m.len == 2 && m.data[0] <= MODE_AUTO && m.data[1] < sceneIx.count) {
        setControl((Mode)m.data[0], m.data[1], false);
        Serial.printf("ble: mode %s, scene %u\n", mode == MODE_AUTO ? "auto" : "off", activeScene + 1);
      } else {
        Serial.println("ble: bad control write");
        publishControl(true);  // tell the phone what is really set
      }
    } else if (m.len == 1 && m.data[0] == 0x20) {
      // Keepalive: the app sends one every few seconds while it is open, so
      // the board stays awake while someone is editing. Activity is counted
      // in onWrite; there is nothing else to do.
    } else if (m.len >= 1 && m.data[0] == 0x10) {
      uint8_t out[200];
      size_t n = scenes::downloadChunk(sceneDoc, sceneDocLen, m.data, m.len, out, sizeof(out));
      if (n) {
        scenesChar->setValue(out, n);
        if (bleAuthed) scenesChar->notify();
      } else {
        Serial.println("ble: bad download request");
      }
    } else if (m.len == 1 && m.data[0] == 0x31) {
      // Forget every paired phone. Only a paired phone can send this.
      bonds::clear();
      Serial.println("ble: all paired phones forgotten");
      kickPeer = true;  // this phone's key is gone too
    } else if (m.len == 3 && m.data[0] == 0x30) {
      // Sleep-after-idle seconds (little endian). Clamped, saved, and echoed
      // in the status, so the app shows what the board really uses.
      sleepAfterIdleS = clampSleep(m.data[1] | (m.data[2] << 8));
      prefs.putUShort("sleep", sleepAfterIdleS);
      Serial.printf("ble: sleep after %u s idle\n", sleepAfterIdleS);
    } else {
      scenes::Upload::Result r = upload.message(m.data, m.len);
      if (r == scenes::Upload::COMMITTED) {
        memcpy(sceneDoc, upload.doc(), upload.size());
        sceneDocLen = upload.size();
        sceneIx = upload.index();
        prefs.putBytes("scenes", sceneDoc, sceneDocLen);
        if (activeScene >= sceneIx.count) {
          activeScene = sceneIx.count - 1;
          prefs.putUChar("active", activeScene);
          publishControl(false);
        }
        activateScene();
        Serial.printf("ble: %u scenes received (%u bytes)\n", sceneIx.count, (unsigned)sceneDocLen);
      } else if (r == scenes::Upload::ERROR) {
        Serial.printf("ble: bad scenes message (op 0x%02X, %u bytes)\n", m.len ? m.data[0] : 0, m.len);
      }
    }
  }
}

// Reads and writes need an encrypted link whose key came from PIN pairing;
// the stack refuses them otherwise, and iOS then asks for the PIN.
static const uint32_t PAIRED = BLECharacteristic::PROPERTY_READ_ENC | BLECharacteristic::PROPERTY_READ_AUTHEN |
                               BLECharacteristic::PROPERTY_WRITE_ENC | BLECharacteristic::PROPERTY_WRITE_AUTHEN;

static void setupBle() {
  bleQueue = xQueueCreate(40, sizeof(BleMsg));
  BLEDevice::init(BLE_NAME);
  // Passkey pairing with a fixed PIN: bonded, MITM-protected, Secure Connections.
  // (Set on NimBLE directly: BLESecurity in core 3.3.0 doesn't link under NimBLE.)
  // The board "displays" the PIN, so the phone is the one that asks for it;
  // the PIN itself comes from onPassKeyRequest.
  ble_hs_cfg.sm_io_cap = BLE_HS_IO_DISPLAY_ONLY;
  ble_hs_cfg.sm_bonding = 1;
  ble_hs_cfg.sm_mitm = 1;
  ble_hs_cfg.sm_sc = 1;
  ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
  ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
  Serial.printf("ble: %d paired phone(s) restored\n", bonds::begin(prefs));
  server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService *svc = server->createService(SERVICE_UUID);
  controlChar = svc->createCharacteristic(
      CONTROL_UUID, BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_NOTIFY | PAIRED);
  controlChar->setCallbacks(new QueueCallbacks(0));
  publishControl(false);

  scenesChar = svc->createCharacteristic(SCENES_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_NOTIFY | PAIRED);
  scenesChar->setCallbacks(new QueueCallbacks(1));

  statusChar = svc->createCharacteristic(STATUS_UUID, BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY | PAIRED);
  uint8_t st[STATUS_LEN];
  buildStatus(st);
  statusChar->setValue(st, STATUS_LEN);

  otaReplies = xQueueCreate(8, sizeof(OtaReply));
  otaChar = svc->createCharacteristic(OTA_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR |
                                                    BLECharacteristic::PROPERTY_NOTIFY | PAIRED);
  otaChar->setCallbacks(new OtaCallbacks());

  logChar = svc->createCharacteristic(LOG_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_NOTIFY | PAIRED);
  logChar->setCallbacks(new LogCallbacks());

  BLECharacteristic *info = svc->createCharacteristic(INFO_UUID, BLECharacteristic::PROPERTY_READ | PAIRED);
  char infoStr[112];
  snprintf(infoStr, sizeof(infoStr), "%s %s; R=GPIO%u G=GPIO%u B=GPIO%u W=GPIO%u; CAN RX=GPIO%d", FW_NAME,
           FW_VERSION, CH_PINS[0], CH_PINS[1], CH_PINS[2], CH_PINS[3], (int)PIN_CAN_RX);
  info->setValue(String(infoStr));

  svc->start();
  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(true);  // the name goes in the scan response
  BLEDevice::startAdvertising();
}

// iOS caches a paired board's characteristics and only looks again when the
// board says they changed (Service Changed). Bump GATT_LAYOUT whenever a
// characteristic is added, removed or changes properties.
//   1: up to 0.6.x    2: 0.7.0, the log characteristic
static const uint8_t GATT_LAYOUT = 2;
static bool gattChangedPending = false;

// After setupBle (the GATT table starts with advertising). Phones whose
// Service Changed subscription the board remembers get the notice from NimBLE
// as soon as they reconnect. Older firmware didn't remember it, so if there
// are none, the first paired phone to connect is told directly.
static void checkGattLayout() {
  if (prefs.getUChar("gattlayout", 0) == GATT_LAYOUT) return;
  prefs.putUChar("gattlayout", GATT_LAYOUT);
  if (bonds::phones() == 0) return;  // nobody has a cached copy
  if (bonds::serviceChangedListeners() > 0) {
    ble_svc_gatt_changed(0x0001, 0xFFFF);
    Serial.println("ble: characteristics changed; paired phones are told when they reconnect");
  } else {
    gattChangedPending = true;
  }
}

// ------------------------------------------------------------- CAN receive --
static void printCarEvent(const char *text) { Serial.printf("car: %s\n", text); }

static bool canBegin() {
  // Listen-only: the controller never sends a frame, an ACK or an error flag.
  twai_general_config_t g = TWAI_GENERAL_CONFIG_DEFAULT(PIN_CAN_TX_UNUSED, PIN_CAN_RX, TWAI_MODE_LISTEN_ONLY);
  g.rx_queue_len = 64;
  twai_timing_config_t t = TWAI_TIMING_CONFIG_125KBITS();
  twai_filter_config_t f = TWAI_FILTER_CONFIG_ACCEPT_ALL();
  esp_err_t err = twai_driver_install(&g, &t, &f);
  if (err != ESP_OK) {
    snprintf(canError, sizeof(canError), "driver install: %s", esp_err_to_name(err));
    Serial.printf("ERROR: CAN %s\n", canError);
    return false;
  }
  err = twai_start();
  if (err != ESP_OK) {
    snprintf(canError, sizeof(canError), "start: %s", esp_err_to_name(err));
    Serial.printf("ERROR: CAN %s\n", canError);
    twai_driver_uninstall();
    return false;
  }
  gpio_pullup_en(PIN_CAN_RX);  // recessive level when no transceiver is attached
  canError[0] = 0;
  return true;
}

static void canEnd() {
  if (!canRunning) return;
  twai_stop();
  twai_driver_uninstall();
  canRunning = false;
}

static void serviceCan() {
  if (!canRunning) return;
  twai_message_t m;
  int n = 0;
  while (n < 64 && twai_receive(&m, 0) == ESP_OK) {
    n++;
    uint8_t len = m.data_length_code > 8 ? 8 : m.data_length_code;
    if (logOn) {
      canlog::Frame f;
      f.ms = millis();
      f.id = m.identifier | (m.extd ? canlog::ID_EXT : 0) | (m.rtr ? canlog::ID_RTR : 0);
      f.len = m.rtr ? 0 : len;
      memcpy(f.data, m.data, f.len);
      if (!logRing.push(f)) logDrops++;
    }
    if (m.rtr) continue;
    carState.apply(m.identifier, m.extd, m.data, len, printCarEvent);
  }
  if (n) lastActivityMs = lastFrameMs = millis();
}

static void printCar() {
  twai_status_info_t st = {};
  if (canRunning) twai_get_status_info(&st);
  if (canError[0]) Serial.printf("can: last error: %s\n", canError);
  Serial.printf("can: %s, frames=%lu missed=%lu idle=%lums autosleep=%s after %us usb=%s\n",
                canRunning ? "listen-only" : "STOPPED", (unsigned long)carState.frames,
                (unsigned long)st.rx_missed_count, (unsigned long)(millis() - lastActivityMs),
                autoSleep ? "on" : "off", sleepAfterIdleS, HWCDC::isPlugged() ? "host" : "none");
  Serial.printf("can: GPIO%d reads %s\n", (int)PIN_CAN_RX, digitalRead(PIN_CAN_RX) ? "HIGH" : "LOW");
  Serial.printf("car: power=%s security=%s drive=%s\n", car::powerModeName(carState.powerMode),
                car::securityName(carState.security), car::driveModeName(carState.driveMode));
  for (int i = 0; i < car::DOOR_COUNT; i++) {
    const int8_t o = carState.doorOpen[i], u = carState.unlocked[i];
    Serial.printf("car: %-10s %-7s %s\n", car::DOOR_NAMES[i], o < 0 ? "?" : (o ? "OPEN" : "closed"),
                  u < 0 ? "?" : (u ? "unlocked" : "locked"));
  }
}

// Sends queued frames to the phone, as many notifications as the stack takes.
static void serviceLog() {
  int8_t req = logRequest;
  if (req >= 0) {
    logRequest = -1;
    bool on = req == 1 && bleAuthed;
    if (on && !logOn) {
      twai_status_info_t st = {};
      if (canRunning) twai_get_status_info(&st);
      logMissedBase = st.rx_missed_count;
      logRing.clear();
      logDrops = 0;
      logSentMs = 0;
      // 15-30 ms connection interval: room for the bus's ~6 KB/s.
      server->updateConnParams(server->getConnId(), 12, 24, 0, 400);
      Serial.println("log: streaming CAN frames to the phone");
    } else if (!on && logOn) {
      Serial.printf("log: stopped, %lu frame(s) lost\n", (unsigned long)logDrops);
    }
    logOn = on;
  }
  if (!logOn) return;
  if (!bleAuthed) {
    logOn = false;
    return;
  }
  uint32_t now = millis();
  // Wait until a packet's worth is queued (or 40 ms), so each notify is full.
  uint16_t mtu = server->getPeerMTU(server->getConnId());
  size_t room = mtu > 3 ? min((size_t)(mtu - 3), (size_t)244) : 20;
  bool due = logRing.size() >= room / 14 || (!logRing.empty() && now - logRing.at(0).ms >= 40) ||
             now - logSentMs >= 1000;
  if (!due) return;
  twai_status_info_t st = {};
  if (canRunning) twai_get_status_info(&st);
  uint32_t drops = logDrops + (st.rx_missed_count - logMissedBase);
  for (int sent = 0; sent < 6; sent++) {
    uint8_t pkt[244];
    size_t taken;
    size_t n = canlog::pack(logRing, drops > 0xFFFF ? 0xFFFF : drops, now, pkt, room, taken);
    os_mbuf *om = ble_hs_mbuf_from_flat(pkt, n);
    if (!om) break;
    if (ble_gatts_notify_custom(server->getConnId(), logChar->getHandle(), om) != 0) break;  // stack full: retry next loop
    logRing.pop(taken);
    logSentMs = now;
    if (logRing.empty()) break;
  }
}

// ------------------------------------------------------------- deep sleep --
static void enterDeepSleep() {
  // Drop the phone first, so the app sees the board go and stops editing at
  // once instead of writing into the void until iOS times the link out.
  if (bleConnected) {
    Serial.println("sleep: disconnecting phone");
    server->disconnect(server->getConnId());
    for (uint32_t t0 = millis(); bleConnected && millis() - t0 < 300;) delay(10);
  }
  Serial.println("sleep: fading out");
  for (int i = 0; i < 4; i++) {
    fadeFrom[i] = level[i];
    fadeTo[i] = 0.0f;
  }
  fadeStartMs = millis();
  fadeDurMs = 1000;
  fading = true;
  while (fading) {
    serviceFade();
    delay(4);
  }
  canEnd();

  // Bus woke up during the fade? Stay awake.
  pinMode(PIN_CAN_RX, INPUT_PULLUP);
  delay(2);
  uint32_t samples = 0, lows = 0, run = 0, longestRunUs = 0, runStart = 0;
  for (uint32_t t0 = micros(); micros() - t0 < 50000;) {
    bool low = digitalRead(PIN_CAN_RX) == LOW;
    samples++;
    if (low) {
      lows++;
      if (!run++) runStart = micros();
      longestRunUs = max(longestRunUs, micros() - runStart);
    } else {
      run = 0;
    }
  }
  Serial.printf("sleep: GPIO%d over 50 ms: %lu/%lu samples low, longest low %lu us\n", (int)PIN_CAN_RX,
                (unsigned long)lows, (unsigned long)samples, (unsigned long)longestRunUs);
  bool stuckLow = longestRunUs >= CAN_STUCK_LOW_US;
  bool busActive = lows > 0 && !stuckLow;
  if (busActive) {
    Serial.println("sleep: cancelled, CAN bus active");
    canRunning = canBegin();
    shownIdx = SHOWN_FORCE;  // fade back to whatever the routines say
    lastActivityMs = millis();
    return;
  }

  // Hold the MOSFET gates low and the status LED off through deep sleep.
  for (int i = 0; i < 4; i++) {
    ledcDetach(CH_PINS[i]);
    pinMode(CH_PINS[i], OUTPUT);
    digitalWrite(CH_PINS[i], LOW);
    gpio_hold_en((gpio_num_t)CH_PINS[i]);
  }
  digitalWrite(PIN_STATUS_LED, HIGH);
  gpio_hold_en((gpio_num_t)PIN_STATUS_LED);
  gpio_deep_sleep_hold_en();

  gpio_pullup_en(PIN_CAN_RX);
  gpio_pulldown_dis(PIN_CAN_RX);
  if (stuckLow) {
    // A wake-on-low would fire at once and loop; retry on a timer instead.
    esp_sleep_enable_timer_wakeup(STUCK_RETRY_SLEEP_US);
    Serial.printf("WARNING: GPIO%d is stuck LOW (check the transceiver's power and RXD wiring); "
                  "sleeping with a 60 s timer wake instead of CAN wake\n",
                  (int)PIN_CAN_RX);
  } else {
    esp_deep_sleep_enable_gpio_wakeup(1ULL << PIN_CAN_RX, ESP_GPIO_WAKEUP_GPIO_LOW);
    Serial.printf("sleep: deep sleep, wake when GPIO%d goes low\n", (int)PIN_CAN_RX);
  }
  Serial.flush();
  delay(20);
  esp_deep_sleep_start();
}

static void serviceSleep() {
  if (bleActivity) {
    bleActivity = false;
    lastActivityMs = millis();
  }
  if (otaActive) {  // never sleep in the middle of an update
    lastActivityMs = millis();
    return;
  }
  // A computer on USB keeps it awake, so flashing and the console keep working.
  if (!autoSleep || HWCDC::isPlugged()) {
    lastActivityMs = millis();
    return;
  }
  if (millis() - lastActivityMs > (uint32_t)sleepAfterIdleS * 1000) enterDeepSleep();
}

// ---------------------------------------------------------- serial console --
static void channelTest() {
  Serial.println("test: each channel at 100% for 1 s (R, G, B, W)");
  for (int ch = 0; ch < 4; ch++) {
    for (int i = 0; i < 4; i++) ledcWrite(CH_PINS[i], i == ch ? PWM_MAX : 0);
    Serial.printf("  %c (GPIO%u)\n", CH_NAMES[ch], CH_PINS[ch]);
    delay(1000);
  }
  for (int i = 0; i < 4; i++) lastDuty[i] = -1;  // force a rewrite
  writeOutputs();
  Serial.println("test: done");
}

// "sim" sets car state by hand for bench tests (real CAN frames overwrite it).
static bool simCommand(const char *line) {
  char what[16], val[16];
  if (sscanf(line, "sim %15s %15s", what, val) != 2) return false;
  static const char *doors[] = {"driver", "passenger", "rl", "rr"};
  for (int i = 0; i < car::DOOR_COUNT; i++) {
    if (strcmp(what, doors[i])) continue;
    if (!strcmp(val, "open")) carState.doorOpen[i] = 1;
    else if (!strcmp(val, "closed")) carState.doorOpen[i] = 0;
    else if (!strcmp(val, "locked")) carState.unlocked[i] = 0;
    else if (!strcmp(val, "unlocked")) carState.unlocked[i] = 1;
    else return false;
    return true;
  }
  if (!strcmp(what, "power")) {
    if (!strcmp(val, "off")) carState.powerMode = 0x00;
    else if (!strcmp(val, "acc")) carState.powerMode = 0x07;
    else if (!strcmp(val, "on")) carState.powerMode = 0x08;
    else if (!strcmp(val, "run")) carState.powerMode = 0x09;
    else return false;
    return true;
  }
  if (!strcmp(what, "alarm")) {
    if (!strcmp(val, "armed")) carState.security = 0x40;
    else if (!strcmp(val, "disarmed")) carState.security = 0x00;
    else return false;
    return true;
  }
  if (!strcmp(what, "drive")) {
    if (!strcmp(val, "normal")) carState.driveMode = car::DRIVE_NORMAL;
    else if (!strcmp(val, "sport")) carState.driveMode = car::DRIVE_SPORT;
    else if (!strcmp(val, "individual")) carState.driveMode = car::DRIVE_INDIVIDUAL;
    else return false;
    return true;
  }
  return false;
}

static void handleCommand(char *line) {
  lastActivityMs = millis();
  if (!strcmp(line, "?") || !strcmp(line, "status")) {
    printRoutines();
    printCar();
  } else if (!strcmp(line, "help")) {
    Serial.println("commands: ?  routines  mode auto|off  sim <driver|passenger|rl|rr> <open|closed|locked|unlocked>");
    Serial.println("          sim power <off|acc|on|run>  sim alarm <armed|disarmed>  sim drive <normal|sport|individual>");
    Serial.println("          can  test  info  sleep  autosleep on|off  unpair");
  } else if (!strcmp(line, "routines")) {
    printRoutines();
  } else if (!strcmp(line, "mode auto") || !strcmp(line, "mode off")) {
    setMode(!strcmp(line, "mode auto") ? MODE_AUTO : MODE_OFF);
    printRoutines();
  } else if (!strncmp(line, "sim ", 4)) {
    if (simCommand(line)) printCar();
    else Serial.println("? usage: sim <driver|passenger|rl|rr> <open|closed|locked|unlocked> | sim power <off|acc|on|run> | sim alarm <armed|disarmed> | sim drive <normal|sport|individual>");
  } else if (!strcmp(line, "can")) {
    printCar();
  } else if (!strcmp(line, "sleep")) {
    Serial.println("sleep: forced; ground GPIO4 or press RESET to wake (USB will disconnect)");
    enterDeepSleep();
  } else if (!strcmp(line, "autosleep on") || !strcmp(line, "autosleep off")) {
    autoSleep = !strcmp(line, "autosleep on");
    Serial.printf("autosleep %s (not saved; on again after reset)\n", autoSleep ? "on" : "off");
  } else if (!strcmp(line, "unpair")) {
    bonds::clear();
    pairFails = 0;
    Serial.println("ble: all paired phones forgotten; forget oliverkl in the phone's Bluetooth settings too");
    if (bleConnected) kickPeer = true;
  } else if (!strcmp(line, "info")) {
    Serial.printf("%s %s, pins R%u G%u B%u W%u, PWM %luHz/%ubit, CAN RX GPIO%d 125k listen-only\n", FW_NAME,
                  FW_VERSION, CH_PINS[0], CH_PINS[1], CH_PINS[2], CH_PINS[3], (unsigned long)PWM_FREQ_HZ, PWM_BITS,
                  (int)PIN_CAN_RX);
    Serial.printf("ble: %d paired phone(s), %u wrong PIN(s) since boot%s\n", bonds::phones(), pairFails,
                  pairFails >= PAIR_FAIL_LIMIT ? ", new phones locked out until the next wake" : "");
  } else if (!strcmp(line, "test")) {
    channelTest();
  } else {
    Serial.printf("? unknown: '%s' (type help)\n", line);
  }
}

static void serviceSerial() {
  static char line[48];
  static size_t n = 0;
  while (Serial.available()) {
    char ch = Serial.read();
    if (ch == '\r' || ch == '\n') {
      if (n) {
        line[n] = 0;
        handleCommand(line);
        n = 0;
      }
    } else if (n < sizeof(line) - 1) {
      line[n++] = ch;
    }
  }
}

// ------------------------------------------------------------- status LED --
static void serviceStatusLed() {
  // Connected: off (no glare at night). Advertising: short blip every 2 s.
  bool lit = !bleConnected && (millis() % 2000) < 40;
  digitalWrite(PIN_STATUS_LED, lit ? LOW : HIGH);
}

// ------------------------------------------------------------------- main --
void setup() {
  // Outputs first, so the strip is dark as early as possible.
  for (int i = 0; i < 4; i++) {
    level[i] = 0.0f;
    if (!ledcAttach(CH_PINS[i], PWM_FREQ_HZ, PWM_BITS)) {
      lastDuty[i] = -2;  // reported once the serial port is up
    } else {
      ledcWrite(CH_PINS[i], 0);
      lastDuty[i] = 0;
    }
  }
  pinMode(PIN_STATUS_LED, OUTPUT);
  digitalWrite(PIN_STATUS_LED, HIGH);
  // Release the pin holds set before deep sleep (now that the pins are driven low).
  for (int i = 0; i < 4; i++) gpio_hold_dis((gpio_num_t)CH_PINS[i]);
  gpio_hold_dis((gpio_num_t)PIN_STATUS_LED);
  gpio_deep_sleep_hold_dis();
  esp_sleep_wakeup_cause_t cause = esp_sleep_get_wakeup_cause();

  Serial.begin(115200);
  delay(200);
  Serial.printf("\n%s %s\n", FW_NAME, FW_VERSION);
  for (int i = 0; i < 4; i++) {
    if (lastDuty[i] == -2) Serial.printf("ERROR: PWM attach failed on GPIO%u\n", CH_PINS[i]);
  }
  Serial.printf("wake: %s\n", cause == ESP_SLEEP_WAKEUP_GPIO    ? "CAN bus activity on GPIO4"
                               : cause == ESP_SLEEP_WAKEUP_TIMER ? "60 s retry timer (GPIO4 was stuck low)"
                                                                 : "power-on or reset");
  {
    esp_ota_img_states_t st;
    if (esp_ota_get_state_partition(esp_ota_get_running_partition(), &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY)
      Serial.println("ota: new firmware on trial; it is kept once a paired phone connects, "
                     "and rolled back if the board restarts first");
  }
  canRunning = canBegin();
  lastActivityMs = millis();

  prefs.begin("carlights", false);
  sleepAfterIdleS = clampSleep(prefs.getUShort("sleep", SLEEP_DEFAULT_S));
  loadScenes();
  setupBle();
  checkGattLayout();
}

void loop() {
  serviceBle();
  serviceCan();
  serviceSerial();
  if (!testRunning) serviceRoutines();
  serviceFade();
  serviceStatus();
  serviceLog();
  serviceStatusLed();
  serviceSleep();
  if (otaFinish) {
    otaFinish = false;
    if (Update.end()) {  // checks the MD5 and the image, then sets the boot slot
      Serial.println("ota: image verified, restarting into it");
      otaReply({0x83, 0});
      otaRestart = true;
    } else {
      Serial.printf("ota: rejected (%s)\n", Update.errorString());
      otaReply({0x83, 4});
    }
  }
  OtaReply r;
  while (otaReplies && xQueueReceive(otaReplies, &r, 0) == pdTRUE) {
    otaChar->setValue(r.b, r.len);
    if (bleAuthed) otaChar->notify();
  }
  if (otaRestart) {
    delay(300);  // let the reply reach the phone
    ESP.restart();
  }
  if (markValid) {
    markValid = false;
    if (gattChangedPending) {  // see checkGattLayout
      gattChangedPending = false;
      // Sent straight to this phone: it may have subscribed only under the
      // older firmware, which didn't remember that.
      uint8_t range[4] = {0x01, 0x00, 0xFF, 0xFF};  // every handle
      uint16_t h = bonds::serviceChangedHandle();
      os_mbuf *om = h ? ble_hs_mbuf_from_flat(range, sizeof(range)) : nullptr;
      if (om && ble_gatts_indicate_custom(server->getConnId(), h, om) == 0)  // takes om either way
        Serial.println("ble: told the phone the characteristics changed");
    }
    esp_ota_img_states_t st;
    if (esp_ota_get_state_partition(esp_ota_get_running_partition(), &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY) {
      esp_ota_mark_app_valid_cancel_rollback();
      Serial.println("ota: paired phone connected, new firmware kept");
    }
  }
  if (kickPeer) {
    kickPeer = false;
    delay(100);  // let a pending write response go out first
    if (bleConnected) server->disconnect(server->getConnId());
  }
  if (needAdvertise) {
    needAdvertise = false;
    delay(100);
    BLEDevice::startAdvertising();
  }
  delay(4);
}
