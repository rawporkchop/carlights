// CarLights: RGBW LED strip controller for the ESP32-C3 SuperMini, driven over
// Bluetooth LE.
//
// Hardware: one low-side logic-level N-MOSFET per channel (GPIO high = channel
// on), common-anode 12 V RGBW strip.
//   R = GPIO6, G = GPIO7, B = GPIO10, W = GPIO20
//
// BLE protocol (see README.md): one service with two characteristics.
//   state (read / write / write-without-response / notify), 8 bytes:
//     [0] flags: bit0 = on; other bits must be 0
//     [1] red    [2] green    [3] blue    [4] white     (0-255)
//     [5] brightness (0-255, scales all four channels)
//     [6..7] fade time in ms, little-endian (optional: a 6-byte write keeps the
//            current fade time)
//   info (read): UTF-8 string with the firmware name, version and pin map.
//
// USB serial (115200, type "help") offers the same controls for bench tests.

#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <Preferences.h>
#include <math.h>

#define FW_NAME    "CarLights"
#define FW_VERSION "0.1.0"

// ---------------------------------------------------------------- hardware --
static const uint8_t CH_PINS[4] = {6, 7, 10, 20};  // R, G, B, W
static const char CH_NAMES[4] = {'R', 'G', 'B', 'W'};
static const uint8_t PIN_STATUS_LED = 8;  // onboard LED, lit when LOW
static const uint32_t PWM_FREQ_HZ = 2000;
static const uint8_t PWM_BITS = 13;
static const uint32_t PWM_MAX = (1u << PWM_BITS) - 1;
static const float GAMMA = 2.2f;

// -------------------------------------------------------------------- BLE --
#define SERVICE_UUID "384fe3c3-6530-4631-9b6e-e4c9c087b2f2"
#define STATE_UUID   "69d3fffc-838f-48be-86bc-c4f57791c058"
#define INFO_UUID    "db9d36d9-f57d-43c0-b5bd-8bffecb8ecc5"

// ------------------------------------------------------------------ state --
struct LightState {
  bool on;
  uint8_t rgbw[4];
  uint8_t brightness;
  uint16_t fadeMs;
};

static const LightState DEFAULT_STATE = {true, {255, 120, 40, 0}, 128, 300};
static const size_t WIRE_LEN = 8;
static const uint32_t SAVE_DELAY_MS = 3000;  // limit flash writes while dragging

enum class Source { Boot, Ble, Serial };

static LightState target = DEFAULT_STATE;
static float level[4];        // current perceptual level per channel, 0..1
static float fadeFrom[4], fadeTo[4];
static uint32_t fadeStartMs, fadeDurMs;
static bool fading = false;
static int32_t lastDuty[4] = {-1, -1, -1, -1};

static bool saveDirty = false;
static uint32_t lastChangeMs = 0;
static Preferences prefs;

static BLEServer *server;
static BLECharacteristic *stateChar;
static volatile bool bleConnected = false;
static volatile bool needAdvertise = false;

// The BLE host task fills this in; loop() applies it.
static portMUX_TYPE pendingMux = portMUX_INITIALIZER_UNLOCKED;
static uint8_t pendingBuf[WIRE_LEN];
static size_t pendingLen = 0;
static bool pendingValid = false;

static void encode(const LightState &s, uint8_t out[WIRE_LEN]) {
  out[0] = s.on ? 0x01 : 0x00;
  for (int i = 0; i < 4; i++) out[1 + i] = s.rgbw[i];
  out[5] = s.brightness;
  out[6] = s.fadeMs & 0xFF;
  out[7] = s.fadeMs >> 8;
}

static bool decode(const uint8_t *in, size_t len, const LightState &prev, LightState &out) {
  if (len != 6 && len != WIRE_LEN) return false;
  if (in[0] & ~0x01) return false;
  out = prev;
  out.on = in[0] & 0x01;
  for (int i = 0; i < 4; i++) out.rgbw[i] = in[1 + i];
  out.brightness = in[5];
  if (len == WIRE_LEN) out.fadeMs = in[6] | (in[7] << 8);
  return true;
}

