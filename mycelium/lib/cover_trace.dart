/// S457 HR-2 measurement M-3 (`S457-RCA-HR2-MESSUNG.md` section 4): what the
/// cover stream carried to whom and what it brought in, so one grep follows
/// a moderation object from holder to holder:
///
/// ```
/// TRACE cover named <8 hex> … to <address:port> (<n> ch=3 in the packet)   M-3a
/// TRACE cover whole <8 hex> to <address:port> (round <rest>/<n>)           M-3b
/// TRACE cover whole in <8 hex> from <address:port> kept <bool>             M-3c
/// TRACE cover entries to <address:port> (<n> own, <m> neighbour(s); mean <s> s)  S459 AVM-2
/// TRACE cover not sent to <address:port>: content 0x<kk> (shell: …)       S462 L10-12
/// TRACE cover counts sent <n> entries <n> piece <n> identifiers <n> …     S459 HR-2N
/// ```
///
/// M-3a is the counterpart of `TRACE durable heard` (`durable_trace.dart`):
/// the FIRST naming of a channel-3 identifier to a target, written only when
/// a packet that went out names one not yet written for that target. M-3b is
/// one line per whole object that went out (`rest` of the current round of
/// `cover_moderation.dart`, `n` objects carried whole), M-3c one per whole
/// object received. The 8 hex are those of `moderation: attest`/`meet`.
///
/// Only the beta network writes ([traceOn]); nothing is sent and nothing is
/// decided here. Every line follows a packet the Poisson clock drew anyway
/// or one that arrived (§5.5 rule 1): no clock, no packet of its own
/// (CLAUDE.md rule 5). The memory per stream is bounded ([_kMemo]).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/cover_stream.dart' show CoverStream;
import 'package:mycelium/cover_stream_content.dart'
    show CoverContent, coverPayloadRead, kContentFill, kContentPiece;
import 'package:mycelium/durable_id.dart' show kChannelModeration;
import 'package:mycelium/trace.dart' show kTraceLinePrefix, traceOn;

const int _kMemo = 1024;

/// M-3a: `<target> <8 hex>` already written, per stream.
final Expando<Set<String>> _named = Expando<Set<String>>('cover-trace-named');

/// M-3b: the whole object the carrier picked for the packet being drawn —
/// its 8 hex and its place in the round — read when that packet went out.
final Expando<(String, int, int)> _picked =
    Expando<(String, int, int)>('cover-trace-picked');

String _hex(Uint8List b) =>
    b.take(4).map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String _who(InternetAddress a, int port) => '${a.address}:$port';

/// Carrier (`CoverModeration`): the whole object with key [key] (base64 of
/// its hash, `wholeKey`) was picked for the packet [stream] draws now;
/// [rest] objects are left in the round of [n]. Writes nothing.
void coverTracePicked(CoverStream stream, String key, int rest, int n) {
  if (!traceOn) return;
  _picked[stream] = (_hex(base64Decode(key)), rest, n);
}

/// Stream: [payload] was drawn for [target] and [went] out — M-3a for the
/// channel-3 identifiers it names, M-3b for a whole object. S462 L10-12
/// measurement: a drawn packet with content that did NOT go out (`shell.dart`
/// `_send`: no key towards [target] yet — a handshake starts —, the shell
/// closed, or the socket refused) writes `TRACE cover not sent to …`; the
/// entries lines carry the mean that applies (8 s W/LAN, 60 s metered,
/// §5.2/§5.3). With these two, a
/// newcomer in the open set that got no `cover entries to` line was either
/// never drawn (no line at all) or drawn without a key (`not sent`).
void coverTraceSent(CoverStream stream, Uint8List payload,
    (InternetAddress, int) target, bool went, void Function(String)? report) {
  if (!traceOn || report == null) return;
  final t = coverPayloadRead(payload);
  if (t == null) return;
  final to = _who(target.$1, target.$2);
  final mean = 'mean ${stream.mean.inSeconds} s';
  if (!went) {
    // Fill is left out: it carries nothing a newcomer waits for.
    if (t.kind != kContentFill) {
      report('${kTraceLinePrefix}cover not sent to $to: content '
          '0x${t.kind.toRadixString(16).padLeft(2, '0')} '
          '(shell: no key yet, closed or socket refused; $mean)');
    }
    return;
  }
  _whileOpen(stream, to, t, report);
  final ids = t.identifiers;
  if (ids != null) {
    final ch3 = [for (final i in ids) if (i.channel == kChannelModeration) _hex(i.hash)];
    final m = _named[stream] ??= <String>{};
    final fresh = [for (final h in ch3) if (!m.contains('$to $h')) h];
    if (fresh.isNotEmpty) {
      if (m.length + fresh.length > _kMemo) m.clear();
      m.addAll([for (final h in fresh) '$to $h']);
      report('${kTraceLinePrefix}cover named ${fresh.join(' ')} to $to '
          '(${ch3.length} ch=3 in the packet)');
    }
  }
  if (t.whole != null) {
    final p = _picked[stream];
    report('${kTraceLinePrefix}cover whole ${p?.$1 ?? '?'} to $to '
        '(round ${p?.$2 ?? '?'}/${p?.$3 ?? '?'})');
    // S459 HR-2N measurement: the stream's counters, once per round of whole
    // objects (the first object of a fresh round, rest = n - 1).
    if (p != null && p.$2 == p.$3 - 1) _counts(stream, p.$3, report);
  }
  // S459 AVM-2: an address-entries packet went out — the one way a node
  // without a board hands its neighbours to a newcomer (§5.5, D-21). The
  // stream sends entries to a target only when they changed for it
  // (`cover_stream.dart` draw), so this is one line per target and change.
  final e = t.entries;
  if (e != null && !e.isEmpty) {
    report('${kTraceLinePrefix}cover entries to $to '
        '(${e.own.length} own, ${e.neighbours.length} neighbour(s); $mean)');
  }
}

