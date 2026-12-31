// Host tests for routines.h and scenes.h:
//   c++ -std=c++17 -I ../carlights routines_test.cpp -o /tmp/rt && /tmp/rt
#include <array>
#include <cstdio>
#include <vector>
#include "scenes.h"

static int fails = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

typedef std::array<uint8_t, 14> R;

static std::vector<uint8_t> stackBytes(std::initializer_list<R> rs) {
  std::vector<uint8_t> v{(uint8_t)rs.size()};
  for (auto &r : rs) v.insert(v.end(), r.begin(), r.end());
  return v;
}

static std::vector<uint8_t> doc(std::initializer_list<std::vector<uint8_t>> sc) {
  std::vector<uint8_t> v{scenes::VERSION, (uint8_t)sc.size()};
  for (auto &s : sc) v.insert(v.end(), s.begin(), s.end());
  return v;
}

int main() {
  using namespace routines;
  car::State car;
  Stack s;
  // 0: while driver door open -> red, out 2000 ms
  // 1: while any door unlocked -> blue, in 500 ms
  // 2: always -> dim white
  auto st = stackBytes({R{SRC_DRIVER_DOOR, DOOR_OPEN, 255, 0, 0, 0, 200, 0, 0, 0xD0, 0x07, 100, 0, 1},
                        R{SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xF4, 0x01, 0, 0, 100, 0, 1},
                        R{SRC_ALWAYS, 0, 0, 0, 0, 255, 20, 0, 0, 0, 0, 100, 0, 1}});
  CHECK(s.deserialize(st.data(), st.size(), 0) && s.count() == 3);

  CHECK(s.update(car, 0) == 2);  // nothing known yet: only "always"
  car.unlocked[car::DRIVER] = 1;
  CHECK(s.update(car, 100) == 2);  // in-delay 500 ms not met
  CHECK(s.update(car, 599) == 2);
  CHECK(s.update(car, 600) == 1);
  car.doorOpen[car::DRIVER] = 1;
  CHECK(s.update(car, 700) == 0);  // higher priority wins at once
  car.doorOpen[car::DRIVER] = 0;
  CHECK(s.update(car, 800) == 0);  // out-delay 2000 ms
  CHECK(s.update(car, 2799) == 0);
  CHECK(s.update(car, 2800) == 1);
  car.unlocked[car::DRIVER] = 0;
  CHECK(s.update(car, 2900) == 2);

  Condition c; c.source = SRC_ANY_DOOR; c.state = DOOR_CLOSED;
  CHECK(!c.holds(car));
  for (int i = 0; i < 4; i++) car.doorOpen[i] = 0;
  CHECK(c.holds(car));
  Condition p; p.source = SRC_POWER; p.state = POWER_ACCESSORY;
  CHECK(!p.holds(car));
  car.powerMode = 0x09; CHECK(p.holds(car));
  p.state = POWER_OFF; CHECK(!p.holds(car));

  // ---- drive mode: decoded from 0x0EF99550 byte0 (02 / 22 / F2 in the captured log)
  {
    car::State dc;
    auto quiet = [](const char *) {};
    Condition sport; sport.source = SRC_DRIVE_MODE; sport.state = DRIVE_IS_SPORT;
    CHECK(sport.valid());
    CHECK(!sport.holds(dc));  // unknown until a frame arrives
    uint8_t f[8] = {0x02, 0x00, 0x02, 0x01, 0x80, 0x00, 0x81, 0x00};
    dc.apply(car::ID_DRIVE_MODE, true, f, 8, quiet);
    CHECK(dc.driveMode == car::DRIVE_NORMAL && !sport.holds(dc));
    f[0] = 0x22; dc.apply(car::ID_DRIVE_MODE, true, f, 8, quiet);
    CHECK(dc.driveMode == car::DRIVE_SPORT && sport.holds(dc));
    f[0] = 0xF2; dc.apply(car::ID_DRIVE_MODE, true, f, 8, quiet);
    Condition indiv; indiv.source = SRC_DRIVE_MODE; indiv.state = DRIVE_IS_INDIVIDUAL;
    CHECK(dc.driveMode == car::DRIVE_INDIVIDUAL && indiv.holds(dc) && !sport.holds(dc));
    f[0] = 0x52; dc.apply(car::ID_DRIVE_MODE, true, f, 8, quiet);
    CHECK(dc.driveMode == car::DRIVE_OTHER && !sport.holds(dc) && !indiv.holds(dc));
    dc.apply(car::ID_DRIVE_MODE, false, f, 8, quiet);  // standard id: ignored
    Condition bad; bad.source = SRC_DRIVE_MODE; bad.state = 3;
    CHECK(!bad.valid());
  }

  // ---- re-uploads keep the timers of routines whose trigger and timing are unchanged
  {
    car::State c2;
    Stack u;
    auto a = stackBytes({R{SRC_DRIVER_DOOR, DOOR_OPEN, 255, 0, 0, 0, 200, 0, 0, 0xD0, 0x07, 100, 0, 1},
                         R{SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xF4, 0x01, 0, 0, 100, 0, 1}});
    CHECK(u.deserialize(a.data(), a.size(), 0));
    c2.doorOpen[car::DRIVER] = 1;
    CHECK(u.update(c2, 10) == 0);
    c2.doorOpen[car::DRIVER] = 0;
    CHECK(u.update(c2, 100) == 0);  // holding through its 2 s out delay
    // Colour change on routine 0: still holding, same timer.
    auto b = stackBytes({R{SRC_DRIVER_DOOR, DOOR_OPEN, 0, 255, 0, 0, 200, 0, 0, 0xD0, 0x07, 100, 0, 1},
                         R{SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xF4, 0x01, 0, 0, 100, 0, 1}});
    CHECK(u.deserialize(b.data(), b.size(), 200));
    CHECK(u.update(c2, 300) == 0 && u.at(0).look.rgbw[1] == 255);
    CHECK(u.update(c2, 2099) == 0);
    CHECK(u.update(c2, 2100) == -1);  // out delay counted from the door closing, not the upload
    // Reorder: the in-delay timer follows the routine to its new place.
    c2.unlocked[car::DRIVER] = 1;
    CHECK(u.update(c2, 3000) == -1);  // unlocked: 500 ms in delay starts
    auto r = stackBytes({R{SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xF4, 0x01, 0, 0, 100, 0, 1},
                         R{SRC_DRIVER_DOOR, DOOR_OPEN, 0, 255, 0, 0, 200, 0, 0, 0xD0, 0x07, 100, 0, 1}});
    CHECK(u.deserialize(r.data(), r.size(), 3300));
    CHECK(u.update(c2, 3499) == -1);
    CHECK(u.update(c2, 3500) == 0);  // 500 ms after unlocking, at its new index
    // Changed timing starts fresh.
    auto t2 = stackBytes({R{SRC_ANY_DOOR, DOOR_UNLOCKED, 0, 0, 255, 0, 200, 0xE8, 0x03, 0, 0, 100, 0, 1}});
    CHECK(u.deserialize(t2.data(), t2.size(), 4000));
    CHECK(u.update(c2, 4000) == -1);  // the board ticks within ms of an upload
    CHECK(u.update(c2, 4999) == -1);
    CHECK(u.update(c2, 5000) == 0);  // new 1000 ms in delay from the upload
  }

  uint8_t buf[Stack::MAX_SERIALIZED];
  size_t n = s.serialize(buf);
  Stack t; CHECK(t.deserialize(buf, n, 0) && t.count() == 3 && t.at(0).outDelayMs == 2000);

  // ---- scenes: parse
  auto empty = stackBytes({});
  auto d = doc({st, empty, stackBytes({R{SRC_POWER, POWER_RUNNING, 1, 2, 3, 4, 5, 0, 0, 0, 0, 0, 0, 1}})});
  scenes::Index ix;
  CHECK(scenes::parse(d.data(), d.size(), ix) && ix.count == 3 && ix.length[1] == 1 && ix.length[2] == 15);
  Stack third; CHECK(third.deserialize(d.data() + ix.offset[2], ix.length[2], 0) && third.at(0).look.rgbw[3] == 4);
  auto bad = d; bad.push_back(0); CHECK(!scenes::parse(bad.data(), bad.size(), ix));          // trailing byte
  bad = d; bad[0] = 2; CHECK(!scenes::parse(bad.data(), bad.size(), ix));                   // version
  bad = d; bad[2 + 1] = 99; CHECK(!scenes::parse(bad.data(), bad.size(), ix));              // bad source
  auto zero = doc({}); CHECK(!scenes::parse(zero.data(), zero.size(), ix));                 // no scenes

  // ---- scenes: chunked upload
  scenes::Upload up;
  uint8_t begin[] = {0x01, (uint8_t)(d.size() & 0xFF), (uint8_t)(d.size() >> 8)};
  CHECK(up.message(begin, 3) == scenes::Upload::OK);
  for (size_t off = 0; off < d.size(); off += 17) {
    size_t k = std::min<size_t>(17, d.size() - off);
    std::vector<uint8_t> m{0x02, (uint8_t)(off & 0xFF), (uint8_t)(off >> 8)};
    m.insert(m.end(), d.begin() + off, d.begin() + off + k);
    CHECK(up.message(m.data(), m.size()) == scenes::Upload::OK);
  }
  uint8_t commit = 0x03;
  CHECK(up.message(&commit, 1) == scenes::Upload::COMMITTED && up.size() == d.size() && up.index().count == 3);
  CHECK(up.message(begin, 3) == scenes::Upload::OK);
  uint8_t gap[] = {0x02, 5, 0, 1};  // out of order
  CHECK(up.message(gap, 4) == scenes::Upload::ERROR);
  CHECK(up.message(&commit, 1) == scenes::Upload::ERROR);

  // ---- scenes: chunked download reassembles the document
  std::vector<uint8_t> got;
  size_t total = 0;
  for (size_t off = 0;;) {
    uint8_t req[] = {0x10, (uint8_t)(off & 0xFF), (uint8_t)(off >> 8), 20};
    uint8_t out[20];
    size_t k = scenes::downloadChunk(d.data(), d.size(), req, 4, out, sizeof(out));
    CHECK(k > 5 || (k == 5 && off == d.size()));
    if (k < 5) break;
    total = out[1] | (out[2] << 8);
    got.insert(got.end(), out + 5, out + k);
    off += k - 5;
    if (off >= total) break;
  }
  CHECK(got == d);

  printf(fails ? "%d FAILED\n" : "all routine and scene tests passed\n", fails);
  return fails != 0;
}
