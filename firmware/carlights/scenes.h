// Scene document: every scene (each a routine stack) lives on the board, which
// is the source of truth. Phones download it on connect and upload edits.
//
// Document layout:
//   [0] version (1)   [1] scene count n (1..9)
//   then n times: [k routines] + k * 14-byte routines (see routines.h)
// One scene's bytes are exactly routines::Stack's serialized form.
//
// Transfer (all on the "scenes" characteristic, little-endian u16s):
//   phone -> board  01 len16              begin upload of len bytes
//                   02 off16 data...      chunk at off (must arrive in order)
//                   03                    commit: validate, save, activate
//   phone -> board  10 off16 max8         request a download chunk of <= max bytes
//   board -> phone  11 total16 off16 data (notification answering 10)
//
// Plain C++ (no Arduino), tested on the Mac in firmware/test/.
#pragma once
#include <stdint.h>
#include <string.h>

#include "routines.h"

namespace scenes {

static const uint8_t VERSION = 1;
static const uint8_t MAX_SCENES = 9;
static const size_t MAX_SCENE_BYTES = 1 + routines::MAX_ROUTINES * routines::ROUTINE_WIRE_LEN;
static const size_t MAX_DOC = 2 + MAX_SCENES * MAX_SCENE_BYTES;

struct Index {
  uint8_t count = 0;
  uint16_t offset[MAX_SCENES] = {};  // start of scene i (its routine-count byte)
  uint16_t length[MAX_SCENES] = {};
};

// Checks the whole document (every routine must decode) and indexes it.
inline bool parse(const uint8_t *d, size_t len, Index &ix) {
  if (len < 2 || d[0] != VERSION || d[1] < 1 || d[1] > MAX_SCENES) return false;
  Index out;
  out.count = d[1];
  size_t p = 2;
  for (uint8_t s = 0; s < out.count; s++) {
    if (p >= len) return false;
    uint8_t k = d[p];
    size_t n = 1 + (size_t)k * routines::ROUTINE_WIRE_LEN;
    if (k > routines::MAX_ROUTINES || p + n > len) return false;
    for (uint8_t r = 0; r < k; r++) {
      routines::Routine tmp;
      if (!tmp.decode(d + p + 1 + r * routines::ROUTINE_WIRE_LEN)) return false;
    }
    out.offset[s] = p;
    out.length[s] = n;
    p += n;
  }
  if (p != len) return false;
  ix = out;
  return true;
}

// A document holding one scene, built from a stack's serialized bytes.
inline size_t singleScene(const uint8_t *stackBytes, size_t n, uint8_t *out) {
  out[0] = VERSION;
  out[1] = 1;
  memcpy(out + 2, stackBytes, n);
  return n + 2;
}

class Upload {
 public:
  enum Result { OK, COMMITTED, ERROR };

  // m: one message (opcode first). On COMMITTED, doc()/size() hold the new document.
  Result message(const uint8_t *m, size_t len) {
    if (len < 1) return ERROR;
    switch (m[0]) {
      case 0x01: {
        if (len != 3) return ERROR;
        size_t total = m[1] | (m[2] << 8);
        if (total < 2 || total > MAX_DOC) return fail();
        total_ = total;
        got_ = 0;
        active_ = true;
        return OK;
      }
      case 0x02: {
        if (!active_ || len < 4) return fail();
        size_t off = m[1] | (m[2] << 8), n = len - 3;
        if (off != got_ || got_ + n > total_) return fail();
        memcpy(buf_ + got_, m + 3, n);
        got_ += n;
        return OK;
      }
      case 0x03:
        if (!active_ || len != 1 || got_ != total_ || !parse(buf_, total_, index_)) return fail();
        active_ = false;
        return COMMITTED;
    }
    return ERROR;
  }

  const uint8_t *doc() const { return buf_; }
  size_t size() const { return total_; }
  const Index &index() const { return index_; }

 private:
  Result fail() {
    active_ = false;
    return ERROR;
  }
  uint8_t buf_[MAX_DOC];
  size_t total_ = 0, got_ = 0;
  bool active_ = false;
  Index index_;
};

// Builds the 11-response for a 10-request. Returns its length (0 = bad request).
inline size_t downloadChunk(const uint8_t *doc, size_t docLen, const uint8_t *req, size_t reqLen, uint8_t *out,
                            size_t outCap) {
  if (reqLen != 4 || req[0] != 0x10) return 0;
  size_t off = req[1] | (req[2] << 8), max = req[3];
  if (max > outCap) max = outCap;
  if (off > docLen || max <= 5) return 0;
  size_t n = docLen - off;
  if (n > max - 5) n = max - 5;
  out[0] = 0x11;
  out[1] = docLen & 0xFF; out[2] = docLen >> 8;
  out[3] = off & 0xFF; out[4] = off >> 8;
  memcpy(out + 5, doc + off, n);
  return 5 + n;
}

}  // namespace scenes
