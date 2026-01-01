/// S426 AVM-M1 measurement (AVM 35.05, `berichte/S426-RCA-AVM3505-MESSUNG.md`
/// §4), used only with tracing on. A counterpart's packet opened under no
/// key this node holds — why was its key gone? Three candidates, which the
/// log alone did not tell apart: K1 this node replaced the key by a new
/// handshake ([linkPut]), K2 the cap dropped it ([capLinks]), K3 the
/// counterpart changed its key itself. The last replaced or dropped receive
/// keys are kept (at most [kKeyHistoryAtMost]); a packet that opens under
/// none of the held keys is tried under them. It is NOT read — the line
/// only says which key it opens under: a replaced one is K1, a dropped one
/// K2, none of them points to K3. Nothing changes on the wire (rule 5).
///
/// S431 L6C-1F05 measurement (`berichte/S431-RCA-L6C-1F05.md` §4/§5, owner
/// S431 E-50), same history: a key `Shell.renewIfSilent` dropped for a new
/// handshake is kept as well ([renewed]), and every packet that opens under
/// it is reported — at most [kRenewalLinesAtMost] — with the milliseconds
/// since the drop and which part of which transmission it carries, so the
/// parts that arrived after the drop can be counted against the sender's
/// `split out transmission … N part(s)`. Not read either.
///
/// Cost, named: up to [kKeyHistoryAtMost] trial opens (one AEAD check each,
/// as `roamOpen`) per packet that opens under no held key, only with
/// tracing on; at most [kRenewalLinesAtMost] lines per renewed link.
library;

import 'dart:typed_data';

import 'package:mycelium/shell_link.dart' show Link;
import 'package:mycelium/shell_start.dart' show unpack;
import 'package:mycelium/split.dart' show kHeader;
import 'package:mycelium/split_missing.dart' show kSentinelMissingRequest;
import 'package:mycelium/trace.dart' show hexShort, kindName, packetDescribe;

const int kKeyHistoryAtMost = 64;

/// Lines per key dropped for a renewal (S431 L6C-1F05): two transmissions
/// of one envelope (~8 parts each).
const int kRenewalLinesAtMost = 16;

/// One kept receive key. [renewedAt] set: dropped by `Shell.renewIfSilent`.
class _Kept {
  _Kept(this.key, this.how, this.tag, this.renewedAt);
  final Uint8List key;
  final String how;
  final String tag;
  final DateTime? renewedAt;
  int lines = 0;
}

class KeyHistory {
  KeyHistory(this._now);
  final DateTime Function() _now;
  final List<_Kept> _gone = [];

  /// S427 AVM-K1 (`berichte/S427-RCA-AVM3505-K1.md` §4): when and how each
  /// link was set up, so a replacement can say how old the replaced one was.
  final Expando<(DateTime, String, String)> _born = Expando();

  /// [n] was set up under [w] as [how]; returns the trace line of the set-up.
  String setUp(Link n, String w, String how) {
    _born[n] = (_now(), w, how);
    return 'TRACE shell link to $w set up as $how';
  }

  String _age(Link old, DateTime now) {
    final b = _born[old];
    return b == null
        ? 'set up before the measurement'
        : 'set up ${now.difference(b.$1).inMilliseconds} ms before under ${b.$2} as ${b.$3}';
  }

  /// [old] gave way to the link set up as [how] (caller/callee); it stood
  /// under [at]. [running]: addresses of [at] under which a handshake still
  /// runs — a second handshake of the same counterpart under another
  /// address (explanation (ii) of S427 AVM-K1). Returns the trace line.
  String replaced(Link old, List<String> at, String how,
      [List<String> running = const []]) {
    final age = _age(old, _now());
    return _keep(old,
        'replaced at ${_now().toIso8601String()} under ${at.join(', ')} by a link set up as $how '
        '(the replaced link: $age; handshake running under: '
        '${running.isEmpty ? 'none' : running.join(', ')})');
  }

  /// The cap dropped [old] under [w]; [elsewhere]: the same key still
  /// stands under another address. Returns the trace line.
  String dropped(String w, Link old, bool elsewhere) => _keep(old,
      'dropped by the cap at ${_now().toIso8601String()} under $w'
      '${elsewhere ? ' (still held under another address)' : ''}');

