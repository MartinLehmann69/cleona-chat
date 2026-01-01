/// The measures of the shell — deadlines, caps, and what a key carries
/// with it.
///
/// Its own file because `shell.dart` must not exceed the line budget of 400
/// (mycelium/README.md rule 2) and because the justification
/// of a deadline is longer than its line. Whoever changes a number reads
/// here what it costs.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/shell_start.dart' show Start;
import 'package:mycelium/silence.dart' show kSendingsAtMost;
import 'package:mycelium/trace.dart' show traceOn;
import 'package:mycelium/wire.dart' show PacketRoute;

/// How long flight 2 is waited for before flight 1 is repeated — the answer
/// wait of §11.6. No clock: the timer exists only while a handshake is
/// running, and is not set anew after the last attempt (§1.2).
const Duration kAnswerDeadline = Duration(milliseconds: 800);

/// Flight 1 is a packet that expects an answer: it and its repeats
/// (§11.3a, `silence.dart`), then that address has failed and the waiting
/// packets drop. A failure is not an error of delivery — the ladder has
/// three further steps (§7.1).
const int kAttempts = kSendingsAtMost;

/// How a handshake the shell held packets for ended (§20.2 "packets waiting
/// for a link"): [unreachable] `false` — it completed and they left;
/// `true` — the neighbour did not answer and all of them dropped.
///
/// There is no count bound on the waiting packets and nothing is displaced
/// (D-41 as amended, S399 step 2): the bound is what the flow of §11.3 lets
/// through — at most one transmission of two or more parts per hop, plus
/// single parts —, and only while the handshake runs, four answer deadlines
/// at most. Until S399 a queue of 32 displaced the rest of a large
/// transmission (measured: 335 of 367 parts, `smoke_burst_loss`).
typedef HopEnd = void Function(InternetAddress target, int targetPort, bool unreachable);

/// A handshake towards [target]:[targetPort] got no answer to flight 1 and
/// its repeats ([kAttempts]): that address has failed (V4.2 §11.3a,
/// `Silence.failedAddress`). A one-shot start (cover, fresh start) is not
/// repeated — §11.6 forbids the amplification — and so declares nothing:
/// a single packet without an answer is no failure (§11.3a). A cover draw
/// towards a dead neighbour is a real sending's business: the first real
/// packet to it starts a handshake with repeats (S404-6, S404-7).
///
/// One case is no silence but proof, and it declares for every start,
/// one-shot or not, at once: the own flight 1 came back (`startOf` in
/// `shell_start.dart`) — that address is this node (S407-SHELLSELF).
typedef Silent = void Function(InternetAddress target, int targetPort);

/// Maximum number of held links. Above the neighbour number (§11.8: 32), because
/// the ladder also sends to counterparts that are not neighbours.
const int kLinksAtMost = 64;

/// This long without a RECEIVED packet, then a link counts as expired and
/// the next send builds a new one.
///
/// **Why this must exist.** If the counterpart restarts, it has lost the
/// key while we still hold it. It cannot open our packets
/// and discards them silently — and it cannot tell us:
/// an answer „I do not know that" would be a packet that anyone with a
/// forged sender address could trigger, and thus an
/// amplifier. Without this deadline the route would stay mute forever without
/// either side noticing — the worst kind of error.
///
/// **What it no longer does (S398, OP-29, V4.2 §11.6).** Until S398 every
/// packet — cover and keep-alive included — checked the deadline, so a
/// neighbour that never sends anything back cost a handshake every
/// ≈ 130 s even in idle (≈ 2.3 MB/day, in no budget). Cover and
/// keep-alive now go out under the existing key and never renew
/// (F29-A); a restarted counterpart notices them itself (two unreadable
/// packets, [kFreshStartLock]). There is no timer: the deadline is
/// checked when sending real traffic (§1.2).
///
/// The usual way back is faster than the deadline: a newly started
/// counterpart sends in turn, and its flight 1 REPLACES our link
/// immediately.
const Duration kLinkSilence = Duration(seconds: 120);


