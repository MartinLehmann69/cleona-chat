// The decrypt side of the per-sender voice keys in a group call (§17.5:
// "handed to every participant end to end"), and the notice that a key is
// missing (§17.2).
//
// ── WHAT §17.2 DEMANDS, VERBATIM ─────────────────────────────────────────
//
//   "A participant that misses a sender's key hears nothing from that
//    sender; it asks that sender once, by sending its own key, and asks
//    again only after a key from that sender has arrived."
//
// Until S469 both cases — no key at all, and a key that no longer opens the
// sender's frames — ended in silence: one lost signal left a participant deaf
// for the rest of the call (RCA14-2: 552 discarded frames, no question).
//
// This file only NOTICES. Whether a question goes out, and that it goes out
// once, is decided by `GroupCallManager.askForSendKey`.
//
// Own file and no voice session in it, so that a smoke can run real frames
// through it without a voice library.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';

/// The announced keys of the other senders and the frames they did not open.
final class SenderKeyring {
  SenderKeyring({required this._log});

  /// How many frames in a row must stay closed before the key counts as
  /// missed and [onKeyMissing] fires.
  ///
  /// **One second of voice** (§17.1: 50 frames/s). Voice regularly overtakes
  /// the key it needs: a sender encrypts under a new key at once, and the
  /// announcement runs over the delivery layer. Asking at the first closed
  /// frame would add a question per pair to every key change. The delivery
  /// layer's answer deadline is 800 ms (§11.6); a signal on step 1 is
  /// answered for within it, so one second lies above it. It is a count of
  /// arriving frames and not a clock (D-44): without frames of this sender
  /// nothing happens.
  static const int missesBeforeNotice = 50;

  /// The "decrypt failed" line appears at the first frame and then at every
  /// hundredth: voice alone brings 50 frames/s per sender.
  static const int logEvery = 100;

  final void Function(String line) _log;
  final SodiumFFI _sodium = SodiumFFI();
  final Map<String, _Sender> _senders = {};

  /// No held key opens the current frames of this sender. Fires at
  /// [missesBeforeNotice] and at each further multiple of it — the receiver
  /// of the notice decides what a repetition means.
  void Function(String senderHex)? onKeyMissing;

  /// Takes over an announced key. The caller has already checked that it is
  /// newer than the held one (§17.2: "an older version never replaces a
  /// newer one").
  void setKey(String senderHex, Uint8List key, int version) {
    final s = _senders.putIfAbsent(senderHex, _Sender.new);
    final held = s.key;
    if (held != null) {
      // The same key announced again replaces nothing: [_Sender.replacedKey]
      // must keep pointing to the key before it. The key bytes decide, not
      // the number: a participant that comes back counts from 1 again.
      if (_sameKey(held, key)) return;
      s.replacedKey = held;
    }
    s
      ..key = key
      ..version = version
      ..closedInARow = 0
      ..closedSinceKey = 0
      ..lateSinceKey = 0;
  }

  /// Opens one voice packet of [senderHex] (sequence number 4 B, nonce 12 B,
  /// ciphertext). `null` when no held key opens it.
  Uint8List? open(String senderHex, Uint8List packet) {
    if (packet.length < 16 + cryptoAeadAes256GcmABytes) return null;
    final s = _senders.putIfAbsent(senderHex, _Sender.new);
    final key = s.key;
    if (key != null) {
      final plain = _tryOpen(packet, key);
      if (plain != null) {
        s.closedInARow = 0;
        return plain;
      }
    }
    s.closedSinceKey++;
    // A frame under the key this one replaced was sent BEFORE the change and
    // is merely late — no key is missing. It stays discarded: after a leave
    // the departed participant still holds that key (§17.5).
    final replaced = s.replacedKey;
    final late = replaced != null && _tryOpen(packet, replaced) != null;
    if (late) {
      s.lateSinceKey++;
    } else {
      s.closedInARow++;
    }
    if (s.closedSinceKey == 1 || s.closedSinceKey % logEvery == 0) {
      _log(key == null
          ? 'Audio drop: no send_key yet for ${_short(senderHex)} '
              '(${s.closedSinceKey} frames)'
          : 'Audio decrypt failed: sender ${_short(senderHex)}, held key '
              'v${s.version}, ${s.closedSinceKey} frames since that key came '
              '(${s.lateSinceKey} of them late, under the key it replaced)');
    }
    if (!late && s.closedInARow % missesBeforeNotice == 0) {
      onKeyMissing?.call(senderHex);
    }
    return null;
  }

  /// The sender is gone: its counts end. The key stays, as before S469 — a
  /// participant that comes back announces a key of its own.
  void forgetCounts(String senderHex) {
    _senders[senderHex]
      ?..closedInARow = 0
      ..closedSinceKey = 0
      ..lateSinceKey = 0;
  }

  Uint8List? _tryOpen(Uint8List packet, Uint8List key) {
    try {
      return _sodium.aesGcmDecrypt(Uint8List.sublistView(packet, 16), key,
          Uint8List.sublistView(packet, 4, 16));
    } catch (_) {
      return null;
    }
  }

  static bool _sameKey(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static String _short(String hex) =>
      hex.length >= 8 ? hex.substring(0, 8) : hex;
}

class _Sender {
  Uint8List? key;
  int version = 0;

  /// The key [key] replaced — only to recognise late frames.
  Uint8List? replacedKey;

  /// Closed frames without an opened one in between, late ones not counted.
  int closedInARow = 0;

  /// All closed frames since [key] came, and how many of them were late.
  int closedSinceKey = 0;
  int lateSinceKey = 0;
}
