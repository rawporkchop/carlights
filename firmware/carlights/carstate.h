// Decoder for the 2026 Honda Civic Si body CAN (B-CAN): 125 kbit/s, 29-bit IDs.
// Signal map from docs/civic_si_2026_bcan.md in the canable2-fw repo (parked car
// only), and the same logic as tools/BCANMonitor/CarState.swift there.
//
// Plain C++ with no Arduino or ESP-IDF dependencies, so firmware/test/ can
// replay captured CSV logs through it on the Mac.
#pragma once
#include <stdint.h>
#include <stdio.h>

namespace car {

enum : uint32_t {
  ID_POWER_MODE = 0x0EF88318,   // byte3: 00 OFF, 07 ACC, 08 ON, 0A cranking, 09 running
  ID_DOORS_LEFT = 0x12F83018,   // byte0: 0x80 driver, 0x20 rear-left open
  ID_DOORS_RIGHT = 0x12F84018,  // byte0: 0x40 passenger, 0x10 rear-right open
  ID_LOCK_DRIVER = 0x12F83130,  // byte0: 0x04 locked, 0x08 unlocked
  ID_LOCK_PASS = 0x12F83230,    // byte0: 0x00 locked, 0x08 unlocked
  ID_LOCK_RL = 0x12F84118,      // byte0: 0x00 locked, 0x80 unlocked
  ID_LOCK_RR = 0x12F84218,      // byte0: 0x00 locked, 0x80 unlocked
  ID_SECURITY = 0x12F81018,     // byte1: 00 disarmed, 80 arming, 40 armed
  ID_FOB = 0x0EF81218,          // byte0: 04 unlock driver, 02 unlock all, 01 lock
  ID_DRIVE_MODE = 0x0EF99550,   // byte0 high nibble: 0 Normal, 2 Sport, F Individual (every 100 ms)
};

// Drive mode, decoded from ID_DRIVE_MODE (found with the app's CAN log:
// byte0 was 02 / 22 / F2; byte3 bit1 pulses for ~200 ms at each change).
enum DriveMode : int8_t { DRIVE_UNKNOWN = -1, DRIVE_NORMAL = 0, DRIVE_SPORT = 1, DRIVE_INDIVIDUAL = 2, DRIVE_OTHER = 3 };

static inline DriveMode driveModeFrom(uint8_t b0) {
  switch (b0 >> 4) {
    case 0x0: return DRIVE_NORMAL;
    case 0x2: return DRIVE_SPORT;
    case 0xF: return DRIVE_INDIVIDUAL;
    default: return DRIVE_OTHER;
  }
}

static inline const char *driveModeName(int v) {
  switch (v) {
    case DRIVE_NORMAL: return "normal";
    case DRIVE_SPORT: return "sport";
    case DRIVE_INDIVIDUAL: return "individual";
    case DRIVE_UNKNOWN: return "unknown";
    default: return "other";
  }
}

enum Door : uint8_t { DRIVER, PASSENGER, REAR_LEFT, REAR_RIGHT, DOOR_COUNT };
static const char *const DOOR_NAMES[DOOR_COUNT] = {"driver", "passenger", "rear-left", "rear-right"};

static inline const char *powerModeName(int v) {
  switch (v) {
    case 0x00: return "OFF";
    case 0x07: return "ACC";
    case 0x08: return "ON";
    case 0x0A: return "CRANKING";
    case 0x09: return "RUNNING";
    case -1: return "unknown";
    default: return "other";
  }
}

static inline const char *securityName(int v) {
  switch (v) {
    case 0x00: return "disarmed";
    case 0x80: return "arming";
    case 0x40: return "armed";
    case -1: return "unknown";
    default: return "other";
  }
}

static inline const char *fobName(int v) {
  switch (v) {
    case 0x04: return "unlock (driver)";
    case 0x02: return "unlock (all)";
    case 0x01: return "lock";
    default: return "other";
  }
}

typedef void (*EventFn)(const char *text);

struct State {
  int powerMode = -1;                              // raw byte3, -1 = not seen
  int8_t doorOpen[DOOR_COUNT] = {-1, -1, -1, -1};  // -1 unknown, 0 closed, 1 open
  int8_t unlocked[DOOR_COUNT] = {-1, -1, -1, -1};  // -1 unknown, 0 locked, 1 unlocked
  int security = -1;
  int lastFob = -1;
  int driveMode = DRIVE_UNKNOWN;
  int driveModeRaw = -1;  // byte0 as received
  uint32_t frames = 0;

