// S459 KAL-N1..N4 (owner S459 E-5): how a calendar event names a person.
//
// ONE rule for every place that names a person of an event: the
// participant line and the RSVP answers of the event editor, and the group
// notices the calendar protocol writes on RSVP, update and delete. Until
// S459 each place cut the identifier to eight characters on its own, and a
// received 1:1 invitation showed the recipient's OWN identifier as the only
// participant while the creator (v4_2 §18.1.2: "creator (`createdBy` plus
// display name)") was named nowhere.
//
// Pure functions without Flutter, so the smoke runs them under `dart run`
// (test/smoke/smoke_calendar_person_name.dart).

/// How [id] — a user identifier (hex) of a person of a calendar event — is
/// shown: the own identity by its own name, then a contact's name, then the
/// name the person carries as a member of the event's group (a group member
/// may be invited without being a contact, §18.1.2 "Recipient resolution");
/// the beginning of the identifier only when none of them knows the person.
///
/// [contactName] and [groupMemberName] return `null` (or an empty text) for
/// someone they do not know.
String calendarPersonName(
  String id, {
  required String ownId,
  required String ownName,
  required String? Function(String id) contactName,
  required String? Function(String id) groupMemberName,
}) {
  if (id.isNotEmpty && id == ownId && ownName.isNotEmpty) return ownName;
  final contact = contactName(id);
  if (contact != null && contact.isNotEmpty) return contact;
  final member = groupMemberName(id);
  if (member != null && member.isNotEmpty) return member;
  return id.length > 8 ? id.substring(0, 8) : id;
}

/// The people the participant line of a contact event names, in order.
///
/// [ownerId] is the identity the event belongs to (`CalendarEvent.identityId`),
/// [createdBy] its creator, [attendeeIds] the invited contacts
/// (`attendeeNodeIds`). On a received invitation ([createdBy] is someone
/// else) the creator comes first. The owning identity itself is never listed:
/// on a received invitation `attendeeNodeIds` holds the recipient, and the
/// line is about the others.
List<String> calendarParticipantIds({
  required String ownerId,
  required String createdBy,
  required List<String> attendeeIds,
}) {
  final received = createdBy.isNotEmpty && createdBy != ownerId;
  final ids = <String>[if (received) createdBy];
  for (final id in attendeeIds) {
    if (id == ownerId || id == createdBy || ids.contains(id)) continue;
    ids.add(id);
  }
  return ids;
}

/// The participant line from the names of [calendarParticipantIds]: up to
/// two names, then "+n". `null` when nobody is named — the caller then
/// shows its "personal event" text.
String? calendarParticipantLine(List<String> names) {
  if (names.isEmpty) return null;
  if (names.length <= 2) return names.join(', ');
  return '${names[0]}, ${names[1]} +${names.length - 2}';
}
