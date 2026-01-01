/// When the callability assistant offers itself (v4_2 §25.9; D-121 G2-1 C;
/// owner S440 E-3 "5b, wenn Fable das auch so sieht", E-4 "4d" — variant d of
/// `mycelium/berichte/S440-GUTACHTEN-F13-FABLE.md`).
///
/// The rule, decided when a result of the edges start or network change
/// (§7.3, §8.1, §11.8) stands: the end of the router's answer
/// (`HostRouter.onAnswered`) or the end of an open check
/// (`OpenCheck.onEdgeCheckEnded`) — no clock, no packet (working rule 5):
///
///  1. the device is reachable from outside by no evidence at all
///     (`reachableEvidenced`, `mycelium/lib/host_media.dart`: a family open
///     or granted, or the board's proof of an unsolicited packet);
///  2. for at least one family the open check of §8.1 found the data port
///     NOT open, the router's answer for it has ended and it granted nothing;
///     "unknown" (no check possible, no answer) triggers nothing (§8.1:
///     silence is not evidence);
///  3. no check of §8.1 is still under way;
///  4. the switch "router mapping" (§12.7) is on — off is the user's choice;
///  5. the link is not metered (on a phone an unread link counts as metered);
///  6. neither "later" (7 days) nor "do not show again" holds;
///  7. not yet offered in this start of the process — once per device, not
///     per identity: all identities share one host.
///
/// The service HOLDS the offer ([NatWizardOffer]) until a surface takes it
/// ([NatWizardOffer.take]): an event alone reaches only surfaces connected at
/// that moment (`ipc_server.dart` `_broadcastEvent`).
library;

import 'dart:io' show InternetAddressType;

import 'package:mycelium/open_check.dart' show FamilyOpen;

/// What the decision reads, gathered at the moment of the decision.
class NatOfferFacts {
  /// `reachableEvidenced` of the host (rule 1).
  final bool reachableEvidenced;

  /// The open check's result per family (§8.1).
  final FamilyOpen ipv4;
  final FamilyOpen ipv6;

  /// The router's question for the family ended at this edge.
  final bool ipv4Answered;
  final bool ipv6Answered;

  /// The router granted a mapping (IPv4) / pinhole (IPv6) that holds.
  final bool ipv4Granted;
  final bool ipv6Granted;

  /// A check of §8.1 runs for either family.
  final bool checkRunning;

  /// The switch "router mapping" of §12.7.
  final bool routerSwitchOn;

  /// The link is metered (or unread on a phone).
  final bool metered;

  /// "Later"/"never" until this Unix-ms (0: never dismissed).
  final int dismissedUntilMs;
  final int nowMs;

  const NatOfferFacts({
    required this.reachableEvidenced,
    required this.ipv4,
    required this.ipv6,
    required this.ipv4Answered,
    required this.ipv6Answered,
    required this.ipv4Granted,
    required this.ipv6Granted,
    required this.checkRunning,
    required this.routerSwitchOn,
    required this.metered,
    required this.dismissedUntilMs,
    required this.nowMs,
  });

  /// Rule 2 for one family.
  static bool _missing(FamilyOpen state, bool answered, bool granted) =>
      state == FamilyOpen.notOpen && answered && !granted;

  bool missingFor(InternetAddressType type) => type == InternetAddressType.IPv4
      ? _missing(ipv4, ipv4Answered, ipv4Granted)
      : _missing(ipv6, ipv6Answered, ipv6Granted);
}

/// Why the assistant is offered or not — the log names it, the smoke checks it.
enum NatOfferVerdict {
  offer,
  reachable,
  noFamilyMissing,
  checkRunning,
  switchOff,
  metered,
  dismissed,
  alreadyOffered,
}

/// Rules 1–6 (rule 7 is [NatWizardOffer]).
NatOfferVerdict natOfferDecide(NatOfferFacts f) {
  if (f.reachableEvidenced) return NatOfferVerdict.reachable;
  if (!f.missingFor(InternetAddressType.IPv4) &&
      !f.missingFor(InternetAddressType.IPv6)) {
    return NatOfferVerdict.noFamilyMissing;
  }
  if (f.checkRunning) return NatOfferVerdict.checkRunning;
  if (!f.routerSwitchOn) return NatOfferVerdict.switchOff;
  if (f.metered) return NatOfferVerdict.metered;
  if (f.dismissedUntilMs > f.nowMs) return NatOfferVerdict.dismissed;
  return NatOfferVerdict.offer;
}

/// The held offer, process-wide: one process carries the one host of the
/// device and every identity on it (`mycelium_seam.dart` `hostStart`), so
/// "once per start and device" is once per process.
final class NatWizardOffer {
  NatWizardOffer._();

  static bool _offeredThisStart = false;
  static bool _pending = false;

  /// Offered in this start already (rule 7).
  static bool get offeredThisStart => _offeredThisStart;

  /// Held for a surface that has not taken it yet.
  static bool get pending => _pending;

  /// Decides rules 1–7 and, on [NatOfferVerdict.offer], holds the offer.
  static NatOfferVerdict consider(NatOfferFacts f) {
    if (_offeredThisStart) return NatOfferVerdict.alreadyOffered;
    final v = natOfferDecide(f);
    if (v == NatOfferVerdict.offer) {
      _offeredThisStart = true;
      _pending = true;
    }
    return v;
  }

  /// A surface takes the held offer: `true` once, then `false`.
  static bool take() {
    final p = _pending;
    _pending = false;
    return p;
  }

  /// The user said "later"/"never" or opened the assistant by hand: an offer
  /// still held is void.
  static void drop() => _pending = false;

  /// Test hook of E2E gui-53 (`testForceNatWizardTrigger`): holds an offer
  /// without the rule — the laboratory nodes are reachable from outside.
  static void forceForTest() => _pending = true;

  /// ONLY for smokes.
  static void resetForTest() {
    _offeredThisStart = false;
    _pending = false;
  }
}