/// After two non-matching packets from someone for whom no
/// key stands, THIS side starts a handshake.
///
/// **Why the recipient must act.** After a restart the other side holds
/// our old key and we none at all. We cannot open its
/// packets, and we cannot tell it that — an answer
/// „I do not know that" could be triggered with a forged sender. So
/// we start ourselves. Two packets in, two packets out: the
/// ratio is 1, so there is no amplification. A SINGLE
/// unknown packet therefore stays unanswered — otherwise it would be 1 to 2.
const Duration kFreshStartLock = Duration(seconds: 10);

/// What the shell keeps of the packets from ONE address that it could
/// neither open nor take as the answer to its own handshake (S401).
///
/// [last] is the most recent one — the half a foreign flight 1 may still
/// complete. It is ALWAYS the most recent: until S401 a kept packet that
/// did not fit the next one took that next one down with it. A single
/// leftover — a late packet under a key this side no longer holds — then met
/// part A of the counterpart's next flight 1, both were dropped, part B
/// stayed alone, and the handshake of a restarted counterpart was lost
/// together with everything it still owed (measured on lane 3: a holder
/// restarted, and a recipient that had kept one such packet since its own
/// restart never reached it again; `test/smoke_shell_stray_packet.dart`).
///
/// [first] counts for [kFreshStartLock]: `true` while ONE packet that fitted
/// nothing waits for a second. Every second one starts — the ratio stays 1.
class Unclear {
  Uint8List? last;
  bool first = false;
}

/// For this many sender addresses the shell keeps an [Unclear] — one packet
/// of 1200 B each, 76 800 B in all (V4.2 §20.2: every buffer has a declared
/// limit and a declared behaviour when it is reached).
///
/// **Why this must exist.** Until S403 an entry left only when its packet
/// found its counterpart piece; every other address that ever sent one
/// packet of shell size kept 1200 B until the shell closed. Anyone can send
/// such packets, under any sender address.
///
/// **Why this number.** An entry is the first step towards a link with that
/// address: half of its flight 1, or the first of the two unreadable packets
/// after which this side starts itself ([kFreshStartLock]). The shell holds
/// at most [kLinksAtMost] links — a restart loses at most that many keys,
/// and more first steps than links it can hold serve nobody.
///
/// **How long an entry is needed.** The two parts of a flight 1 leave in
/// one call, so the second arrives right behind the first; if one is lost,
/// the counterpart sends BOTH again after [kAnswerDeadline]. A kept packet
/// older than that completes nothing any more.
///
/// **At the bound** the address whose packet was kept longest ago goes
/// ([unclearFor]) — evicting, not refusing (§20.2): a full store that took
/// nothing new would let one burst of forged addresses stop every later
/// handshake. The price, named: a half pushed out between the two parts of
/// its flight 1 costs that attempt, which the counterpart repeats; that
/// takes [kUnclearAtMost] packets from other addresses between two packets
/// that left together.
const int kUnclearAtMost = kLinksAtMost;

/// The entry of [w] in [unclear], made the most recent one; the least
/// recently touched entries beyond [kUnclearAtMost] go. Here and not in
/// `shell.dart` for the line budget (mycelium/README.md rule 2).
Unclear unclearFor(Map<String, Unclear> unclear, String w) {
  final u = unclear.remove(w) ?? Unclear();
  unclear[w] = u; // a map keeps insertion order: the first key is the oldest
  while (unclear.length > kUnclearAtMost) {
    unclear.remove(unclear.keys.first);
  }
  return u;
}

/// Silence of the counterpart after which the first real single-packet
/// sending gets ONE empty sealed packet behind it (F28-1, S398; V4.2
/// §11.6, budget line in §5.6).
///
/// **Why.** A restarted counterpart answers only two unreadable packets
/// ([kFreshStartLock]); a single one — a bundle request, a board question,
/// a small post box packet — stays unanswered and is lost (W-a, S398: 3 of
/// 7 runs). With the companion it holds two and starts itself. A healthy
/// counterpart opens it as an empty packet, i.e. as cover (§5.1).
///
/// **What it costs, named.** +1 packet (1200 B) per single-packet sending
/// to a counterpart silent for more than 2 s, at most once until it is
/// heard again ([Link.companionSpent]); nothing behind a multi-packet
/// sending (two or more real packets in one event-loop turn already make
/// two), nothing in idle, no clock — `Timer.run` only ends the turn.
const Duration kCompanionAfter = Duration(seconds: 2);

