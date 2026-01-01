/// The addresses this node removed because a use failed — a request and its
/// repeats stayed unanswered (§11.3a, §11.8.5) — and when.
///
/// §5.5 and §11.9 say a hint that does not answer "is dropped by whoever
/// tries it". Without this memory the next hint with the SAME, older
/// information re-admitted it as a new neighbour — and since the removal
/// itself starts the refill, which reads the external records again
/// (§11.8, §11.9), removal, refill, re-admission and the next collection
/// round formed a loop that ran in idle once per refill interval (D-9;
/// measured on a test node and the bootstrap, `berichte/S406-VORLAGE-ABHOLRUNDEN.md`).
///
/// A removed address returns until the next network change only with its
/// OWN answer — the answer to the one `0x40` request of §11.8.6
/// (`Readiness.returned`) or to the own neighbour call (§11.8.4) — no
/// score, no probation, no waiting time. A confirmation by another node —
/// board, address entry in cover, external record — does not bring it back,
/// however new: it says that the OTHER node reaches the address, not this
/// one (§11.8.4; S462 VR-2, owner E-3 F-5 a). A hint that carries no time
/// — the address in an invitation, a foreign call — does not either
/// (S407-LB-P7, C-8). The one check is `neighbourAdd`. Memory only, bounded
/// (§20.2); a network change clears it (§11.8: remembered addresses are
/// re-attempted once).
library;

import 'dart:io';

class DroppedAddresses {
  /// At most this many removals are remembered; the oldest gives way.
  /// §11.8.6 remembers a removal until the next network change and names no
  /// number; the bound only keeps a flood of dead hints finite (§20.2).
  /// Measured (S469 T-1): up to 210 at once on a lab node, 522 addresses
  /// tried by a phone in one day. With 64, forgotten ones came back as new.
  static const int atMost = 1024;

  /// `address:port` -> when it was removed, oldest first.
  final Map<String, DateTime> _at = {};

  /// S451 OL-1 measurement (§11.8.10): log only, wired by `Node`.
  void Function(String)? report;

  /// [a]:[port] was removed at [when]: its request and repeats stayed
  /// unanswered (§11.3a).
  void dropped(InternetAddress a, int port, DateTime when) {
    final k = _key(a, port);
    _at.remove(k); // re-inserted: it is the newest now
    _at[k] = when;
    report?.call('removal memory: $k entered (§11.8.10)');
    while (_at.length > atMost) {
      _at.remove(_at.keys.first);
    }
  }

  /// When [a]:[port] was removed, or `null` if it is not remembered.
  DateTime? removedAt(InternetAddress a, int port) => _at[_key(a, port)];

  /// For the log (S451 OL-1): whether `address:port` [k] is remembered.
  String memo(String k) => _at.containsKey(k) ? 'yes' : 'no';

  /// True when [a]:[port] was removed and [confirmedAt] says nothing newer
  /// than the removal — for the log of `neighbourAdd`, which admits a
  /// removed address only with its own answer, newer or not.
  bool stale(InternetAddress a, int port, DateTime confirmedAt) {
    final at = _at[_key(a, port)];
    return at != null && !confirmedAt.isAfter(at);
  }

  /// [a]:[port] is in the list again — it is no longer "removed".
  void forget(InternetAddress a, int port) => _at.remove(_key(a, port));

  /// Network change or stop (§11.8).
  void clear() => _at.clear();

  int get length => _at.length;

  /// `address:port` -> when it was removed, oldest first — for diagnostics.
  Iterable<MapEntry<String, DateTime>> get entries => _at.entries;

  static String _key(InternetAddress a, int port) => '${a.address}:$port';
}
