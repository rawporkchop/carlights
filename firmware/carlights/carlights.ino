// CarLights: RGBW LED strip controller for the ESP32-C3 SuperMini, driven over
// Bluetooth LE.
//
// Hardware: one low-side logic-level N-MOSFET per channel (GPIO high = channel
// on), common-anode 12 V RGBW strip.
//   R = GPIO10, G = GPIO7, B = GPIO20, W = GPIO6
//
// Car CAN (B-CAN, 125 kbit/s) is received, never transmitted:
//   transceiver RXD -> GPIO4 (CAN receive and deep-sleep wake)
//   transceiver TXD -> tied to 3.3 V, not connected to the ESP32
// The board deep-sleeps once the bus has been idle for 10 s, and the first
// frame after the car wakes its bus (unlock, door, ACC) pulls GPIO4 low and
// wakes it again. It never sleeps while a computer is on its USB port.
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
#include <driver/gpio.h>
#include <driver/twai.h>
#include <esp_sleep.h>
#include <math.h>

#include "carstate.h"

#define FW_NAME    "CarLights"
#define FW_VERSION "0.2.0"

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
static const uint32_t SLEEP_AFTER_IDLE_MS = 10000;
// CAN bit stuffing limits a dominant (low) run to ~17 bits (136 us at 125k),
// so RXD low for longer than this is a wiring fault, not traffic.
static const uint32_t CAN_STUCK_LOW_US = 2000;
static const uint64_t STUCK_RETRY_SLEEP_US = 60ULL * 1000000ULL;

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
static volatile bool bleActivity = false;

static car::State carState;
static bool canRunning = false;
static char canError[64] = "";
static bool autoSleep = true;
static uint32_t lastActivityMs = 0;  // last CAN frame, BLE write or serial command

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

static void saveNow() {
  if (!saveDirty) return;
  uint8_t buf[WIRE_LEN];
  encode(target, buf);
  prefs.putBytes("state", buf, WIRE_LEN);
  saveDirty = false;
}

static void serviceSave() {
  if (saveDirty && millis() - lastChangeMs >= SAVE_DELAY_MS) saveNow();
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
    bleActivity = true;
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
    if (m.rtr) continue;
    uint8_t len = m.data_length_code > 8 ? 8 : m.data_length_code;
    carState.apply(m.identifier, m.extd, m.data, len, printCarEvent);
  }
  if (n) lastActivityMs = millis();
}

static void printCar() {
  twai_status_info_t st = {};
  if (canRunning) twai_get_status_info(&st);
  if (canError[0]) Serial.printf("can: last error: %s\n", canError);
  Serial.printf("can: %s, frames=%lu missed=%lu idle=%lums autosleep=%s usb=%s\n",
                canRunning ? "listen-only" : "STOPPED", (unsigned long)carState.frames,
                (unsigned long)st.rx_missed_count, (unsigned long)(millis() - lastActivityMs),
                autoSleep ? "on" : "off", HWCDC::isPlugged() ? "host" : "none");
  Serial.printf("can: GPIO%d reads %s\n", (int)PIN_CAN_RX, digitalRead(PIN_CAN_RX) ? "HIGH" : "LOW");
  Serial.printf("car: power=%s security=%s\n", car::powerModeName(carState.powerMode),
                car::securityName(carState.security));
  for (int i = 0; i < car::DOOR_COUNT; i++) {
    const int8_t o = carState.doorOpen[i], u = carState.unlocked[i];
    Serial.printf("car: %-10s %-7s %s\n", car::DOOR_NAMES[i], o < 0 ? "?" : (o ? "OPEN" : "closed"),
                  u < 0 ? "?" : (u ? "unlocked" : "locked"));
  }
}

// ------------------------------------------------------------- deep sleep --
static void enterDeepSleep() {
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
  saveNow();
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
    applyState(target, Source::Boot, 500);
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
  // A computer on USB keeps it awake, so flashing and the console keep working.
  if (!autoSleep || HWCDC::isPlugged()) {
    lastActivityMs = millis();
    return;
  }
  if (millis() - lastActivityMs > SLEEP_AFTER_IDLE_MS) enterDeepSleep();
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
  lastActivityMs = millis();
  if (!strcmp(line, "?") || !strcmp(line, "status")) {
    printState(target);
    printCar();
    return;
  } else if (!strcmp(line, "help")) {
    Serial.println("commands: ?  on  off  c R G B W  b BRI  f MS  test  info  can  sleep  autosleep on|off");
    return;
  } else if (!strcmp(line, "can")) {
    printCar();
    return;
  } else if (!strcmp(line, "sleep")) {
    Serial.println("sleep: forced; ground GPIO4 or press RESET to wake (USB will disconnect)");
    enterDeepSleep();
    return;
  } else if (!strcmp(line, "autosleep on") || !strcmp(line, "autosleep off")) {
    autoSleep = !strcmp(line, "autosleep on");
    Serial.printf("autosleep %s (not saved; on again after reset)\n", autoSleep ? "on" : "off");
    return;
  } else if (!strcmp(line, "info")) {
    Serial.printf("%s %s, pins R%u G%u B%u W%u, PWM %luHz/%ubit, CAN RX GPIO%d 125k listen-only\n", FW_NAME,
                  FW_VERSION, CH_PINS[0], CH_PINS[1], CH_PINS[2], CH_PINS[3], (unsigned long)PWM_FREQ_HZ, PWM_BITS,
                  (int)PIN_CAN_RX);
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
  canRunning = canBegin();
  lastActivityMs = millis();

  prefs.begin("carlights", false);
  LightState s = loadState();

  setupBle();
  applyState(s, Source::Boot, 800);  // soft power-on fade to the saved state
  printState(target);
}

void loop() {
  servicePendingWrite();
  serviceCan();
  serviceSerial();
  serviceFade();
  serviceSave();
  serviceStatusLed();
  serviceSleep();
  if (needAdvertise) {
    needAdvertise = false;
    delay(100);
    BLEDevice::startAdvertising();
  }
  delay(4);
}
