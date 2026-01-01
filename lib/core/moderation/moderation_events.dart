/// The structured event line of the moderation procedure (v4_2 §28.8
/// "Logging requirement"): one line per event,
/// `MODERATION-EVENT <event> key=value …`, with the prefix defined here and
/// nowhere else. S444 A 27 / S-24 (owner E-17, E-18).
///
/// The chain of the standard procedure is report created → case formed →
/// request drawn → vote cast → verdict closed ([ModerationEvent]); the
/// special procedure of §16.6 writes its events in the same form under the
/// name `csam-<event>` ([csamEventName]).
///
/// Only the line is defined here. Which block writes which event is the
/// block's matter; the names other than "request drawn" and the §16.6
/// events are written once the moderation channel is attached (S443 E-2).
library;

/// The fixed head of every moderation event line (§28.8).
const String kModerationEventPrefix = 'MODERATION-EVENT';

/// The event names of the §28.8 chain of the standard procedure.
abstract final class ModerationEvent {
  /// A report was created (§16.4 "Reports").
  static const String reportCreated = 'report-created';

  /// A case was formed from the reports (§16.4 "The case").
  static const String caseFormed = 'case-formed';

  /// This device's pseudonym was drawn for a case round (§16.4 "Pull
  /// instead of push").
  static const String requestDrawn = 'request-drawn';

  /// A juror's vote was cast (§16.4 "Votes").
  static const String voteCast = 'vote-cast';

  /// The verdict of a case was closed (§16.4 "The verdict").
  static const String verdictClosed = 'verdict-closed';
}

/// The name under which an event of the CSAM special procedure (§16.6) is
/// written: `csam-<event>`.
String csamEventName(String event) => 'csam-$event';

/// One moderation event line: the fixed prefix, [event], then the
/// `key=value` pairs of [fields] in the order given. A value is written as
/// its `toString()`; callers hand in values without blanks.
String moderationEventLine(String event,
    [Map<String, Object> fields = const {}]) {
  final b = StringBuffer('$kModerationEventPrefix $event');
  fields.forEach((k, v) => b.write(' $k=$v'));
  return b.toString();
}