/// Maximum number of simultaneously running handshakes that do NOT stem from a
/// send wish. A cap against a sender who wants to force computing work with forged
/// addresses.
const int kFreshStartConcurrent = 8;

class Link {
  final Uint8List sendKey;
  final Uint8List receiveKey;

  /// When a packet last arrived UNDER THIS KEY. Only that
  /// counts: that we have sent says nothing about whether the
  /// counterpart still has the key.
  DateTime heard;

  /// When it was last used — only for the cap.
  DateTime last;

  /// When a REAL packet last went out under this key — the own sending
  /// pause of [renewDue]. Cover and keep-alive do not count (S406 V-1):
  /// own sending says nothing about whether the counterpart lives.
  DateTime lastReal;

  /// The companion of the current silence is used up (sent, or not needed
  /// because a second real packet followed). Reset when a packet is heard.
  bool companionSpent = false;

  /// A companion waits for the end of this event-loop turn.
  bool companionPending = false;

  /// The diagnostic line "does not open under the key that stands there" was
  /// written for this key (D-92 A.5): once per key, not per packet — without
  /// it "nothing arrived" and "all arrived, nothing opened" look the same
  /// (S412 measurement E-2).
  bool unopenedSaid = false;

  /// `true` the first time only — then [unopenedSaid] is set.
  bool unopenedFirst() => !unopenedSaid && (unopenedSaid = true);

  /// V4.2 §11.8.7 "The replaced key still opens" (D-163): the receive key of
  /// the link the handshake of this one replaced, with the time that link
  /// was last heard — at most one (`shell_replaced.dart`). Memory only
  /// (§11.6); `null` from the first packet under [receiveKey] on, and it
  /// leaves with this link.
  (Uint8List, DateTime)? replaced;

  /// Address → the link that gave way there to this one without a handshake
  /// (`roamReceive`, `shell_counterpart.dart`): its key still opens packets
  /// from there, because the counterpart seals under it until it has this
  /// node's answer (§11.8.6, §11.8.7). [asked]: the path request of §11.8.6
  /// runs. At most one per address (`keepAside`, `shell_replaced.dart`).
  final Map<String, ({Link link, bool asked})> aside = {};

  /// The order in which this node's links were agreed: of two links of one
  /// counterpart the higher number is the newer (S469 K-2, K-4). A count,
  /// not a time: the clock of the device may be set back.
  final int born = _born++;
  static int _born = 0;

  /// Address → the OLDER link there, under which a packet of this link's
  /// counterpart came although this one stands (`readOlder`,
  /// `shell_counterpart.dart`): both are links of one node. The first
  /// packet under this link puts it there as well ([heardUnder]).
  final Map<String, Link> older = {};

  /// Whether a packet opened under [receiveKey] at an address this link
  /// stands under: the counterpart seals under it ([heardUnder]).
  bool opened = false;

  /// The addresses to which this node's own handshakes still ran when this
  /// link was set up: each sets up its link later here, but possibly earlier
  /// at the counterpart — [born] then says different things at the two ends
  /// (`handshakesCrossed`, `shell_counterpart.dart`).
  final Set<String> beside = {};

  /// The addresses asked under this link whether they are its counterpart's
  /// (`shell_asked.dart`): once per address and link. Leaves with the link.
  final Set<String> asked = {};

  Link(this.sendKey, this.receiveKey, this.heard)
      : last = heard,
        lastReal = heard;
}

