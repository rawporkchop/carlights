// canlog.h: raw CAN frames streamed to the phone over Bluetooth.
//
// The phone turns logging on with a write to the log characteristic
// (01 = start, 00 = stop); it stops by itself when the phone disconnects.
// While on, every received frame is queued here and loop() packs as many as fit
// into each notification:
//
//   A1  t0 u32  drops u16  then frames: dt u8  id u32  len u8  data[len]
//
//   t0     board time (ms) of the first frame in the packet
//   drops  frames lost on the board since logging started (queue full or the
//          CAN controller's own receive overflow), saturating at 65535
//   dt     ms since the previous frame in the same packet (first one: 0)
//   id     bits 0..28 the CAN id, bit 31 extended id, bit 30 remote frame
//   len    data bytes that follow (0..8)
//
// All numbers are little-endian. A packet with no frames is a heartbeat, sent
// at least once a second so the phone knows logging is on while the bus is quiet.
// Nothing here touches the bus: the CAN controller stays listen-only.

#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace canlog {

static const uint8_t PACKET_OP = 0xA1;
static const size_t HEADER = 7;
static const uint32_t ID_EXT = 1u << 31, ID_RTR = 1u << 30;

struct Frame {
  uint32_t ms;
  uint32_t id;  // with ID_EXT / ID_RTR
  uint8_t len;
  uint8_t data[8];
};

// Single producer, single consumer, both in loop(): no locking needed.
template <size_t N>
class Ring {
 public:
  void clear() { head_ = tail_ = 0; }
  bool empty() const { return head_ == tail_; }
  size_t size() const { return (head_ + N - tail_) % N; }
  bool push(const Frame &f) {
    size_t next = (head_ + 1) % N;
    if (next == tail_) return false;  // full
    buf_[head_] = f;
    head_ = next;
    return true;
  }
  const Frame &at(size_t i) const { return buf_[(tail_ + i) % N]; }
  void pop(size_t n) { tail_ = (tail_ + n) % N; }

 private:
  Frame buf_[N];
  size_t head_ = 0, tail_ = 0;
};

static inline void put32(uint8_t *p, uint32_t v) {
  p[0] = v;
  p[1] = v >> 8;
  p[2] = v >> 16;
  p[3] = v >> 24;
}

// Packs frames from the front of the ring into out (room bytes, at least
// HEADER). Returns the packet length and sets taken to the number of frames
// used; the caller pops them once the packet is actually sent.
template <size_t N>
size_t pack(const Ring<N> &ring, uint16_t drops, uint32_t nowMs, uint8_t *out, size_t room, size_t &taken) {
  taken = 0;
  out[0] = PACKET_OP;
  put32(out + 1, ring.empty() ? nowMs : ring.at(0).ms);
  out[5] = drops;
  out[6] = drops >> 8;
  size_t n = HEADER;
  uint32_t prev = ring.empty() ? nowMs : ring.at(0).ms;
  while (taken < ring.size()) {
    const Frame &f = ring.at(taken);
    uint32_t dt = f.ms - prev;
    size_t need = 6 + f.len;
    if (dt > 255 || n + need > room) break;
    out[n] = dt;
    put32(out + n + 1, f.id);
    out[n + 5] = f.len;
    memcpy(out + n + 6, f.data, f.len);
    n += need;
    prev = f.ms;
    taken++;
  }
  return n;
}

}  // namespace canlog
