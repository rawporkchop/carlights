// Bluetooth bonds that survive deep sleep.
//
// The Arduino ESP32 core builds NimBLE without NVS persistence, so bonds live
// in RAM and every wake (a reboot) would forget the paired phone: iOS would
// then refuse to reconnect until the board is forgotten in Settings. This
// keeps NimBLE's own RAM store and wraps its write and delete callbacks, so
// every change is also saved in flash and loaded back at boot.
#pragma once
#include <Preferences.h>
#include <host/ble_hs.h>
#include <host/ble_store.h>
#include <store/config/ble_store_config.h>

// NimBLE's own startup step (not in its public headers): hands every stored
// phone's identity key (IRK) to the radio's resolving list.
extern "C" int ble_hs_misc_restore_irks(void);

namespace bonds {

struct Saved {
  uint8_t type;  // BLE_STORE_OBJ_TYPE_OUR_SEC or _PEER_SEC
  ble_store_value_sec sec;
};
static const int MAX_SAVED = 8;  // our + peer keys, CONFIG_BT_NIMBLE_MAX_BONDS is 3
static Preferences *nvs;

static bool isKey(int type) { return type == BLE_STORE_OBJ_TYPE_OUR_SEC || type == BLE_STORE_OBJ_TYPE_PEER_SEC; }

// Number of stored entries of one type (BLE_ADDR_ANY matches all, idx skips).
static int count(int type, Saved *out = nullptr, int room = 0) {
  int n = 0;
  for (uint8_t i = 0; i < MAX_SAVED; i++) {
    ble_store_key key = {};  // zero address = BLE_ADDR_ANY
    key.sec.idx = i;
    ble_store_value v;
    if (ble_store_config_read(type, &key, &v)) break;
    if (out && n < room) out[n] = {(uint8_t)type, v.sec};
    n++;
  }
  return n;
}

static void save() {
  Saved all[MAX_SAVED];
  int n = count(BLE_STORE_OBJ_TYPE_OUR_SEC, all, MAX_SAVED);
  n += count(BLE_STORE_OBJ_TYPE_PEER_SEC, all + n, MAX_SAVED - n);
  if (n > MAX_SAVED) n = MAX_SAVED;
  if (n) nvs->putBytes("bonds", all, n * sizeof(Saved));
  else nvs->remove("bonds");
}

static int onWrite(int type, const ble_store_value *v) {
  int rc = ble_store_config_write(type, v);
  if (!rc && isKey(type)) save();
  return rc;
}

static int onDelete(int type, const ble_store_key *k) {
  int rc = ble_store_config_delete(type, k);
  if (!rc && isKey(type)) save();
  return rc;
}

// After BLEDevice::init, before advertising. Returns the phones restored.
//
// BLEDevice::init waits for NimBLE to sync, and the sync is when NimBLE gives
// the radio the identity keys of stored phones. These bonds arrive after it,
// so the keys must be handed over here too. Without them the radio can't
// resolve an iPhone's rotating private address, the bond is never found, and
// the phone looks forgotten after every wake.
static int begin(Preferences &p) {
  nvs = &p;
  Saved all[MAX_SAVED];
  size_t len = p.getBytesLength("bonds");
  if (len && len % sizeof(Saved) == 0 && len <= sizeof(all) && p.getBytes("bonds", all, len) == len) {
    for (size_t i = 0; i < len / sizeof(Saved); i++) {
      if (!isKey(all[i].type)) continue;
      ble_store_value v;
      v.sec = all[i].sec;
      ble_store_config_write(all[i].type, &v);
    }
  }
  ble_hs_cfg.store_write_cb = onWrite;
  ble_hs_cfg.store_delete_cb = onDelete;
  int rc = ble_hs_misc_restore_irks();
  if (rc) Serial.printf("ble: restoring phone identity keys failed (rc=%d)\n", rc);
  return count(BLE_STORE_OBJ_TYPE_PEER_SEC);
}

static int phones() { return count(BLE_STORE_OBJ_TYPE_PEER_SEC); }

static bool isBonded(const ble_addr_t &addr) {
  ble_store_key key = {};
  key.sec.peer_addr = addr;
  ble_store_value v;
  return ble_store_config_read(BLE_STORE_OBJ_TYPE_PEER_SEC, &key, &v) == 0;
}

// Forget every phone, in RAM and in flash.
static void clear() {
  ble_store_clear();
  nvs->remove("bonds");
}

}  // namespace bonds