static float targetLevel(const LightState &s, int ch) {
  if (!s.on) return 0.0f;
  return (s.rgbw[ch] / 255.0f) * (s.brightness / 255.0f);
}

static void writeOutputs() {
  for (int i = 0; i < 4; i++) {
    int32_t duty = lroundf(powf(level[i], GAMMA) * PWM_MAX);
    if (duty != lastDuty[i]) {
      ledcWrite(CH_PINS[i], duty);
      lastDuty[i] = duty;
    }
  }
}

static void publishState(bool notify) {
  if (!stateChar) return;
  uint8_t buf[WIRE_LEN];
  encode(target, buf);
  stateChar->setValue(buf, WIRE_LEN);
  if (notify && bleConnected) stateChar->notify();
}

static void applyState(const LightState &s, Source src, uint16_t fadeOverrideMs = 0xFFFF) {
  target = s;
  for (int i = 0; i < 4; i++) {
    fadeFrom[i] = level[i];
    fadeTo[i] = targetLevel(s, i);
  }
  fadeStartMs = millis();
  fadeDurMs = (fadeOverrideMs != 0xFFFF) ? fadeOverrideMs : s.fadeMs;
  fading = true;
  if (src != Source::Boot) {
    saveDirty = true;
    lastChangeMs = millis();
  }
  // The phone already knows what it wrote; tell it about other changes.
  publishState(src == Source::Serial);
}

static void serviceFade() {
  if (!fading) return;
  uint32_t elapsed = millis() - fadeStartMs;
  float k = (fadeDurMs == 0) ? 1.0f : fminf(1.0f, elapsed / (float)fadeDurMs);
  for (int i = 0; i < 4; i++) level[i] = fadeFrom[i] + (fadeTo[i] - fadeFrom[i]) * k;
  writeOutputs();
  if (k >= 1.0f) fading = false;
}

static void serviceSave() {
  if (!saveDirty || millis() - lastChangeMs < SAVE_DELAY_MS) return;
  uint8_t buf[WIRE_LEN];
  encode(target, buf);
  prefs.putBytes("state", buf, WIRE_LEN);
  saveDirty = false;
}

static LightState loadState() {
  uint8_t buf[WIRE_LEN];
  LightState s;
  if (prefs.getBytesLength("state") == WIRE_LEN && prefs.getBytes("state", buf, WIRE_LEN) == WIRE_LEN &&
      decode(buf, WIRE_LEN, DEFAULT_STATE, s)) {
    return s;
  }
  return DEFAULT_STATE;
}

static void printState(const LightState &s) {
  Serial.printf("on=%d R=%u G=%u B=%u W=%u bri=%u fade=%ums ble=%s\n", s.on, s.rgbw[0], s.rgbw[1], s.rgbw[2],
                s.rgbw[3], s.brightness, s.fadeMs, bleConnected ? "connected" : "advertising");
}

// ------------------------------------------------------------ BLE handlers --
class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *) override { bleConnected = true; }
  void onDisconnect(BLEServer *) override {
    bleConnected = false;
    needAdvertise = true;
  }
};

class StateCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    portENTER_CRITICAL(&pendingMux);
    pendingLen = v.length() <= WIRE_LEN ? v.length() : WIRE_LEN + 1;  // too long = invalid
    memcpy(pendingBuf, v.c_str(), min((size_t)v.length(), WIRE_LEN));
    pendingValid = true;
    portEXIT_CRITICAL(&pendingMux);
  }
};

static void servicePendingWrite() {
  uint8_t buf[WIRE_LEN];
  size_t len;
  portENTER_CRITICAL(&pendingMux);
  bool have = pendingValid;
  len = pendingLen;
  memcpy(buf, pendingBuf, WIRE_LEN);
  pendingValid = false;
  portEXIT_CRITICAL(&pendingMux);
  if (!have) return;

  LightState s;
  if (decode(buf, len, target, s)) {
    applyState(s, Source::Ble);
  } else {
    Serial.printf("ble: ignored bad write (%u bytes)\n", (unsigned)len);
    publishState(true);  // put the real state back on the characteristic
  }
}