/// Called for every real, non-empty packet sent on [l] ([kCompanionAfter]).
/// A second real packet in the same turn cancels a waiting companion;
/// otherwise [sendEmpty] runs once the turn is over. [trace] is told, for a
/// counterpart silent that long, what became of its companion.
void companion(Link l, DateTime now, void Function() sendEmpty,
    {void Function(String line)? trace}) {
  if (trace != null && now.difference(l.heard) > kCompanionAfter) {
    trace('heard ${now.difference(l.heard).inMilliseconds} ms ago under the '
        'link of ${l.born}, companion '
        '${l.companionPending ? 'cancelled by a second packet' : l.companionSpent ? 'spent' : 'follows'}');
  }
  if (l.companionPending) {
    l.companionPending = false;
    return;
  }
  if (l.companionSpent || now.difference(l.heard) <= kCompanionAfter) return;
  l.companionSpent = l.companionPending = true;
  Timer.run(() {
    if (!l.companionPending) return;
    l.companionPending = false;
    sendEmpty();
  });
}

/// Whether a REAL send on [l] must renew the link first (F29-B, S398;
/// V4.2 §11.6: „there is no renewal on silence while real sending
/// continues").
///
/// Only when both hold: nothing heard under the key for [silence], AND an
/// own REAL sending pause longer than [kFreshStartLock]. In a running stream
/// a renewal only held packets back for a round trip and resent up to
/// up to 16 duplicates (the resend buffer, removed S407) (measured .201, S398: every 120.03 s during
/// a 25-MB transfer); a counterpart that restarted meanwhile notices the
/// stream itself — two unreadable packets, and it starts ([kFreshStartLock]).
///
/// Whether the counterpart lives is judged only by what arrives from it
/// ([Link.heard], its cover included). Own cover and keep-alive to it do
/// not count as sending here ([Link.lastReal], S406 V-1; owner 07.10.2026):
/// until S406 they kept the pause short, so a real packet to a dead
/// counterpart that still got cover went out under the dead key — no
/// handshake, no `Shell.onSilent`, and step 3 never handed on (field case
/// 1d.07, `berichte/S406-RCA-E2E4.md` finding 2). They still never renew.
bool renewDue(Link l, DateTime now, Duration silence) =>
    now.difference(l.heard) > silence &&
    now.difference(l.lastReal) > kFreshStartLock;

/// Keeps [links] at [kLinksAtMost]: the least recently used link goes,
/// and [gone] is told its key. Here and not in `shell.dart` for the line
/// budget (mycelium/README.md rule 2). [dropped] (tracing only, S426
/// AVM-M1): the key, its link, and whether that link still stands under
/// another address.
void capLinks(Map<String, Link> links, void Function(String) gone,
    [void Function(String w, Link l, bool elsewhere)? dropped]) {
  while (links.length > kLinksAtMost) {
    var oldest = links.keys.first;
    for (final e in links.entries) {
      if (e.value.last.isBefore(links[oldest]!.last)) oldest = e.key;
    }
    final l = links.remove(oldest)!;
    gone(oldest);
    dropped?.call(oldest, l, links.values.any((v) => identical(v, l)));
  }
}

/// The key of a peer in the shell's maps. Out of `shell.dart` for the line
/// budget when the layer diagnosis came in (S405, proposal D) — unchanged.
String shellWho(InternetAddress a, int port) => '${a.address}:$port';

/// Flight 1 of a handshake: part A and part B to [target] (`shell.dart`
/// `_start`, `_deadline`). Moved out of `shell.dart` unchanged (S405).
///
/// S424 M-5: counts the parts the socket did not take and, only then, writes
/// ONE TRACE line for this attempt — the measurement HB-2 lacks ("did the
/// handshake leave at all?"). A handshake runs only for a send wish or a
/// fresh start, never in idle; nothing changes in what is sent.
void flight1(PacketRoute bottom, Start b, InternetAddress target, int targetPort,
    void Function(String) report) {
  final notTaken = (bottom.send(b.partA, target, targetPort) ? 0 : 1) +
      (bottom.send(b.partB, target, targetPort) ? 0 : 1);
  if (traceOn && notTaken > 0) {
    report('TRACE shell flight 1 to ${shellWho(target, targetPort)}: '
        '$notTaken of 2 part(s) not taken by the socket (§11.1)');
  }
}
