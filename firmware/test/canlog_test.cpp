// Host test for canlog.h: c++ -std=c++17 -I firmware/carlights firmware/test/canlog_test.cpp
#include <cassert>
#include <cstdio>
#include "canlog.h"

using namespace canlog;

static Frame fr(uint32_t ms, uint32_t id, uint8_t len) {
  Frame f = {};
  f.ms = ms;
  f.id = id;
  f.len = len;
  for (int i = 0; i < len; i++) f.data[i] = 0x10 * len + i;
  return f;
}

int main() {
  Ring<8> r;
  uint8_t out[244];
  size_t taken;

  // Heartbeat: header only, t0 = now.
  size_t n = pack(r, 3, 0x01020304, out, sizeof(out), taken);
  assert(n == HEADER && taken == 0 && out[0] == 0xA1);
  assert(out[1] == 4 && out[4] == 1 && out[5] == 3 && out[6] == 0);

  // Two frames, ext + rtr flags, dt between them.
  assert(r.push(fr(1000, 0x12F81234 | ID_EXT, 8)));
  assert(r.push(fr(1007, 0x123 | ID_RTR, 0)));
  n = pack(r, 0, 2000, out, sizeof(out), taken);
  assert(taken == 2 && n == HEADER + 14 + 6);
  assert(out[1] == (1000 & 0xFF) && out[2] == (1000 >> 8));
  assert(out[7] == 0 && out[8] == 0x34 && out[11] == 0x92 && out[12] == 8 && out[13] == 0x80);
  assert(out[21] == 7 && out[22] == 0x23 && out[25] == 0x40 && out[26] == 0);
  r.pop(taken);
  assert(r.empty());

  // A gap over 255 ms starts a new packet.
  r.push(fr(0, 1, 1));
  r.push(fr(300, 2, 1));
  n = pack(r, 0, 300, out, sizeof(out), taken);
  assert(taken == 1);
  r.pop(1);
  n = pack(r, 0, 300, out, sizeof(out), taken);
  assert(taken == 1 && out[1] == (300 & 0xFF) && out[7] == 0);
  r.pop(1);

  // Room limits the packet: 20 bytes fits header + one 8-byte frame (14).
  r.push(fr(0, 1, 8));
  r.push(fr(1, 2, 8));
  n = pack(r, 0, 0, out, 20, taken);
  assert(taken == 0);  // 7 + 14 = 21 > 20
  n = pack(r, 0, 0, out, 21, taken);
  assert(taken == 1 && n == 21);

  // Ring full: 8 slots hold 7.
  Ring<8> full;
  int ok = 0;
  for (int i = 0; i < 10; i++) ok += full.push(fr(i, i, 0));
  assert(ok == 7 && full.size() == 7);

  // Ring wraparound keeps order.
  full.pop(5);
  full.push(fr(100, 100, 0));
  full.push(fr(101, 101, 0));
  assert(full.size() == 4 && full.at(0).id == 5 && full.at(3).id == 101);

  puts("all canlog tests passed");
}
