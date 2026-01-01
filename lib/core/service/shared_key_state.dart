// What a device holds of a group or channel on the shared key (v4_2
// §16.2.5): the generations it reads, the position it posts at, its keepers,
// its author keys, and what it has collected or refused under each channel
// value. Pure data with its JSON form — the service keeps one per group or
// channel in the store area [kSharedKeyArea] (`cleona_service_shared_key.dart`),
// inside the encrypted message store (§4.5.3, §21.4.2).
//
// Forward secrecy, honestly (§16.2.1): a device keeps the day and step keys
// of the last 7 UTC days ([kKeepDays]) and deletes older ones ([prune]); it
// never holds anything that derives backward.

import 'dart:typed_data';

import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/channel_chain.dart' as chain;

const String kSharedKeyArea = 'shared_key';

/// Posts whose placing has not reached two keepers (§16.2.5 "Delivery
/// state"): deposited again at the edges of §8.2 (§9.3).
const String kSharedKeyOutArea = 'shared_key_out';

/// Capability notices received (UserID → bits and class) and sent (UserID →
/// the value last sent), §16.2.5 "Mixed operation within 4.2".
const String kCapabilityArea = 'capabilities';
const String kCapabilitySentArea = 'capability_sent';

/// Capability bits of the notice (§16.2.5 "Mixed operation within 4.2").
const int kCapMemberList = 1;
const int kCapSharedKey = 2;
/// §16.2.2 (S407 group profile): reads a change of name, description and
/// image of a group or private channel (`ChatConfigUpdate.profile`).
const int kCapGroupProfile = 4;
/// §18.1.5 (S439): keeps a full calendar copy for a contact — holders are
/// chosen only among contacts that showed it.
const int kCapCalendarCopy = 8;
/// §16.2.5 steps 1 and 5, §16.3 "Posting" (S446 K8b): takes a post of a
/// public channel signed by its certified author key alone. A 4.2.8/4.2.9
/// device shows [kCapSharedKey] but checks every post against the identity
/// key; in a public channel the owner serves on the shared key only a
/// member that shows this bit too, every other one on pairwise legs.
const int kCapPublicChannel = 16;
/// §4.4.3, §4.5.4 "Within 4.2", §16.2.5 (D-161): signs its key changes — KEM
/// part, day keys, batches only under a hybrid signature. Counts only from a
/// SIGNED notice and is never cleared; it is kept by mycelium per contact and
/// group pair (`MailboxInbound.keyChangesSignedShown`). Shown since the sender
/// side signs (N-2 package G-B, `envelope_key_signature.dart`): to a peer with
/// the bit its KEM generation and day keys go under a key signature, and the
/// notice itself goes in the signed form (`_myceliumFrameSend` caller).
const int kCapSignedKeyChanges = 64;
/// §4.6 "Within 4.2" (U-0 P6): reads one-time prekeys — the forms with a
/// selector and a batch behind the list (`mycelium/lib/prekey_capability.dart`).
/// Shown by an identity with one device, and by one with more only while
/// every other own device has sent a Type 15 (§14.3 "Capability",
/// [capsShownBy]). 4.2.8/4.2.9 pass the bit over and never send a Type 15.
const int kCapPrekeys = 32;
/// §18.4.2 option B (S457 E-12, E-17): reads and fills the vote box of an
/// anonymous group poll. A poll gets a box only when every member showed it;
/// 4.2.8–4.2.10 pass the bit over.
const int kCapVoteBox = 128;
/// §11.6a (D-176 (1), S457 E-34): reads the door list of a private door
/// (`MT_PRIVATE_DOOR`, `mycelium/lib/door_for_contacts.dart`) — a door whose user
/// made it private sends its entries only to chosen contacts that showed
/// it. Shown by every device, a phone included (a phone is never a door but
/// knocks at one). 4.2.8–4.2.10 never show it (their `kCapsBuilt` ends at
/// 64) and pass it over.
const int kCapPrivateDoor = 256;
/// §16.2.5 "Keepers" (S459 E-11, FS-1 a / E-21): "keeps now" — shown by a
/// device while it keeps (a desktop: evidenced reachability, §11.8a; a phone:
/// an address family found open, not in data-saving mode on a metered link),
/// and only in a notice to an owner or admin of a group or channel it belongs
/// to. The owner takes a phone only with it, and a desktop that shows
/// [kCapPrivateDoor] (4.2.11 on) only with it; a desktop without
/// [kCapPrivateDoor] (4.2.8–4.2.10) by its class. Not in [kCapsBuilt]: it
/// follows the reachability, not the build. 4.2.8–4.2.10 pass it over.
const int kCapKeeper = 512;
/// §11.6a (D-176 (2), S461 E-20/E-24): reads the WebRTC door list of a
/// private door (`MT_PRIVATE_WEBRTC_DOOR`, 219,
/// `mycelium/lib/webrtc_door_for_contacts.dart`) — a type of its own beside 218,
/// because a 4.2.11 reader of 218 drops a list with an entry it does not
/// know. Shown by every device, a phone included (it knocks). 4.2.8–4.2.11
/// never show it and pass it over.
const int kCapPrivateWebrtcDoor = 1024;
/// §9.2 "Within 4.2", §21.5.5 (D-224, D-225): reads the display mark on an
/// acknowledgement. Only a peer that showed it gets the mark, and then no
/// delivery receipt of the application. Shown by an identity with one device,
/// and by one with more only while every other own device named the mark in
/// its last Type 15 (§14.3 "Capability", [capsShownBy]). 4.2.8–4.2.10 pass
/// the bit over and never show it.
const int kCapAckDisplay = 2048;
const int kCapsBuilt = kCapVoteBox |
    kCapAckDisplay |
    kCapPrivateDoor |
    kCapPrivateWebrtcDoor |
    kCapMemberList |
    kCapSharedKey |
    kCapGroupProfile |
    kCapCalendarCopy |
    kCapPublicChannel |
    kCapPrekeys |
    kCapSignedKeyChanges;

