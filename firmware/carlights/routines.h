// Routine stack: an ordered list of "while <condition>, show <look>" rules.
// The first (top-most) active routine wins; everything below it is skipped.
//
// Each routine has an in-delay (the condition must hold this long before the
// routine activates) and an out-delay (it stays active this long after the
// condition stops holding). The timers of every routine are ticked each loop so
// a lower routine is ready the moment a higher one lets go; the selection
// itself stops at the first active routine.
//
// The phone app does all the authoring (colour wheel -> RGBW bytes, seconds ->
// ms); this file only evaluates them. Scenes (one stack each) and their
// transfer are in scenes.h.
//
// Plain C++ (no Arduino), so firmware/test/ can exercise it on the Mac.
#pragma once
#include <stdint.h>
#include <string.h>

#include "carstate.h"

namespace routines {

// What a routine watches.
enum Source : uint8_t {
  SRC_ALWAYS = 0,
  SRC_ANY_DOOR = 1,
  SRC_DRIVER_DOOR = 2,
  SRC_PASSENGER_DOOR = 3,
  SRC_REAR_LEFT_DOOR = 4,
  SRC_REAR_RIGHT_DOOR = 5,
  SRC_POWER = 6,
  SRC_ALARM = 7,
  SRC_DRIVE_MODE = 8,  // 0.7.3
  SRC_COUNT
};

// The state it waits for (meaning depends on the source).
enum DoorState : uint8_t { DOOR_OPEN = 0, DOOR_CLOSED = 1, DOOR_LOCKED = 2, DOOR_UNLOCKED = 3 };
enum PowerState : uint8_t { POWER_OFF = 0, POWER_ACCESSORY = 1, POWER_IGNITION = 2, POWER_RUNNING = 3 };
enum AlarmState : uint8_t { ALARM_ARMED = 0, ALARM_DISARMED = 1 };
enum DriveState : uint8_t { DRIVE_IS_NORMAL = 0, DRIVE_IS_SPORT = 1, DRIVE_IS_INDIVIDUAL = 2 };

struct Look {
  uint8_t rgbw[4];
  uint8_t brightness;
};

// Wire format of one routine (14 bytes, little-endian):
//   [0] source  [1] state  [2..5] R G B W  [6] brightness
//   [7..8] in-delay ms  [9..10] out-delay ms  [11..12] fade ms  [13] flags (bit0 = enabled)
static const size_t ROUTINE_WIRE_LEN = 14;
static const uint8_t MAX_ROUTINES = 16;

class Condition {
 public:
  uint8_t source = SRC_ALWAYS;
  uint8_t state = 0;

  bool valid() const {
    if (source >= SRC_COUNT) return false;
    if (source == SRC_POWER) return state <= POWER_RUNNING;
    if (source == SRC_ALARM) return state <= ALARM_DISARMED;
    if (source == SRC_DRIVE_MODE) return state <= DRIVE_IS_INDIVIDUAL;
    if (source == SRC_ALWAYS) return true;
    return state <= DOOR_UNLOCKED;
  }

  // Unknown car data never satisfies a condition.
  bool holds(const car::State &c) const {
    switch (source) {
      case SRC_ALWAYS: return true;
      case SRC_POWER:
        if (c.powerMode < 0) return false;
        switch (state) {
          case POWER_OFF: return c.powerMode == 0x00;
          case POWER_ACCESSORY: return c.accessoryOn();
          case POWER_IGNITION: return c.ignitionOn();
          case POWER_RUNNING: return c.powerMode == 0x09;
        }
        return false;
      case SRC_ALARM:
        if (state == ALARM_ARMED) return c.security == 0x40;
        return c.security == 0x00;
      case SRC_DRIVE_MODE:  // the states line up with car::DriveMode 0..2
        return c.driveMode == (int)state;
      case SRC_ANY_DOOR: return anyDoor(c);
      default: return oneDoor(c, (car::Door)(source - SRC_DRIVER_DOOR));
    }
  }

 private:
  bool oneDoor(const car::State &c, car::Door d) const {
    switch (state) {
      case DOOR_OPEN: return c.doorOpen[d] == 1;
      case DOOR_CLOSED: return c.doorOpen[d] == 0;
      case DOOR_LOCKED: return c.unlocked[d] == 0;
      case DOOR_UNLOCKED: return c.unlocked[d] == 1;
    }
    return false;
  }

  // "Any door": open/unlocked = at least one; closed/locked = all four (known).
  bool anyDoor(const car::State &c) const {
    bool any = false, all = true;
    for (int i = 0; i < car::DOOR_COUNT; i++) {
      bool h = oneDoor(c, (car::Door)i);
      any |= h;
      all &= h;
    }
    return (state == DOOR_OPEN || state == DOOR_UNLOCKED) ? any : all;
  }
};

class Routine {
 public:
  Condition when;
  Look look = {{0, 0, 0, 0}, 0};
  uint16_t inDelayMs = 0, outDelayMs = 0, fadeMs = 0;
  bool enabled = true;

