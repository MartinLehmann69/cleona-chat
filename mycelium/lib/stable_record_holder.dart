/// What a stable neighbour holds for others: their address records (stage
/// 2a) and the baskets of the slice directory built from them (stage 2b) —
/// S457 E-17, `stable_record.dart` for the wire. Memory only: a record lives
/// one day (§11.9), and its owner leaves it again with its next record.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/address_entries.dart';
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/node_helpers.dart' show hexFrom;
import 'package:mycelium/outside_entry.dart' show AddressRecord;
import 'package:mycelium/stable_record.dart';

/// At most this many records are held; the one created longest ago gives
/// way. 256 × ≤ 213 B ≈ 54 KB.
const int kHeldAtMost = 256;

class HeldRecord {
  final Uint8List compact;
  final AddressRecord record;
  final int created;
  HeldRecord(this.compact, this.record, this.created);
}

class RecordShelf {
  final Map<String, HeldRecord> _held = {};

  int get count => _held.length;

  /// Keeps a CHECKED record ([record] is what `eventCheck` returned for
  /// [compact]); a newer one of the same key replaces an older one. `false`
  /// for an older or equal one.
  bool keep(Uint8List compact, AddressRecord record, int now) {
    _drop(now);
    final key = hexFrom(compactKey(compact));
    final created =
        ByteData.sublistView(compact, 64, 68).getUint32(0, Endian.little);
    final old = _held[key];
    if (old != null && old.created >= created) return false;
    _held[key] = HeldRecord(compact, record, created);
    while (_held.length > kHeldAtMost) {
      final oldest = _held.entries
          .reduce((a, b) => a.value.created <= b.value.created ? a : b)
          .key;
      _held.remove(oldest);
    }
    return true;
  }

  /// The unexpired record of [key], or `null`.
  Uint8List? find(Uint8List key, int now) {
    _drop(now);
    return _held[hexFrom(key)]?.compact;
  }

  /// How many baskets the held records form on [day]: about
  /// [kBasketAbout] each, at least one, at most 255.
  int baskets(int now) {
    _drop(now);
    final n = (_held.length + kBasketAbout - 1) ~/ kBasketAbout;
    return n < 1 ? 1 : (n > 255 ? 255 : n);
  }

  /// The entries of basket [basket] (taken modulo [baskets]) on [day]: one
  /// address per record — in the asker's family where it has one — newest
  /// first, at most [kSliceAtMost]; their age is that of the record.
  List<AddressEntry> slice(int basket, int day, int now, InternetAddress asker) {
    final n = baskets(now);
    final b = basket % n;
    final pick = [
      for (final h in _held.values)
        if (basketOf(compactKey(h.compact), day, n) == b) h
    ]..sort((p, q) => q.created.compareTo(p.created));
    final out = <AddressEntry>[];
    for (final h in pick) {
      if (out.length >= kSliceAtMost) break;
      final a = _forAsker(h.record.addresses, asker);
      if (!entryFor(a, asker)) continue;
      out.add(AddressEntry(a, (now - h.created) ~/ 60));
    }
    return out;
  }

  static CardAddress _forAsker(List<CardAddress> l, InternetAddress asker) {
    final len = asker.type == InternetAddressType.IPv4 ? 4 : 16;
    return l.firstWhere((a) => a.address.length == len, orElse: () => l.first);
  }

  void _drop(int now) =>
      _held.removeWhere((_, h) => h.record.expiry <= now);
}