/// The bits an identity with [devices] own devices shows (§4.6 "Within
/// 4.2", §14.3 "Capability"): bit 32 with one device, or where
/// [everyStockSent] — every other own device has sent a Type 15; bit 2048 so
/// where [everyDisplayMark] — every other own device named the display mark
/// in its last one.
int capsShownBy(int devices,
        {bool everyStockSent = false, bool everyDisplayMark = false}) =>
    devices <= 1
        ? kCapsBuilt
        : kCapsBuilt &
            ~(everyStockSent ? 0 : kCapPrekeys) &
            ~(everyDisplayMark ? 0 : kCapAckDisplay);

/// Device class of the notice.
const int kClassDesktop = 1;
const int kClassPhone = 2;

/// §16.2.1: on the shared key from 17 members on; back to pairwise legs only
/// at 12 or fewer.
const int kSharedKeyFrom = 17;

/// §16.2.1 (table, "anonymous polls (§18.4)": pairwise "possible", shared
/// key "not possible"), §18.4.3: an anonymous poll needs pairwise legs — on
/// the shared key every post carries the author's signature (§4.4.3), so a
/// vote is attributed. Not possible on the shared key, nor from
/// [kSharedKeyFrom] members on, where the owner switches to it.
bool anonymousPollPossibleFor({required int members, required bool onSharedKey}) =>
    !onSharedKey && members < kSharedKeyFrom;
const int kPairwiseAtMost = 12;

/// At most this many keepers in a list (§16.2.5 "Keepers").
const int kKeepersAtMost = 5;

String _h(Uint8List b) => bytesToHex(b);
Uint8List? _b(Object? s) => s is String && s.isNotEmpty ? hexToBytes(s) : null;

class SharedGeneration {
  final int number;
  final Uint8List id;

  /// `r_g` — only on the device that drew it; never leaves it.
  Uint8List? root;
  final Uint8List keeperKey; // A_g
  final Uint8List generationPk;

