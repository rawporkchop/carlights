// Host tests for routines.h:  c++ -std=c++17 -I ../carlights routines_test.cpp -o /tmp/rt && /tmp/rt
#include <array>
#include <cstdio>
#include "routines.h"

static int fails = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

static void put(routines::Stack &s, std::initializer_list<std::array<uint8_t, 14>> rs, uint32_t now) {
  uint8_t b[2] = {0x01, (uint8_t)rs.size()};
  CHECK(s.message(b, 2, now) == routines::Stack::OK);
  uint8_t i = 0;
  for (auto &r : rs) {
    uint8_t m[16] = {0x02, i++};
    memcpy(m + 2, r.data(), 14);
    CHECK(s.message(m, 16, now) == routines::Stack::OK);
  }
  uint8_t c = 0x03;
  CHECK(s.message(&c, 1, now) == routines::Stack::COMMITTED);
}

int main() {
  using namespace routines;
  car::State car;
  Stack s;
  // 0: while driver door open -> red, in 0, out 2000 ms
  // 1: while any door unlocked -> blue, in 500 ms
  // 2: always -> dim white
  put(s, {{SRC_DRIVER_DOOR, DOOR_OPEN, 255, 0, 0, 0, 200, 0, 0, 0xD0, 0x07, 100, 0, 1},
          {SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xF4, 0x01, 0, 0, 100, 0, 1},
          {SRC_ALWAYS, 0, 0, 0, 0, 255, 20, 0, 0, 0, 0, 100, 0, 1}}, 0);
  CHECK(s.count() == 3);

  CHECK(s.update(car, 0) == 2);  // nothing known yet: only "always"
  car.unlocked[car::DRIVER] = 1;
  CHECK(s.update(car, 100) == 2);  // unlocked, in-delay 500 ms not met
  CHECK(s.update(car, 599) == 2);
  CHECK(s.update(car, 600) == 1);  // 500 ms held
  car.doorOpen[car::DRIVER] = 1;
  CHECK(s.update(car, 700) == 0);  // door open wins at once (priority)
  car.doorOpen[car::DRIVER] = 0;
  CHECK(s.update(car, 800) == 0);  // out-delay 2000 ms keeps it
  CHECK(s.update(car, 2799) == 0);
  CHECK(s.update(car, 2800) == 1);  // released; lower routine was already active
  car.unlocked[car::DRIVER] = 0;
  CHECK(s.update(car, 2900) == 2);  // locked: back to always

  // "any door closed" needs all four known and closed
  Condition c; c.source = SRC_ANY_DOOR; c.state = DOOR_CLOSED;
  CHECK(!c.holds(car));
  for (int i = 0; i < 4; i++) car.doorOpen[i] = 0;
  CHECK(c.holds(car));

  // power conditions
  Condition p; p.source = SRC_POWER; p.state = POWER_ACCESSORY;
  CHECK(!p.holds(car));
  car.powerMode = 0x09; CHECK(p.holds(car));
  p.state = POWER_OFF; CHECK(!p.holds(car));

  // protocol errors leave the live stack untouched
  uint8_t bad1[] = {0x01, 17}; CHECK(s.message(bad1, 2, 0) == Stack::ERROR);
  uint8_t beg[] = {0x01, 2}; CHECK(s.message(beg, 2, 0) == Stack::OK);
  uint8_t commit = 0x03; CHECK(s.message(&commit, 1, 0) == Stack::ERROR);  // routines missing
  uint8_t badsrc[16] = {0x02, 0, 99}; CHECK(s.message(badsrc, 16, 0) == Stack::ERROR);
  CHECK(s.count() == 3);

  // serialize round trip
  uint8_t buf[Stack::MAX_SERIALIZED];
  size_t n = s.serialize(buf);
  Stack t; CHECK(t.deserialize(buf, n, 0) && t.count() == 3 && t.at(0).look.rgbw[0] == 255 && t.at(0).outDelayMs == 2000);

  // empty stack commit is allowed (clears everything)
  put(s, {}, 0); CHECK(s.count() == 0 && s.update(car, 0) == -1);

  printf(fails ? "%d FAILED\n" : "all routine tests passed\n", fails);
  return fails != 0;
}