static void setupBle() {
  BLEDevice::init(FW_NAME);
  server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService *svc = server->createService(SERVICE_UUID);
  stateChar = svc->createCharacteristic(STATE_UUID, BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_WRITE |
                                                        BLECharacteristic::PROPERTY_WRITE_NR |
                                                        BLECharacteristic::PROPERTY_NOTIFY);
  stateChar->setCallbacks(new StateCallbacks());
  publishState(false);

  BLECharacteristic *info = svc->createCharacteristic(INFO_UUID, BLECharacteristic::PROPERTY_READ);
  char infoStr[96];
  snprintf(infoStr, sizeof(infoStr), "%s %s; R=GPIO%u G=GPIO%u B=GPIO%u W=GPIO%u; PWM %luHz %ubit", FW_NAME,
           FW_VERSION, CH_PINS[0], CH_PINS[1], CH_PINS[2], CH_PINS[3], (unsigned long)PWM_FREQ_HZ, PWM_BITS);
  info->setValue(String(infoStr));

  svc->start();
  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(true);  // the name goes in the scan response
  BLEDevice::startAdvertising();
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

static void handleCommand(char *line) {
  LightState s = target;
  unsigned a, b, c, d;
  if (!strcmp(line, "?") || !strcmp(line, "status")) {
    printState(target);
    return;
  } else if (!strcmp(line, "help")) {
    Serial.println("commands: ?  on  off  c R G B W  b BRI  f MS  test  info");
    return;
  } else if (!strcmp(line, "info")) {
    Serial.printf("%s %s, pins R%u G%u B%u W%u, PWM %luHz/%ubit\n", FW_NAME, FW_VERSION, CH_PINS[0], CH_PINS[1],
                  CH_PINS[2], CH_PINS[3], (unsigned long)PWM_FREQ_HZ, PWM_BITS);
    return;
  } else if (!strcmp(line, "test")) {
    channelTest();
    return;
  } else if (!strcmp(line, "on")) {
    s.on = true;
  } else if (!strcmp(line, "off")) {
    s.on = false;
  } else if (sscanf(line, "c %u %u %u %u", &a, &b, &c, &d) == 4 && a < 256 && b < 256 && c < 256 && d < 256) {
    s.rgbw[0] = a; s.rgbw[1] = b; s.rgbw[2] = c; s.rgbw[3] = d;
  } else if (sscanf(line, "b %u", &a) == 1 && a < 256) {
    s.brightness = a;
  } else if (sscanf(line, "f %u", &a) == 1 && a < 65536) {
    s.fadeMs = a;
  } else {
    Serial.printf("? unknown or out of range: '%s' (type help)\n", line);
    return;
  }
  applyState(s, Source::Serial);
  printState(target);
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
      // Reported once the serial port is up.
      lastDuty[i] = -2;
    } else {
      ledcWrite(CH_PINS[i], 0);
      lastDuty[i] = 0;
    }
  }
  pinMode(PIN_STATUS_LED, OUTPUT);
  digitalWrite(PIN_STATUS_LED, HIGH);

  Serial.begin(115200);
  delay(200);
  Serial.printf("\n%s %s\n", FW_NAME, FW_VERSION);
  for (int i = 0; i < 4; i++) {
    if (lastDuty[i] == -2) Serial.printf("ERROR: PWM attach failed on GPIO%u\n", CH_PINS[i]);
  }

  prefs.begin("carlights", false);
  LightState s = loadState();

  setupBle();
  applyState(s, Source::Boot, 800);  // soft power-on fade to the saved state
  printState(target);
}

void loop() {
  servicePendingWrite();
  serviceSerial();
  serviceFade();
  serviceSave();
  serviceStatusLed();
  if (needAdvertise) {
    needAdvertise = false;
    delay(100);
    BLEDevice::startAdvertising();
  }
  delay(4);
}