  /// `W_g` — owner and admins only.
  Uint8List? generationSeed;

  /// Day keys held, by UTC day.
  final Map<int, Uint8List> dayKeys;

  /// For a day whose day key is not held (the day of a joining): the lowest
  /// step held, `(j, S_g(d, j))`.
  final Map<int, (int, Uint8List)> stepFloor;

  /// The newest `(d, j)` this device knows — where it posts.
  int day;
  int step;

  /// The own author key of this generation and its certificate.
  Uint8List? authorPk;
  Uint8List? authorSk;
  Uint8List? certificate;

  SharedGeneration({
    required this.number,
    required this.id,
    this.root,
    required this.keeperKey,
    required this.generationPk,
    this.generationSeed,
    Map<int, Uint8List>? dayKeys,
    Map<int, (int, Uint8List)>? stepFloor,
    required this.day,
    this.step = 0,
    this.authorPk,
    this.authorSk,
    this.certificate,
  })  : dayKeys = dayKeys ?? {},
        stepFloor = stepFloor ?? {};

  String get key => '$number:${_h(id)}';

  /// `S_g(d, j)`, derived forward from what is held; `null` when only a later
  /// step or day is held (never backward) or nothing of that day.
  Uint8List? stepKey(int d, int j) {
    final floor = stepFloor[d];
    if (floor != null) return chain.stepKeyAt(floor.$2, floor.$1, j);
    final dk = dayKey(d);
    if (dk == null) return null;
    return chain.stepKeyAt(chain.stepKeyFirst(dk), 0, j);
  }

  /// `D_g(d)` from the newest held day key at or before [d].
  Uint8List? dayKey(int d) {
    final held = dayKeys.keys.where((x) => x <= d).toList()..sort();
    if (held.isEmpty) return null;
    return chain.dayKeyAt(dayKeys[held.last]!, held.last, d);
  }

  /// Whether a post at `(d, j)` lies beyond the position — then the position
  /// moves there (a member that sees a later day or step derives forward).
  void seen(int d, int j) {
    if (d > day || (d == day && j > step)) {
      day = d;
      step = j;
    }
  }

  /// The collect key pair of day [d].
  ({Uint8List publicKey, Uint8List secretKey}) collect(int d) =>
      chain.collectPair(keeperKey, d);

  /// The channel value of day [d].
  Uint8List value(int d) =>
      chain.channelValue(collect(d).publicKey, generationPk);

  /// Deletes the keys of days before the last 7 (§16.2.5): the earliest kept
  /// day key is derived forward first, so the window stays readable.
  void prune(int today) {
    final first = today - chain.kKeepDays + 1;
    final older = dayKeys.keys.where((d) => d < first).toList()..sort();
    if (older.isNotEmpty && !dayKeys.containsKey(first)) {
      final k = chain.dayKeyAt(dayKeys[older.last]!, older.last, first);
      if (k != null) dayKeys[first] = k;
    }
    dayKeys.removeWhere((d, _) => d < first);
    stepFloor.removeWhere((d, _) => d < first);
    if (root != null && day < first) root = null;
  }

  /// Whether every key of it is older than the last 7 days.
  bool spent(int today) =>
      dayKeys.isEmpty && stepFloor.isEmpty && day < today - chain.kKeepDays + 1;

  Map<String, dynamic> toJson() => {
        'n': number,
        'id': _h(id),
        if (root != null) 'r': _h(root!),
        'a': _h(keeperKey),
        'pk': _h(generationPk),
        if (generationSeed != null) 'w': _h(generationSeed!),
        'dk': {for (final e in dayKeys.entries) '${e.key}': _h(e.value)},
        'sf': {
          for (final e in stepFloor.entries) '${e.key}': [e.value.$1, _h(e.value.$2)]
        },
        'd': day,
        'j': step,
        if (authorPk != null) 'apk': _h(authorPk!),
        if (authorSk != null) 'ask': _h(authorSk!),
        if (certificate != null) 'cert': _h(certificate!),
      };