  bool accessoryOn() const { return powerMode == 0x07 || powerMode == 0x08 || powerMode == 0x09; }
  bool ignitionOn() const { return powerMode == 0x08 || powerMode == 0x0A || powerMode == 0x09; }
  bool anyDoorOpen() const {
    for (int i = 0; i < DOOR_COUNT; i++)
      if (doorOpen[i] == 1) return true;
    return false;
  }

  // Apply one received frame; calls ev() for every decoded change.
  void apply(uint32_t id, bool extended, const uint8_t *d, uint8_t len, EventFn ev) {
    frames++;
    if (!extended) return;
    char buf[64];
    switch (id) {
      case ID_POWER_MODE:
        if (len > 3 && d[3] != powerMode) {
          powerMode = d[3];
          snprintf(buf, sizeof(buf), "power mode -> %s (0x%02X)", powerModeName(powerMode), powerMode);
          ev(buf);
        }
        break;
      case ID_DOORS_LEFT:
        if (len > 0) {
          setDoor(DRIVER, d[0] & 0x80, ev);
          setDoor(REAR_LEFT, d[0] & 0x20, ev);
        }
        break;
      case ID_DOORS_RIGHT:
        if (len > 0) {
          setDoor(PASSENGER, d[0] & 0x40, ev);
          setDoor(REAR_RIGHT, d[0] & 0x10, ev);
        }
        break;
      case ID_LOCK_DRIVER: if (len > 0) setLock(DRIVER, d[0] & 0x08, ev); break;
      case ID_LOCK_PASS: if (len > 0) setLock(PASSENGER, d[0] & 0x08, ev); break;
      case ID_LOCK_RL: if (len > 0) setLock(REAR_LEFT, d[0] & 0x80, ev); break;
      case ID_LOCK_RR: if (len > 0) setLock(REAR_RIGHT, d[0] & 0x80, ev); break;
      case ID_SECURITY:
        if (len > 1 && d[1] != security) {
          security = d[1];
          snprintf(buf, sizeof(buf), "security -> %s", securityName(security));
          ev(buf);
        }
        break;
      case ID_FOB:
        if (len > 0) {
          lastFob = d[0];
          snprintf(buf, sizeof(buf), "fob: %s (0x%02X)", fobName(d[0]), d[0]);
          ev(buf);
        }
        break;
      case ID_DRIVE_MODE:
        if (len > 0 && d[0] != driveModeRaw) {
          driveModeRaw = d[0];
          driveMode = driveModeFrom(d[0]);
          snprintf(buf, sizeof(buf), "drive mode -> %s (0x%02X)", driveModeName(driveMode), d[0]);
          ev(buf);
        }
        break;
      default:
        break;
    }
  }

 private:
  void setDoor(Door door, bool open, EventFn ev) {
    int8_t v = open ? 1 : 0;
    if (doorOpen[door] == v) return;
    bool report = doorOpen[door] != -1 || open;  // don't announce "closed" on first sight
    doorOpen[door] = v;
    if (report) {
      char buf[48];
      snprintf(buf, sizeof(buf), "%s door %s", DOOR_NAMES[door], open ? "opened" : "closed");
      ev(buf);
    }
  }

  void setLock(Door door, bool isUnlocked, EventFn ev) {
    int8_t v = isUnlocked ? 1 : 0;
    if (unlocked[door] == v) return;
    unlocked[door] = v;
    char buf[48];
    snprintf(buf, sizeof(buf), "%s door %s", DOOR_NAMES[door], isUnlocked ? "unlocked" : "locked");
    ev(buf);
  }
};

}  // namespace car