/// S459 HR-2N measurement (`S459-RCA-HR2-NEU.md` 4, `S459-RCA-LAUF3-HR2.md`
/// 4): what the stream drew since its start — why a holder names its
/// channel-3 identifiers so seldom next to its whole objects. [carried] is the
/// number of whole objects of the round that starts. Called once per round
/// (above), so a node without whole objects writes none and the line never
/// stands alone in idle. [CoverStream.sent] counts this packet only after
/// [CoverStream.onSent], hence `+ 1`; the other counters already hold it.
void _counts(CoverStream s, int carried, void Function(String) report) {
  report('${kTraceLinePrefix}cover counts sent ${s.sent + 1} '
      'entries ${s.sentEntries} piece ${s.sentPiece} '
      'identifiers ${s.sentIdentifiers} whole ${s.sentWhole} '
      'fill ${s.sentFill} skipped ${s.skipped} '
      'pieceObjects ${s.pieceObjects?.call() ?? '-'} '
      'identifiersOn ${s.nextIdentifiers != null} carried $carried');
}

/// S469 L-21B02 measurement M-3 (`S469-RCA-LINUX.md`): per target, how many
/// packets of each content went to it while it stood in the open set —
/// written ONCE when it is no longer there, seen at the next packet the
/// stream sends. The line follows a change of the open set (an edge,
/// §11.8.8), never a clock; a target that never leaves writes none.
final Expando<Map<String, Map<String, int>>> _perTarget =
    Expando<Map<String, Map<String, int>>>('cover-trace-per-target');

void _whileOpen(CoverStream stream, String to, CoverContent t,
    void Function(String) report) {
  final m = _perTarget[stream] ??= {};
  final open = {for (final n in stream.openSet) _who(n.$1, n.$2)};
  for (final k in [for (final k in m.keys) if (!open.contains(k)) k]) {
    final c = m.remove(k)!;
    report('${kTraceLinePrefix}cover to $k while in the open set: '
        '${[for (final e in c.entries) '${e.key} ${e.value}'].join(', ')}');
  }
  final what = t.entries != null
      ? 'entries'
      : t.identifiers != null
          ? 'identifiers'
          : t.whole != null
              ? 'whole'
              : t.kind == kContentPiece
                  ? 'piece'
                  : t.kind == kContentFill
                      ? 'fill'
                      : '0x${t.kind.toRadixString(16).padLeft(2, '0')}';
  final c = m[to] ??= {};
  c[what] = (c[what] ?? 0) + 1;
}

/// Carrier: a whole object came in from [from]; [key] gives its key
/// (`wholeKey`, asked only when the line is written), [kept] whether the
/// application kept it.
void coverTraceWholeIn(String Function() key, InternetAddress from, int fromPort,
    bool kept, void Function(String)? report) {
  if (!traceOn || report == null) return;
  report('${kTraceLinePrefix}cover whole in ${_hex(base64Decode(key()))} '
      'from ${_who(from, fromPort)} kept $kept');
}