  static SharedGeneration fromJson(Map<String, dynamic> j) => SharedGeneration(
        number: j['n'] as int,
        id: hexToBytes(j['id'] as String),
        root: _b(j['r']),
        keeperKey: hexToBytes(j['a'] as String),
        generationPk: hexToBytes(j['pk'] as String),
        generationSeed: _b(j['w']),
        dayKeys: {
          for (final e in (j['dk'] as Map? ?? {}).entries)
            int.parse(e.key as String): hexToBytes(e.value as String)
        },
        stepFloor: {
          for (final e in (j['sf'] as Map? ?? {}).entries)
            int.parse(e.key as String): (
              (e.value as List)[0] as int,
              hexToBytes((e.value as List)[1] as String)
            )
        },
        day: j['d'] as int,
        step: j['j'] as int? ?? 0,
        authorPk: _b(j['apk']),
        authorSk: _b(j['ask']),
        certificate: _b(j['cert']),
      );
}

class SharedKeyState {
  final String gid;

  /// The construction (§16.2.1): `true` on the shared key.
  bool on;

  /// Every generation still readable, by [SharedGeneration.key].
  final Map<String, SharedGeneration> generations;

  /// The generation in force: of two with the same number the smaller
  /// identifier holds (§16.2.5 "Leaving and removal").
  String? holding;

  /// The newest keeper list read, packed addresses in order, and its version.
  List<Uint8List> keepers;
  int keepersVersion;

  /// The members served on the shared key (UserIDs, hex) — every other one
  /// gets pairwise legs.
  Set<String> served;

  /// value hex → entry hashes (hex) held or refused under it (§16.0 root).
  final Map<String, Set<String>> held;

  /// value hex → UTC day of the value (for pruning and the question).
  final Map<String, int> valueDay;

  /// Values whose day is closed: a question after the day's end was "same".
  final Set<String> closed;

  /// Owner and admin: member → key of the generation it was given.
  final Map<String, String> given;

  /// Owner and admin: member → the author key it named (hex).
  final Map<String, String> named;

  /// Deferred inline images: object entry hash → message id.
  final Map<String, String> objects;

  /// A public channel (§16.4 "Reports", S446 K8c): message id of a post
  /// taken, or of an own post placed at the keepers → its evidence-post
  /// reference, the SHA-256 of the sealed entry (hex, 32 B). Its first
  /// 16 bytes are the entry hash a keeper lists
  /// (`0x64`), so a juror fetches exactly the evidence and nothing else.
  /// Kept as long as the entry hash is in [held] — the 7 days a keeper
  /// holds the entry.
  final Map<String, String> postRefs;

  /// Own author key pairs named but not yet certified (public hex → secret
  /// hex): the one named in the acceptance or in the last post.
  final Map<String, String> authorKeys;

  /// A reader of a public channel (§16.3 "A reader takes the reading
  /// material from the entry"): the counter of the directory entry whose
  /// reading material this state holds; `null` for a member, which receives
  /// its keys in 1:1 deliveries.
  int? directoryCounter;

  /// The membership epoch the "back to pairwise legs" delivery named
  /// (§16.2.5 "Size changes"). A key delivery of the same or an earlier
  /// epoch that arrives after it — 1:1 deliveries keep no order — gives its
  /// keys for reading but does not switch the shared key on again (S446,
  /// smoke_large_channel section 11). `0`: none received.
  int pairwiseEpoch;

  SharedKeyState({
    required this.gid,
    this.on = false,
    Map<String, SharedGeneration>? generations,
    this.holding,
    List<Uint8List>? keepers,
    this.keepersVersion = 0,
    Set<String>? served,
    Map<String, Set<String>>? held,
    Map<String, int>? valueDay,
    Set<String>? closed,
    Map<String, String>? given,
    Map<String, String>? named,
    Map<String, String>? objects,
    Map<String, String>? authorKeys,
    Map<String, String>? postRefs,
    this.directoryCounter,
    this.pairwiseEpoch = 0,
  })  : authorKeys = authorKeys ?? {},
        postRefs = postRefs ?? {},
        generations = generations ?? {},
        keepers = keepers ?? [],
        served = served ?? {},
        held = held ?? {},
        valueDay = valueDay ?? {},
        closed = closed ?? {},
        given = given ?? {},
        named = named ?? {},
        objects = objects ?? {};