  bool decode(const uint8_t *b) {
    Routine r;
    r.when.source = b[0];
    r.when.state = b[1];
    memcpy(r.look.rgbw, b + 2, 4);
    r.look.brightness = b[6];
    r.inDelayMs = b[7] | (b[8] << 8);
    r.outDelayMs = b[9] | (b[10] << 8);
    r.fadeMs = b[11] | (b[12] << 8);
    r.enabled = b[13] & 0x01;
    if (!r.when.valid() || (b[13] & ~0x01)) return false;
    *this = r;
    return true;
  }

  void encode(uint8_t *b) const {
    b[0] = when.source;
    b[1] = when.state;
    memcpy(b + 2, look.rgbw, 4);
    b[6] = look.brightness;
    b[7] = inDelayMs & 0xFF; b[8] = inDelayMs >> 8;
    b[9] = outDelayMs & 0xFF; b[10] = outDelayMs >> 8;
    b[11] = fadeMs & 0xFF; b[12] = fadeMs >> 8;
    b[13] = enabled ? 1 : 0;
  }

  // Tick the delay timers. Returns whether the routine is active.
  bool update(const car::State &c, uint32_t nowMs) {
    bool cond = enabled && when.holds(c);
    if (cond != lastCond_) {
      lastCond_ = cond;
      sinceMs_ = nowMs;
    }
    uint32_t held = nowMs - sinceMs_;
    if (!active_ && cond && held >= inDelayMs) active_ = true;
    if (active_ && !cond && held >= outDelayMs) active_ = false;
    return active_;
  }

  bool active() const { return active_; }

  // Same trigger and timing: what decides when it is active. The look and
  // fade can change without disturbing that.
  bool sameTiming(const Routine &o) const {
    return when.source == o.when.source && when.state == o.when.state && inDelayMs == o.inDelayMs &&
           outDelayMs == o.outDelayMs && enabled == o.enabled;
  }
  // Carry the timer state over from the routine this one replaces.
  void adopt(const Routine &o) {
    lastCond_ = o.lastCond_;
    active_ = o.active_;
    sinceMs_ = o.sinceMs_;
  }

  void reset(uint32_t nowMs) {
    lastCond_ = false;
    active_ = false;
    sinceMs_ = nowMs;
  }

 private:
  bool lastCond_ = false;
  bool active_ = false;
  uint32_t sinceMs_ = 0;
};

class Stack {
 public:
  // Tick every routine, then return the index of the first active one (-1 if none).
  int update(const car::State &c, uint32_t nowMs) {
    for (uint8_t i = 0; i < count_; i++) items_[i].update(c, nowMs);
    for (uint8_t i = 0; i < count_; i++)
      if (items_[i].active()) return i;  // highest priority wins; skip the rest
    return -1;
  }

  uint8_t count() const { return count_; }
  const Routine &at(uint8_t i) const { return items_[i]; }

  // Flat form for flash: [count] + count * 14 bytes.
  size_t serialize(uint8_t *out) const {
    out[0] = count_;
    for (uint8_t i = 0; i < count_; i++) items_[i].encode(out + 1 + i * ROUTINE_WIRE_LEN);
    return 1 + count_ * ROUTINE_WIRE_LEN;
  }

  bool deserialize(const uint8_t *in, size_t len, uint32_t nowMs) {
    if (len < 1 || in[0] > MAX_ROUTINES || len != 1 + in[0] * ROUTINE_WIRE_LEN) return false;
    Routine tmp[MAX_ROUTINES];
    for (uint8_t i = 0; i < in[0]; i++)
      if (!tmp[i].decode(in + 1 + i * ROUTINE_WIRE_LEN)) return false;
    // A routine whose trigger and timing are unchanged keeps its timers, so
    // editing one card (or reordering) doesn't restart the others: a routine
    // holding through its out delay stays on, and in delays don't start over.
    Routine old[MAX_ROUTINES];
    bool used[MAX_ROUTINES] = {};
    uint8_t oldCount = count_;
    for (uint8_t j = 0; j < oldCount; j++) old[j] = items_[j];
    for (uint8_t i = 0; i < in[0]; i++) {
      items_[i] = tmp[i];
      items_[i].reset(nowMs);
      for (uint8_t j = 0; j < oldCount; j++) {
        if (!used[j] && tmp[i].sameTiming(old[j])) {
          items_[i].adopt(old[j]);
          used[j] = true;
          break;
        }
      }
    }
    count_ = in[0];
    return true;
  }

  static const size_t MAX_SERIALIZED = 1 + MAX_ROUTINES * ROUTINE_WIRE_LEN;

 private:
  Routine items_[MAX_ROUTINES];
  uint8_t count_ = 0;
};

}  // namespace routines
