// Bluetooth bonds that survive deep sleep.
//
// The Arduino ESP32 core builds NimBLE without NVS persistence, so bonds live
// in RAM and every wake (a reboot) would forget the paired phone: iOS would
// then refuse to reconnect until the board is forgotten in Settings. This
// keeps NimBLE's own RAM store and wraps its write and delete callbacks, so
// every change is also saved in flash and loaded back at boot.
//
// Of the subscriptions (CCCDs) NimBLE stores for paired phones, only the one
// to Service Changed is kept (and saved). The app subscribes to its own
// characteristics again on every connection anyway, and storing those too
// would overflow NimBLE's 8 slots with a second phone, whose default fix is
// deleting the oldest phone's pairing.
#pragma once
#include <Preferences.h>
#include <host/ble_hs.h>
#include <host/ble_store.h>
#include <services/gatt/ble_svc_gatt.h>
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

// The Service Changed characteristic's value handle (0 until GATT starts).
static uint16_t serviceChangedHandle() {
  static uint16_t h = 0;
  static const ble_uuid16_t svc = BLE_UUID16_INIT(0x1801), chr = BLE_UUID16_INIT(BLE_SVC_GATT_CHR_SERVICE_CHANGED_UUID16);
  if (!h) ble_gatts_find_chr(&svc.u, &chr.u, nullptr, &h);
  return h;
}

static const int MAX_SUBS = 4;  // one Service Changed subscription per phone
static int subs(ble_store_value_cccd *out = nullptr) {
  int n = 0;
  for (uint8_t i = 0; i < MAX_SUBS; i++) {
    ble_store_key key = {};  // any phone, any handle
    key.cccd.idx = i;
    ble_store_value v;
    if (ble_store_config_read(BLE_STORE_OBJ_TYPE_CCCD, &key, &v)) break;
    if (out) out[n] = v.cccd;
    n++;
  }
  return n;
}

static void saveSubs() {
  ble_store_value_cccd all[MAX_SUBS];
  int n = subs(all);
  if (n) nvs->putBytes("subs", all, n * sizeof(all[0]));
  else nvs->remove("subs");
}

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
  if (type == BLE_STORE_OBJ_TYPE_CCCD) {
    if (v->cccd.chr_val_handle != serviceChangedHandle()) return 0;  // not kept, see top
    int rc = ble_store_config_write(type, v);
    if (!rc) saveSubs();
    return rc;
  }
  int rc = ble_store_config_write(type, v);
  if (!rc && isKey(type)) save();
  return rc;
}

static int onDelete(int type, const ble_store_key *k) {
  int rc = ble_store_config_delete(type, k);
  if (!rc && isKey(type)) save();
  if (!rc && type == BLE_STORE_OBJ_TYPE_CCCD) saveSubs();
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
  ble_store_value_cccd sub[MAX_SUBS];
  len = p.getBytesLength("subs");
  if (len && len % sizeof(sub[0]) == 0 && len <= sizeof(sub) && p.getBytes("subs", sub, len) == len) {
    for (size_t i = 0; i < len / sizeof(sub[0]); i++) {
      ble_store_value v;
      v.cccd = sub[i];
      ble_store_config_write(BLE_STORE_OBJ_TYPE_CCCD, &v);
    }
  }
  ble_hs_cfg.store_write_cb = onWrite;
  ble_hs_cfg.store_delete_cb = onDelete;
  int rc = ble_hs_misc_restore_irks();
  if (rc) Serial.printf("ble: restoring phone identity keys failed (rc=%d)\n", rc);
  return count(BLE_STORE_OBJ_TYPE_PEER_SEC);
}

static int phones() { return count(BLE_STORE_OBJ_TYPE_PEER_SEC); }

// Paired phones the board knows to be listening for Service Changed.
static int serviceChangedListeners() { return subs(); }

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
  nvs->remove("subs");
}

}  // namespace bonds
