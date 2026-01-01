/// What the setter reports back.
enum CoverSaverOutcome {
  /// The mode is now on.
  enabled,

  /// The mode is now off.
  disabled,
}

/// The data saver mode — a state, node-wide (§24.4.2, D-7).
///
/// ── THE THREE CONSTRAINTS FROM §24.4.2, AND WHERE THEY ARE ───────────
///
/// 1. "a visible state, not a setting buried in a submenu" — carried by the
///    UI (`settings_screen`, `network_stats_screen` §25.4).
/// 2. The consequence must be named ("less cover traffic — this makes
///    your node easier to recognize from outside") — i18n
///    `datasaver_consequence`.
/// 3. "the app may suggest but must never activate it itself" — the only
///    way to [request] leads via `ICleonaService.setDataSaver`, and the only
///    caller of that is a user press. `smoke_data_saver_guard.dart` checks
///    this mechanically on the source text.
///
/// No delivery depends on the cover stream (§3.1), so the mode has no
/// latch: the user's choice is the state (S432, owner E-21). Its effect on
/// the 4.2 cover stream is read in `mycelium_seam.dart` (with
/// `NetworkKind.metered`).
///
/// Node-wide, because the cover stream is: a process can carry several
/// identities, they share the egress — one choice for the node.
///
/// S438 (inventory W3 C2): moved here from `sync/cover_stream.dart`, the
/// V4.1 cover stream. What stayed there with it — the slot factor that
/// stretched the V4.1 clock and the probes of the consented LAN switch-off
/// (S373) — had no caller outside that file and fell with it.
final class CoverSaver {
  /// The one state of the node.
  ///
  /// **The name is `instance` and not `node`**: `smoke_seam_node_member_guard`
  /// counts every `…node.<member>` in `lib/` as an access to the V3
  /// transport.
  static final CoverSaver instance = CoverSaver._();

  CoverSaver._();

  bool _wanted = false;

  /// Whether the user has chosen the mode.
  bool get requested => _wanted;

  /// Whether the mode is IN EFFECT — the user's choice (S432: no latch).
  bool get active => _wanted;

  /// The ONLY way to set the mode. Only the user calls this
  /// (constraint 3, §24.4.2).
  CoverSaverOutcome request(bool on) {
    _wanted = on;
    return on ? CoverSaverOutcome.enabled : CoverSaverOutcome.disabled;
  }

  /// Resets the state — exclusively for tests, so that one case does not
  /// colour the next.
  void resetForTest() {
    _wanted = false;
  }
}
