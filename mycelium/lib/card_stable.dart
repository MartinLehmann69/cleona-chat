/// The stable nodes behind an invitation line — the suffix `.a` (V4.2 §11.7
/// "Once stable nodes of our own exist, their addresses travel in the
/// invitation data instead of or alongside the relays"; S457 E-17, B-F1 a,
/// stage 1 of `berichte/S457-VORLAGE-443-NOSTR.md`).
///
/// ── WHERE IT STANDS ───────────────────────────────────────────────────────
///
/// ```
/// cleona:N:<card ‖ crc>.<key suffix 46>[.s[.p]].a<base64url(head ‖ entries ‖ crc16)>
/// ```
/// Behind everything the 4.2.8, 4.2.9 and 4.2.10 readers look at
/// (`card_text_key.dart` at `v4.2.8-beta`, `v4.2.9-beta`, `v4.2.10-beta`):
/// their line pattern `cleona:([12]):([A-Za-z0-9_-]+)` ends at the first
/// `.`; their key pattern takes 46 characters and demands no further
/// base64url character behind them; 4.2.10's `.s` and `.s.p` patterns demand
/// the same behind the letter. A `.a` therefore leaves the key, `.s` and `.p`
/// as those releases read them, and they never see it
/// (`test/smoke_card_stable.dart` checks it against the patterns of the tags).
/// QR code and NFC carry the packed card alone and stay unchanged: their
/// readers reject every further byte (§15.6, CLAUDE.md "Linien").
///
/// ── CONTENT ───────────────────────────────────────────────────────────────
///
/// * head (1 B): bits 0–1 the count (1–3), bit 4+i "entry i holds address
///   records" (§11.9a stage 2a) — the reader asks a lookup or a directory
///   question only of an entry whose bit is set, because only such a node
///   showed the capability to the issuer;
/// * per entry: type (1) + address (4/16) + port (2), the card's codec;
/// * CRC-16 over the packed card, head and entries (little endian) — it binds
///   the suffix to exactly this invitation, like the key suffix. A damaged
///   or foreign suffix leaves the card without stable nodes, never without
///   the card.
///
/// At most 1 + 3 × 19 + 2 = 60 B, 80 characters.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/card.dart';

/// At most this many stable nodes stand behind a line (S457, the draft).
const int kStableAtMost = 3;

/// The letter of the suffix.
const String kStableMark = '.a';

/// One stable node as a line names it: its address, and whether it showed
/// the issuer that it holds address records (§11.9a).
typedef StableNode = ({CardAddress address, bool holds});

final Expando<List<StableNode>> _stable = Expando('line shows .a');

final _suffix =
    RegExp(r'^(?:\.s)?(?:\.p)?\.a([A-Za-z0-9_-]+)(?![A-Za-z0-9_-])');

/// The stable nodes the line [k] came from (or goes into) names.
List<StableNode> cardStableNodes(Card k) => _stable[k] ?? const [];

/// [k] naming [nodes] behind its line (at most [kStableAtMost]); the card's
/// bytes stay the same.
Card cardShowingStable(Card k, List<StableNode> nodes) {
  _stable[k] = nodes.isEmpty
      ? null
      : List.unmodifiable(nodes.take(kStableAtMost));
  return k;
}

Uint8List _body(List<StableNode> nodes) {
  var head = nodes.length;
  for (var i = 0; i < nodes.length; i++) {
    if (nodes[i].holds) head |= 0x10 << i;
  }
  final b = BytesBuilder()..addByte(head);
  for (final n in nodes) {
    addressWrite(b, n.address);
  }
  return b.toBytes();
}

/// The suffix for [k] — `''` when it names no stable node.
String stableSuffix(Card k, int Function(Uint8List) crc) {
  final nodes = cardStableNodes(k);
  if (nodes.isEmpty) return '';
  final body = _body(nodes);
  final c = crc(Uint8List.fromList([...k.pack(), ...body]));
  final text = base64Url
      .encode([...body, c & 0xFF, (c >> 8) & 0xFF]).replaceAll('=', '');
  return '$kStableMark$text';
}

/// [card] naming the stable nodes of the suffix that stands at the start of
/// [rest] (behind the key suffix, `.s` and `.p`), when its checksum fits this
/// card; otherwise [card] unchanged.
Card stableRead(String rest, Card card, int Function(Uint8List) crc) {
  final m = _suffix.firstMatch(rest);
  if (m == null) return card;
  final text = m.group(1)!;
  final Uint8List raw;
  try {
    raw = base64Url.decode(base64Url.normalize(text));
  } on FormatException {
    return card;
  }
  if (raw.length < 3) return card;
  final body = Uint8List.sublistView(raw, 0, raw.length - 2);
  final got = raw[raw.length - 2] | (raw[raw.length - 1] << 8);
  if (crc(Uint8List.fromList([...card.pack(), ...body])) != got) return card;
  final head = body[0];
  final count = head & 0x03;
  if (count == 0 || head & 0x8C != 0) return card;
  var i = 1;
  Uint8List read(int n) {
    if (i + n > body.length) throw CardFormatError('stable nodes too short');
    return Uint8List.fromList(Uint8List.sublistView(body, i, i += n));
  }

  try {
    final nodes = <StableNode>[
      for (var j = 0; j < count; j++)
        (address: addressRead(read, 'stable node ${j + 1}'),
            holds: head & (0x10 << j) != 0),
    ];
    if (i != body.length) return card;
    return cardShowingStable(card, nodes);
  } on CardFormatError {
    return card;
  }
}