  SharedGeneration? get current =>
      holding == null ? null : generations[holding];

  /// Takes [g] in; returns whether it holds now (§16.2.5: a higher number,
  /// or the same number with a smaller identifier).
  bool adopt(SharedGeneration g) {
    generations[g.key] = generations[g.key] ?? g;
    final c = current;
    if (c == null ||
        g.number > c.number ||
        (g.number == c.number && _less(g.id, c.id))) {
      holding = g.key;
      return true;
    }
    return false;
  }

  SharedGeneration? byHead(int number, Uint8List id) =>
      generations['$number:${_h(id)}'];

  /// Drops keys and bookkeeping older than the last 7 days.
  void prune(int today) {
    for (final g in generations.values) {
      g.prune(today);
    }
    generations.removeWhere((k, g) => k != holding && g.spent(today));
    final first = today - chain.kKeepDays;
    final old = [
      for (final e in valueDay.entries)
        if (e.value < first) e.key
    ];
    for (final v in old) {
      valueDay.remove(v);
      held.remove(v);
      closed.remove(v);
    }
    if (old.isNotEmpty && postRefs.isNotEmpty) {
      final still = {for (final s in held.values) ...s};
      postRefs.removeWhere(
          (_, ref) => !still.contains(ref.substring(0, 2 * chain.kEntryHashLength)));
    }
  }

  Map<String, dynamic> toJson() => {
        'gid': gid,
        'on': on,
        'gens': {for (final e in generations.entries) e.key: e.value.toJson()},
        if (holding != null) 'holding': holding,
        'keepers': [for (final k in keepers) _h(k)],
        'kv': keepersVersion,
        'served': served.toList(),
        'held': {for (final e in held.entries) e.key: e.value.toList()},
        'vday': valueDay,
        'closed': closed.toList(),
        'given': given,
        'named': named,
        'objects': objects,
        'authorKeys': authorKeys,
        if (postRefs.isNotEmpty) 'pr': postRefs,
        if (directoryCounter != null) 'dc': directoryCounter,
        if (pairwiseEpoch != 0) 'pe': pairwiseEpoch,
      };

  static SharedKeyState fromJson(Map<String, dynamic> j) => SharedKeyState(
        gid: j['gid'] as String,
        on: j['on'] as bool? ?? false,
        generations: {
          for (final e in (j['gens'] as Map? ?? {}).entries)
            e.key as String:
                SharedGeneration.fromJson(Map<String, dynamic>.from(e.value as Map))
        },
        holding: j['holding'] as String?,
        keepers: [for (final k in (j['keepers'] as List? ?? [])) hexToBytes(k as String)],
        keepersVersion: j['kv'] as int? ?? 0,
        served: {for (final s in (j['served'] as List? ?? [])) s as String},
        held: {
          for (final e in (j['held'] as Map? ?? {}).entries)
            e.key as String: {for (final h in e.value as List) h as String}
        },
        valueDay: {
          for (final e in (j['vday'] as Map? ?? {}).entries)
            e.key as String: e.value as int
        },
        closed: {for (final s in (j['closed'] as List? ?? [])) s as String},
        given: Map<String, String>.from(j['given'] as Map? ?? {}),
        named: Map<String, String>.from(j['named'] as Map? ?? {}),
        objects: Map<String, String>.from(j['objects'] as Map? ?? {}),
        authorKeys: Map<String, String>.from(j['authorKeys'] as Map? ?? {}),
        postRefs: Map<String, String>.from(j['pr'] as Map? ?? {}),
        directoryCounter: j['dc'] as int?,
        pairwiseEpoch: j['pe'] as int? ?? 0,
      );
}

bool _less(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) return a[i] < b[i];
  }
  return a.length < b.length;
}