  /// S431 L6C-1F05: `Shell.renewIfSilent` dropped [old] under [w] (and
  /// every other address it stood under) for a new handshake before a
  /// request. Returns the trace line.
  String renewed(String w, Link old) {
    final now = _now();
    final tag = 'dropped for a renewal at ${now.toIso8601String()} under $w';
    return _keep(
        old,
        '$tag (the dropped link: ${_age(old, now)}; last heard '
        '${now.difference(old.heard).inMilliseconds} ms before)',
        tag: tag,
        renewedAt: now);
  }

  String _keep(Link old, String how, {String? tag, DateTime? renewedAt}) {
    if (_gone.length >= kKeyHistoryAtMost) _gone.removeAt(0);
    _gone.add(_Kept(old.receiveKey, how, tag ?? how, renewedAt));
    return 'TRACE shell key $how';
  }

  /// [p] from [w] opened under no held key: if it opens under a kept one,
  /// [say] gets one line naming the key and what the packet carries. No
  /// line: under none of them (K3, or a foreign flight 1). A replaced or
  /// dropped key gives a line for its first packet and then for every
  /// non-empty one (S449 M-1), a key dropped for a renewal for every packet;
  /// either up to [kRenewalLinesAtMost], then it leaves; [standing]/[running]:
  /// a link stands under [w] now / a handshake to [w] runs (S431 L6C-1F05).
  void match(Uint8List p, String w, void Function(String) say,
      {bool standing = false, bool running = false}) {
    for (var i = _gone.length - 1; i >= 0; i--) {
      final k = _gone[i];
      final content = unpack(p, k.key);
      if (content == null) continue;
      final r = k.renewedAt;
      final fate = 'not read, not handed up, taken as a possible half of a handshake; '
          'no copy kept here, a repeat can only come from the sender; '
          'under $w now ${standing ? 'a new link stands' : 'no link'}, '
          '${running ? 'a handshake runs' : 'no handshake runs'}';
      if (r == null) {
        // S449 M-1 (`berichte/S449-MESSUNG-5K.md`): WHAT is lost under a replaced or dropped key —
        // the first packet as before, then every non-empty one (cover is empty), up to the bound.
        if (k.lines > 0 && content.isEmpty) return;
        k.lines++;
        say('TRACE shell packet from $w opens under the key ${k.how} '
            '(${k.lines} of at most $kRenewalLinesAtMost): ${shellPart(content)} — $fate');
        if (k.lines >= kRenewalLinesAtMost) _gone.removeAt(i);
        return;
      }
      k.lines++;
      say('TRACE shell packet from $w opens under the key ${k.tag}, '
          '${_now().difference(r).inMilliseconds} ms after the drop '
          '(${k.lines} of at most $kRenewalLinesAtMost): ${shellPart(content)} — $fate');
      if (k.lines >= kRenewalLinesAtMost) _gone.removeAt(i);
      return;
    }
  }
}

/// The content of a shell as the splitter reads it (header in `split.dart`):
/// which part of which transmission — the handle `hexShort` of the
/// identifier, as in the sender's `split out transmission …` — and the kind
/// on a first part. Reads a line, decides nothing.
String shellPart(Uint8List c) {
  if (c.isEmpty) return 'empty (cover)';
  if (c.length < kHeader) return '${c.length} B, shorter than a split header';
  final bd = ByteData.sublistView(c);
  final count = bd.getUint16(8, Endian.little);
  final no = bd.getUint16(10, Endian.little);
  final t = 'transmission ${hexShort(c)}';
  if (no == kSentinelMissingRequest) {
    return count == 0 ? 'end mark of $t' : 're-request of $count part(s) of $t';
  }
  final body = Uint8List.sublistView(c, kHeader);
  final kind = no != 0 || body.isEmpty
      ? ''
      : count == 1
          ? ': ${packetDescribe(body)}'
          : ', first bytes ${kindName(body[0])}';
  return '$t part ${no + 1} of $count, ${c.length} B$kind';
}
