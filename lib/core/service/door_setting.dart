/// The setting "quiet door on TCP 443" (S428; S457 E-17 A-F2, E-30: a
/// desktop is a door only with its user's consent, given after a note that
/// the router and the firewall must let TCP 443 in; a phone is never a door).
///
/// ── WHO DECIDES WHAT ─────────────────────────────────────────────────────
///
/// The delivery layer decides whether a node CAN be a door: its reachability
/// must be evidenced (§11.8a) and TCP 443 must bind (`mycelium/lib/
/// host_door.dart`). This file decides whether it MAY, at every round:
///
/// * Android and iOS: never (owner S457 E-30, restoring E-64). Not because
///   of the port — an Android app binds TCP 443 without a capability
///   (measured S331) — but because of reachability: a cold inbound path to
///   a handset on the mobile network dies at the carrier's stateful
///   firewall (E-64, measured). On Android the foreground service keeps a
///   listener alive (§22.6) — the carrier is the whole reason there; iOS
///   ends it in the background as well. The door role follows the
///   always-on tier (§31.1). A phone
///   stays a caller: it knocks at doors like every node (§11.6a "Who
///   knocks").
/// * every other platform: only with the user's consent, given in the
///   settings after a dialog that says the router and the firewall must let
///   TCP 443 in (`settings_screen.dart`).
///
/// ── WHERE IT LIES ─────────────────────────────────────────────────────────
///
/// A row of the area `DeviceStore.areaSettings` in the device database, like
/// `port_mapping_setting.dart` — a device value (one host, one port, §4.5.1).
/// Default: no consent.
///
/// ── PUBLIC OR PRIVATE (D-176 (1), S457 E-34) ─────────────────────────────
///
/// The same row carries whether the door is private: its entries then go
/// only to contacts its user chose (`cleona_service_door_for_contacts.dart`),
/// never in the invitation line or in cover (`mycelium/lib/host_door.dart`).
/// A device value like the consent — the door is the host's, one for all
/// identities. Which contacts get it is an identity's choice and lies in
/// that identity's store, beside its contacts. Default: public, as before.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/storage/device_store.dart';

/// The key of the row in `DeviceStore.areaSettings`.
const String kDoorSettingKey = 'door_443';
const String _field = 'consent';
const String _fieldPrivate = 'private';

/// Whether this platform can be a door at all — false on Android and iOS
/// (E-30). The settings show the door row only where this is true.
bool get doorPlatform => !(Platform.isAndroid || Platform.isIOS);

/// Reads the consent. No database, no row, or a database that does not
/// open: no consent. The reader does not create the database.
bool doorConsentConfigured(String baseDir, Uint8List key) {
  try {
    final row = DeviceStore.atIfPresent(baseDir, key)
        ?.entry(DeviceStore.areaSettings, kDoorSettingKey);
    if (row == null) return false;
    return row[_field] as bool? ?? false;
  } on Object {
    return false;
  }
}

/// Writes the consent. Only a user action calls it (`doorConsentSet`,
/// `mycelium_seam.dart`), after the dialog with the firewall note.
void doorConsentConfigure(String baseDir, Uint8List key, bool to) {
  _rowWrite(baseDir, key, _field, to);
}

/// Reads whether the door is private. No database, no row, or a database
/// that does not open: public (the default).
bool doorPrivateConfigured(String baseDir, Uint8List key) {
  try {
    final row = DeviceStore.atIfPresent(baseDir, key)
        ?.entry(DeviceStore.areaSettings, kDoorSettingKey);
    if (row == null) return false;
    return row[_fieldPrivate] as bool? ?? false;
  } on Object {
    return false;
  }
}

/// Writes whether the door is private. Only a user action calls it
/// (`doorPrivateSet`, `mycelium_seam.dart`).
void doorPrivateConfigure(String baseDir, Uint8List key, bool to) {
  _rowWrite(baseDir, key, _fieldPrivate, to);
}

// ── THE WEBRTC DOOR (D-176 (2); S461 E-20, E-24) ──────────────────────────
//
// A consent of its own beside the one for 443: the router and the firewall
// need another rule there — UDP on the door's own port, not TCP 443. The
// same platforms (never a phone, §31.1) and the same rule: only a user
// action after a note, default off. Public or private is the one value
// above; it counts for both kinds of door.

/// The field of the row for the WebRTC door's consent.
const String _fieldWebrtc = 'consent_webrtc';

/// Reads the consent to be a WebRTC door. No database or row: no consent.
bool webrtcDoorConsentConfigured(String baseDir, Uint8List key) {
  try {
    final row = DeviceStore.atIfPresent(baseDir, key)
        ?.entry(DeviceStore.areaSettings, kDoorSettingKey);
    if (row == null) return false;
    return row[_fieldWebrtc] as bool? ?? false;
  } on Object {
    return false;
  }
}

/// Writes the WebRTC door's consent. Only a user action calls it
/// (`webrtcDoorConsentSet`, `mycelium_seam.dart`), after the dialog that
/// names the UDP port.
void webrtcDoorConsentConfigure(String baseDir, Uint8List key, bool to) {
  _rowWrite(baseDir, key, _fieldWebrtc, to);
}

/// Writes [field] of the row, keeping its other fields.
void _rowWrite(String baseDir, Uint8List key, String field, bool to) {
  final s = DeviceStore.at(baseDir, key);
  final row = <String, dynamic>{
    ...?s.entry(DeviceStore.areaSettings, kDoorSettingKey),
    field: to,
  };
  s.putEntry(DeviceStore.areaSettings, kDoorSettingKey, row);
}

/// Whether this device may be a door NOW: never on a phone ([phone], by
/// default the platform), elsewhere exactly with [consent].
Future<bool> doorAllowedNow({required bool consent, bool? phone}) async {
  if (phone ?? !doorPlatform) return false;
  return consent;
}
