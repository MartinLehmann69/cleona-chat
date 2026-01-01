import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/calendar/calendar_copy.dart'
    show PeerFreeBusy, PeerFreeBusyBlock;
import 'package:cleona/core/calendar/calendar_person_name.dart';
import 'package:cleona/core/calendar/reminder_text.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/ui/components/app_bar_scaffold.dart';
import 'package:cleona/ui/components/contact_name.dart';
import 'package:cleona/ui/theme/skins.dart';
import 'package:cleona/ui/date_format.dart' as df;

/// Event creation/editing screen.
class EventEditorScreen extends StatefulWidget {
  final CalendarEvent event;
  final bool isNew;

  const EventEditorScreen({
    super.key,
    required this.event,
    required this.isNew,
  });

  @override
  State<EventEditorScreen> createState() => _EventEditorScreenState();
}

class _EventEditorScreenState extends State<EventEditorScreen> {
  late TextEditingController _titleController;
  late TextEditingController _descriptionController;
  late TextEditingController _locationController;
  late DateTime _startDate;
  late TimeOfDay _startTime;
  late DateTime _endDate;
  late TimeOfDay _endTime;
  late bool _allDay;
  late EventCategory _category;
  late bool _hasCall;
  late FreeBusyLevel _visibility;
  late List<int> _reminders;
  late int _taskPriority;
  String? _recurrenceRule;

  // Participant selection: contacts OR group (not both)
  List<String> _selectedAttendeeIds = [];
  String? _selectedGroupId;

  @override
  void initState() {
    super.initState();
    final e = widget.event;
    _titleController = TextEditingController(text: e.title);
    _descriptionController = TextEditingController(text: e.description ?? '');
    _locationController = TextEditingController(text: e.location ?? '');

    final start = DateTime.fromMillisecondsSinceEpoch(e.startTime);
    final end = DateTime.fromMillisecondsSinceEpoch(e.endTime);
    _startDate = DateTime(start.year, start.month, start.day);
    _startTime = TimeOfDay(hour: start.hour, minute: start.minute);
    _endDate = DateTime(end.year, end.month, end.day);
    _endTime = TimeOfDay(hour: end.hour, minute: end.minute);
    _allDay = e.allDay;
    _category = e.category;
    _hasCall = e.hasCall;
    _visibility = e.freeBusyVisibility;
    _reminders = List.from(e.reminders);
    _taskPriority = e.taskPriority;
    _recurrenceRule = e.recurrenceRule;
    _selectedAttendeeIds = List.from(e.attendeeNodeIds);
    _selectedGroupId = e.groupId;
  }

  @override
  void dispose() {
    _titleController.dispose();
    _descriptionController.dispose();
    _locationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<CleonaAppState>();
    final locale = AppLocale.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final service = appState.service;

    return AppBarScaffold(
      title: widget.isNew ? locale.get('calendar_new_event') : locale.get('calendar_edit_event'),
      opaqueBody: true,
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        onPressed: () => Navigator.pop(context),
      ),
      actions: [
        if (!widget.isNew)
          IconButton(
            icon: const Icon(Icons.delete),
            onPressed: () => _deleteEvent(context),
          ),
        TextButton(
          onPressed: () => _saveEvent(context),
          child: Text(locale.get('save'), style: const TextStyle(fontWeight: FontWeight.bold)),
        ),
      ],
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _IdentityScopeHeader(
            captionKey: widget.isNew
                ? 'calendar_event_identity_caption_new'
                : 'calendar_event_identity_caption_edit',
            // For an existing event the identity is fixed (events are owned
            // by the identity that created them) — only the new-event flow
            // can re-target.
            allowSwitch: widget.isNew,
            event: widget.event,
          ),
          const SizedBox(height: 12),

          // Title
          TextField(
            controller: _titleController,
            decoration: InputDecoration(
              labelText: locale.get('calendar_title'),
              hintText: locale.get('calendar_title_hint'),
            ),
            autofocus: widget.isNew,
          ),
          const SizedBox(height: 16),

          // Category
          DropdownButtonFormField<EventCategory>(
            initialValue: _category,
            decoration: InputDecoration(labelText: locale.get('calendar_category')),
            items: EventCategory.values.map((c) => DropdownMenuItem(
              value: c,
              child: Row(
                children: [
                  Icon(_categoryIcon(c), size: 20),
                  const SizedBox(width: 8),
                  Text(_categoryName(c, locale)),
                ],
              ),
            )).toList(),
            onChanged: (v) => setState(() => _category = v!),
          ),
          const SizedBox(height: 16),

          // All day toggle
          SwitchListTile(
            title: Text(locale.get('calendar_all_day')),
            value: _allDay,
            onChanged: (v) => setState(() => _allDay = v),
            contentPadding: EdgeInsets.zero,
          ),

          // Start date/time
          _DateTimePicker(
            label: locale.get('calendar_start'),
            date: _startDate,
            time: _allDay ? null : _startTime,
            colorScheme: colorScheme,
            onDateChanged: (d) => setState(() => _startDate = d),
            onTimeChanged: (t) => setState(() => _startTime = t),
          ),
          const SizedBox(height: 8),

          // End date/time
          _DateTimePicker(
            label: locale.get('calendar_end'),
            date: _endDate,
            time: _allDay ? null : _endTime,
            colorScheme: colorScheme,
            onDateChanged: (d) => setState(() => _endDate = d),
            onTimeChanged: (t) => setState(() => _endTime = t),
          ),
          const SizedBox(height: 16),

          // Location
          if (_category != EventCategory.task && _category != EventCategory.birthday)
            TextField(
              controller: _locationController,
              decoration: InputDecoration(
                labelText: locale.get('calendar_location'),
                prefixIcon: const Icon(Icons.location_on),
              ),
            ),
          if (_category != EventCategory.task && _category != EventCategory.birthday)
            const SizedBox(height: 16),

          // Description
          TextField(
            controller: _descriptionController,
            decoration: InputDecoration(
              labelText: locale.get('calendar_description'),
              alignLabelWithHint: true,
            ),
            maxLines: 3,
          ),
          const SizedBox(height: 16),

          // Recurrence
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.repeat),
            title: Text(_recurrenceRule != null
                ? _formatRecurrence(_recurrenceRule!, locale)
                : locale.get('calendar_no_repeat')),
            onTap: () => _showRecurrenceDialog(context, locale),
          ),
          const Divider(),

          // Reminders
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.notifications),
            title: Text('${_reminders.length} ${locale.get("calendar_reminders")}'),
            subtitle: Text(_reminders.map(_formatReminderMinutes).join(', ')),
            onTap: () => _showRemindersDialog(context, locale),
          ),
          const Divider(),

          // Participants: contacts or group
          if (service != null) ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.people),
              title: Text(_participantSummary(service, locale)),
              onTap: () => _showParticipantSelector(context, locale, service),
            ),
            if (_selectedGroupId != null)
              SwitchListTile(
                title: Text(locale.get('calendar_start_call')),
                subtitle: Text(locale.get('calendar_start_call_hint')),
                value: _hasCall,
                onChanged: (v) => setState(() => _hasCall = v),
                contentPadding: EdgeInsets.zero,
              ),
            const Divider(),
            // §18.1.5: the scheduling view — the Free/Busy copy each
            // invited contact keeps here, for the day of the event.
            if (_selectedGroupId == null && _invitedContactIds(service).isNotEmpty) ...[
              _InviteeAvailability(
                service: service,
                attendeeIds: _invitedContactIds(service),
                day: _startDate,
                eventStartMs: _eventRange().start.millisecondsSinceEpoch,
                eventEndMs: _eventRange().end.millisecondsSinceEpoch,
              ),
              const Divider(),
            ],
          ],

          // Free/Busy visibility
          DropdownButtonFormField<FreeBusyLevel>(
            initialValue: _visibility,
            decoration: InputDecoration(labelText: locale.get('calendar_visibility')),
            items: FreeBusyLevel.values.map((v) => DropdownMenuItem(
              value: v,
              child: Text(_visibilityName(v, locale)),
            )).toList(),
            onChanged: (v) => setState(() => _visibility = v!),
          ),
          const SizedBox(height: 16),

          // Task-specific: Priority
          if (_category == EventCategory.task) ...[
            DropdownButtonFormField<int>(
              initialValue: _taskPriority,
              decoration: InputDecoration(labelText: locale.get('calendar_priority')),
              items: [
                DropdownMenuItem(value: 0, child: Text(locale.get('calendar_priority_none'))),
                DropdownMenuItem(value: 1, child: Text(locale.get('calendar_priority_low'))),
                DropdownMenuItem(value: 2, child: Text(locale.get('calendar_priority_medium'))),
                DropdownMenuItem(value: 3, child: Text(locale.get('calendar_priority_high'))),
              ],
              onChanged: (v) => setState(() => _taskPriority = v!),
            ),
            const SizedBox(height: 16),
          ],

          // RSVP status (for received invites)
          if (!widget.isNew &&
              (widget.event.groupId != null || widget.event.attendeeNodeIds.isNotEmpty) &&
              widget.event.createdBy != widget.event.identityId)
            _RsvpSection(event: widget.event, colorScheme: colorScheme, locale: locale),
        ],
      ),
    );
  }

  /// Start and end of the event as currently entered, in local time.
  ({DateTime start, DateTime end}) _eventRange() {
    final start = _allDay
        ? _startDate
        : DateTime(_startDate.year, _startDate.month, _startDate.day,
            _startTime.hour, _startTime.minute);
    final end = _allDay
        ? _endDate.add(const Duration(days: 1))
        : DateTime(_endDate.year, _endDate.month, _endDate.day,
            _endTime.hour, _endTime.minute);
    return (start: start, end: end);
  }

  /// The selected attendees that are contacts of this identity — the own
  /// node id of a received invitation is not one.
  List<String> _invitedContactIds(ICleonaService service) => [
        for (final id in _selectedAttendeeIds)
          if (service.getContact(id) != null) id,
      ];

  Future<void> _saveEvent(BuildContext context) async {
    final appState = context.read<CleonaAppState>();
    final service = appState.service;
    if (service == null) return;
    final locale = AppLocale.read(context);

    final title = _titleController.text.trim();
    if (title.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('calendar_title_required'))),
      );
      return;
    }

    final (:start, :end) = _eventRange();

    if (end.isBefore(start)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('calendar_end_before_start'))),
      );
      return;
    }

    final event = widget.event;
    event.title = title;
    event.description = _descriptionController.text.isNotEmpty
        ? _descriptionController.text
        : null;
    event.location = _locationController.text.isNotEmpty
        ? _locationController.text
        : null;
    event.startTime = start.millisecondsSinceEpoch;
    event.endTime = end.millisecondsSinceEpoch;
    event.allDay = _allDay;
    event.category = _category;
    event.hasCall = _hasCall;
    event.freeBusyVisibility = _visibility;
    event.reminders = _reminders;
    event.taskPriority = _taskPriority;
    event.recurrenceRule = _recurrenceRule;
    event.attendeeNodeIds = List.from(_selectedAttendeeIds);
    event.groupId = _selectedGroupId;
    event.updatedAt = DateTime.now().millisecondsSinceEpoch;

    if (widget.isNew) {
      await service.createCalendarEvent(event);
    } else {
      await service.updateCalendarEvent(event.eventId,
        title: event.title,
        description: event.description,
        location: event.location,
        startTime: event.startTime,
        endTime: event.endTime,
        allDay: event.allDay,
        hasCall: event.hasCall,
        reminders: event.reminders,
        recurrenceRule: event.recurrenceRule,
        taskCompleted: event.taskCompleted,
        taskPriority: event.taskPriority,
        attendeeNodeIds: event.attendeeNodeIds,
      );
    }

    if (!context.mounted) return;
    Navigator.pop(context);
  }

  void _deleteEvent(BuildContext context) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('calendar_delete_event_title')),
        content: Text(locale.tr('calendar_delete_event_body', {'title': widget.event.title})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
          TextButton(
            onPressed: () {
              final service = context.read<CleonaAppState>().service;
              if (service != null) {
                service.deleteCalendarEvent(widget.event.eventId);
              }
              Navigator.pop(ctx);
              Navigator.pop(context);
            },
            child: Text(locale.get('delete'), style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  void _showRecurrenceDialog(BuildContext context, AppLocale locale) {
    final options = <String?>[
      null,
      'FREQ=DAILY',
      'FREQ=WEEKLY',
      'FREQ=WEEKLY;BYDAY=MO,WE,FR',
      'FREQ=MONTHLY',
      'FREQ=YEARLY',
    ];
    final labels = [
      locale.get('calendar_no_repeat'),
      locale.get('calendar_recur_daily'),
      locale.get('calendar_recur_weekly'),
      locale.get('calendar_recur_weekly_mwf'),
      locale.get('calendar_recur_monthly'),
      locale.get('calendar_recur_yearly'),
    ];

    showDialog(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(locale.get('calendar_recurrence')),
        children: List.generate(options.length, (i) => SimpleDialogOption(
          onPressed: () {
            setState(() => _recurrenceRule = options[i]);
            Navigator.pop(ctx);
          },
          child: Text(labels[i], style: TextStyle(
            fontWeight: _recurrenceRule == options[i] ? FontWeight.bold : FontWeight.normal,
          )),
        )),
      ),
    );
  }

  void _showRemindersDialog(BuildContext context, AppLocale locale) {
    final allOptions = [0, 5, 10, 15, 30, 60, 120, 1440, 10080]; // minutes
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(locale.get('calendar_reminders')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: allOptions.map((m) => CheckboxListTile(
              title: Text(_formatReminderMinutes(m)),
              value: _reminders.contains(m),
              onChanged: (checked) {
                setDialogState(() {
                  if (checked == true) {
                    _reminders.add(m);
                  } else {
                    _reminders.remove(m);
                  }
                });
                setState(() {});
              },
            )).toList(),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('ok'))),
          ],
        ),
      ),
    );
  }

  // S410 B2-7: both methods read the service through [ICleonaService] only.
  // They took `dynamic` and read `service.contacts`, a getter only the
  // in-process CleonaService has; on the desktop the service is the IPC
  // client, the read threw at the tap and the participant dialog never
  // opened (Linux, Windows, macOS).
  String _participantSummary(ICleonaService service, AppLocale locale) {
    if (_selectedGroupId != null) {
      final group = service.groups[_selectedGroupId];
      return '${locale.get("calendar_group_event")}: ${group?.name ?? "?"}';
    }
    // S459 KAL-N1: on a received invitation the line names the creator and
    // never the own identity (`attendeeNodeIds` holds the recipient there).
    final event = widget.event;
    final ids = calendarParticipantIds(
      ownerId: event.identityId,
      createdBy: event.createdBy,
      attendeeIds: _selectedAttendeeIds,
    );
    final line = calendarParticipantLine([
      for (final id in ids) _eventPersonName(service, event, id, locale),
    ]);
    return line ?? locale.get('calendar_personal_event');
  }

  void _showParticipantSelector(
      BuildContext context, AppLocale locale, ICleonaService service) {
    final groups = service.groups;
    final contacts = [...service.acceptedContacts]
      ..sort((a, b) => a.effectiveName
          .toLowerCase()
          .compareTo(b.effectiveName.toLowerCase()));

    var tempAttendees = List<String>.from(_selectedAttendeeIds);
    String? tempGroupId = _selectedGroupId;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final isPersonal = tempGroupId == null && tempAttendees.isEmpty;
          return AlertDialog(
            title: Text(locale.get('calendar_select_participants')),
            content: SizedBox(
              width: double.maxFinite,
              child: RadioGroup<String?>(
                groupValue: isPersonal ? null : (tempGroupId ?? '__contacts__'),
                onChanged: (v) => setDialogState(() {
                  tempGroupId = v;
                  tempAttendees.clear();
                }),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    // Personal
                    RadioListTile<String?>(
                      title: Text(locale.get('calendar_personal_event')),
                      value: null,
                    ),
                    const Divider(),

                    // Contacts section
                    Padding(
                      padding: const EdgeInsets.only(left: 16, top: 8, bottom: 4),
                      child: Text(locale.get('tab_chats'),
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                    ),
                    ...contacts.map((contact) => CheckboxListTile(
                      title: Text(shownContactName(contact.effectiveName, locale)),
                      value: tempAttendees.contains(contact.nodeIdHex),
                      onChanged: (checked) => setDialogState(() {
                        if (checked == true) {
                          tempAttendees.add(contact.nodeIdHex);
                          tempGroupId = null;
                        } else {
                          tempAttendees.remove(contact.nodeIdHex);
                        }
                      }),
                      dense: true,
                    )),

                    // Groups section
                    if (groups.isNotEmpty) ...[
                      const Divider(),
                      Padding(
                        padding: const EdgeInsets.only(left: 16, top: 8, bottom: 4),
                        child: Text(locale.get('calendar_group_event'),
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      ),
                      ...groups.entries.map((e) => RadioListTile<String?>(
                        title: Text(e.value.name),
                        value: e.key,
                        dense: true,
                      )),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(locale.get('cancel')),
              ),
              TextButton(
                onPressed: () {
                  setState(() {
                    _selectedAttendeeIds = tempAttendees;
                    _selectedGroupId = tempGroupId;
                    if (_selectedGroupId == null && _selectedAttendeeIds.isEmpty) {
                      _hasCall = false;
                    }
                  });
                  Navigator.pop(ctx);
                },
                child: Text(locale.get('ok')),
              ),
            ],
          );
        },
      ),
    );
  }

  String _formatRecurrence(String rrule, AppLocale locale) {
    final parts = rrule.split(';');
    for (final p in parts) {
      if (p.startsWith('FREQ=')) {
        switch (p.substring(5)) {
          case 'DAILY': return locale.get('calendar_recur_daily');
          case 'WEEKLY': return locale.get('calendar_recur_weekly');
          case 'MONTHLY': return locale.get('calendar_recur_monthly');
          case 'YEARLY': return locale.get('calendar_recur_yearly');
        }
      }
    }
    return rrule;
  }

  String _formatReminderMinutes(int minutes) {
    final locale = AppLocale.read(context);
    final (:key, :count) = reminderOffsetText(minutes);
    return count == null
        ? locale.get(key)
        : locale.tr(key, {'count': '$count'});
  }

  IconData _categoryIcon(EventCategory c) => switch (c) {
        EventCategory.appointment => Icons.event,
        EventCategory.task => Icons.check_box_outlined,
        EventCategory.birthday => Icons.cake,
        EventCategory.reminder => Icons.alarm,
        EventCategory.meeting => Icons.groups,
      };

  String _categoryName(EventCategory c, AppLocale locale) => switch (c) {
        EventCategory.appointment => locale.get('calendar_cat_appointment'),
        EventCategory.task => locale.get('calendar_cat_task'),
        EventCategory.birthday => locale.get('calendar_cat_birthday'),
        EventCategory.reminder => locale.get('calendar_cat_reminder'),
        EventCategory.meeting => locale.get('calendar_cat_meeting'),
      };

  String _visibilityName(FreeBusyLevel v, AppLocale locale) => switch (v) {
        FreeBusyLevel.full => locale.get('calendar_vis_full'),
        FreeBusyLevel.timeOnly => locale.get('calendar_vis_time_only'),
        FreeBusyLevel.hidden => locale.get('calendar_vis_hidden'),
      };
}

// ── Availability of the invitees (§18.1.5) ────────────────────────────────
//
// Reads the Free/Busy copy each invited contact keeps here — written by
// that contact beforehand, so it is there even while the contact is
// offline. Shows the busy blocks of the event's day (00:00 to 24:00 local
// time), marks those that overlap the event, and the time of the copy's
// last change. A contact without a copy has not released Free/Busy.

class _InviteeAvailability extends StatefulWidget {
  final ICleonaService service;
  final List<String> attendeeIds;
  final DateTime day;
  final int eventStartMs;
  final int eventEndMs;

  const _InviteeAvailability({
    required this.service,
    required this.attendeeIds,
    required this.day,
    required this.eventStartMs,
    required this.eventEndMs,
  });

  @override
  State<_InviteeAvailability> createState() => _InviteeAvailabilityState();
}

class _InviteeAvailabilityState extends State<_InviteeAvailability> {
  final Map<String, PeerFreeBusy?> _copies = {};
  int _generation = 0;

  DateTime get _dayStart =>
      DateTime(widget.day.year, widget.day.month, widget.day.day);
  DateTime get _dayEnd =>
      DateTime(widget.day.year, widget.day.month, widget.day.day + 1);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _InviteeAvailability old) {
    super.didUpdateWidget(old);
    final dayChanged = old.day.year != widget.day.year ||
        old.day.month != widget.day.month ||
        old.day.day != widget.day.day;
    final attendeesChanged = old.attendeeIds.length != widget.attendeeIds.length ||
        !old.attendeeIds.every(widget.attendeeIds.contains);
    if (dayChanged || attendeesChanged || old.service != widget.service) {
      _load();
    }
  }

  Future<void> _load() async {
    final gen = ++_generation;
    // Called from initState and didUpdateWidget, both followed by a build.
    _copies.clear();
    final from = _dayStart.millisecondsSinceEpoch;
    final to = _dayEnd.millisecondsSinceEpoch;
    final ids = List<String>.from(widget.attendeeIds);
    final results = await Future.wait(ids.map((id) async {
      try {
        return await widget.service.peerFreeBusy(id, from, to);
      } catch (_) {
        return null;
      }
    }));
    if (!mounted || gen != _generation) return;
    setState(() {
      for (var i = 0; i < ids.length; i++) {
        _copies[ids[i]] = results[i];
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(locale.get('calendar_fb_availability_title'),
              style: TextStyle(
                  fontWeight: FontWeight.bold, color: colorScheme.onSurface)),
        ),
        for (final id in widget.attendeeIds)
          _inviteeBlock(context, id, locale, colorScheme),
      ],
    );
  }

  Widget _inviteeBlock(BuildContext context, String id, AppLocale locale,
      ColorScheme colorScheme) {
    final contact = widget.service.getContact(id);
    final name = contact != null
        ? shownContactName(contact.effectiveName, locale)
        : (id.length > 8 ? id.substring(0, 8) : id);
    final muted = TextStyle(
        fontSize: 12, color: colorScheme.onSurface.withValues(alpha: 0.6));
    final loaded = _copies.containsKey(id);
    final copy = _copies[id];
    final dayStartMs = _dayStart.millisecondsSinceEpoch;
    final dayEndMs = _dayEnd.millisecondsSinceEpoch;

    final children = <Widget>[
      Row(
        children: [
          const Icon(Icons.person, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(name,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    ];

    if (!loaded) {
      children.add(const Padding(
        padding: EdgeInsets.symmetric(vertical: 4),
        child: LinearProgressIndicator(),
      ));
    } else if (copy == null) {
      children.add(Text(locale.get('calendar_fb_not_released'), style: muted));
    } else {
      final asOf = DateTime.fromMillisecondsSinceEpoch(copy.asOfMs);
      children.add(Text(
          locale.tr('calendar_fb_as_of', {
            'date': '${df.formatDateNumeric(asOf, locale)} '
                '${df.formatHourMinute(asOf)}',
          }),
          style: muted));
      final blocks = [
        for (final b in copy.blocks)
          if (b.end > dayStartMs && b.start < dayEndMs) b,
      ];
      if (blocks.isEmpty) {
        children.add(Text(locale.get('calendar_fb_no_busy')));
      } else {
        for (final b in blocks) {
          children.add(_busyBlock(b, dayStartMs, dayEndMs, locale, colorScheme));
        }
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _busyBlock(PeerFreeBusyBlock b, int dayStartMs, int dayEndMs,
      AppLocale locale, ColorScheme colorScheme) {
    final overlaps = widget.eventEndMs > widget.eventStartMs &&
        b.start < widget.eventEndMs &&
        b.end > widget.eventStartMs;
    final from = b.start <= dayStartMs
        ? '00:00'
        : df.formatHourMinute(DateTime.fromMillisecondsSinceEpoch(b.start));
    final to = b.end >= dayEndMs
        ? '24:00'
        : df.formatHourMinute(DateTime.fromMillisecondsSinceEpoch(b.end));
    final details = <String>[
      '$from – $to',
      if (b.level == FreeBusyLevel.full && b.title != null && b.title!.isNotEmpty)
        b.title!,
      if (b.level == FreeBusyLevel.full &&
          b.location != null &&
          b.location!.isNotEmpty)
        b.location!,
    ];
    final fg = overlaps ? colorScheme.onErrorContainer : colorScheme.onSurface;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: overlaps
            ? colorScheme.errorContainer
            : colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          Icon(overlaps ? Icons.warning_amber : Icons.event_busy,
              size: 16, color: fg),
          const SizedBox(width: 6),
          Expanded(
            child: Text(details.join(' · '), style: TextStyle(color: fg)),
          ),
          if (overlaps)
            Text(locale.get('calendar_fb_overlap'),
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.bold, color: fg)),
        ],
      ),
    );
  }
}

// ── Date/Time Picker ──────────────────────────────────────────────────────

class _DateTimePicker extends StatelessWidget {
  final String label;
  final DateTime date;
  final TimeOfDay? time;
  final ColorScheme colorScheme;
  final void Function(DateTime) onDateChanged;
  final void Function(TimeOfDay)? onTimeChanged;

  const _DateTimePicker({
    required this.label,
    required this.date,
    this.time,
    required this.colorScheme,
    required this.onDateChanged,
    this.onTimeChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text('$label: ', style: TextStyle(color: colorScheme.onSurface.withValues(alpha: 0.6))),
        TextButton(
          onPressed: () async {
            final picked = await showDatePicker(
              context: context,
              initialDate: date,
              firstDate: DateTime(2020),
              lastDate: DateTime(2100),
            );
            if (picked != null) onDateChanged(picked);
          },
          child: Text(df.formatDateNumeric(date, AppLocale.of(context))),
        ),
        if (time != null && onTimeChanged != null)
          TextButton(
            onPressed: () async {
              final picked = await showTimePicker(
                context: context,
                initialTime: time!,
              );
              if (picked != null) onTimeChanged!(picked);
            },
            child: Text('${time!.hour.toString().padLeft(2, '0')}:'
                '${time!.minute.toString().padLeft(2, '0')}'),
          ),
      ],
    );
  }
}

/// The name of person [id] of [event] on this screen — the one rule
/// [calendarPersonName] fed with this identity, its contacts and the members
/// of the event's group (S459 KAL-N1/N2). Without a service (not yet
/// attached) the rule falls back to the beginning of the identifier.
String _eventPersonName(
    ICleonaService? service, CalendarEvent event, String id, AppLocale locale) {
  final groupId = event.groupId;
  return calendarPersonName(
    id,
    ownId: service?.nodeIdHex ?? '',
    ownName: service?.displayName ?? '',
    contactName: (id) {
      final contact = service?.getContact(id);
      return contact == null
          ? null
          : shownContactName(contact.effectiveName, locale);
    },
    groupMemberName: (id) => groupId == null
        ? null
        : service?.groups[groupId]?.members[id]?.displayName,
  );
}

// ── RSVP Section ──────────────────────────────────────────────────────────

class _RsvpSection extends StatelessWidget {
  final CalendarEvent event;
  final ColorScheme colorScheme;
  final AppLocale locale;

  const _RsvpSection({required this.event, required this.colorScheme, required this.locale});

  @override
  Widget build(BuildContext context) {
    final service = context.watch<CleonaAppState>().service;
    // S459 KAL-N2: an answer names its person, not the identifier's start.
    String nameOf(String id) => _eventPersonName(service, event, id, locale);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(),
        Text(locale.get('calendar_rsvp'), style: TextStyle(
          fontWeight: FontWeight.bold,
          color: colorScheme.onSurface,
        )),
        const SizedBox(height: 8),
        // RSVP buttons
        Row(
          children: [
            _rsvpButton(context, RsvpStatus.accepted, Icons.check_circle, Colors.green),
            const SizedBox(width: 8),
            _rsvpButton(context, RsvpStatus.tentative, Icons.help, Colors.orange),
            const SizedBox(width: 8),
            _rsvpButton(context, RsvpStatus.declined, Icons.cancel, Colors.red),
          ],
        ),
        // Existing RSVP responses
        if (event.rsvpResponses.isNotEmpty) ...[
          const SizedBox(height: 8),
          ...event.rsvpResponses.entries.map((e) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Icon(
                  switch (e.value) {
                    RsvpStatus.accepted => Icons.check_circle,
                    RsvpStatus.declined => Icons.cancel,
                    RsvpStatus.tentative => Icons.help,
                    RsvpStatus.proposeNewTime => Icons.schedule,
                  },
                  size: 16,
                  color: switch (e.value) {
                    RsvpStatus.accepted => Colors.green,
                    RsvpStatus.declined => Colors.red,
                    RsvpStatus.tentative => Colors.orange,
                    RsvpStatus.proposeNewTime => Colors.blue,
                  },
                ),
                const SizedBox(width: 4),
                Text(nameOf(e.key), style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurface.withValues(alpha: 0.6),
                )),
              ],
            ),
          )),
        ],
      ],
    );
  }

  Widget _rsvpButton(BuildContext context, RsvpStatus status, IconData icon, Color color) {
    return ElevatedButton.icon(
      icon: Icon(icon, size: 18, color: color),
      label: Text(switch (status) {
        RsvpStatus.accepted => locale.get('calendar_accept'),
        RsvpStatus.tentative => locale.get('calendar_tentative'),
        RsvpStatus.declined => locale.get('calendar_decline'),
        RsvpStatus.proposeNewTime => '',
      }),
      onPressed: () {
        final service = context.read<CleonaAppState>().service;
        service?.sendCalendarRsvp(event.eventId, status);
        Navigator.pop(context);
      },
      style: ElevatedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Identity-scope header
// ════════════════════════════════════════════════════════════════════
//
// Shown above the editor body. For an existing event the identity is
// the owner (frozen — events can't be re-targeted); for a new event the
// caption follows the active identity from the home tab and the user
// can switch in-place via [CleonaAppState.switchIdentity].
class _IdentityScopeHeader extends StatelessWidget {
  final String captionKey;
  final bool allowSwitch;
  final CalendarEvent event;
  const _IdentityScopeHeader({
    required this.captionKey,
    required this.allowSwitch,
    required this.event,
  });

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<CleonaAppState>();
    final locale = AppLocale.of(context);
    final mgr = IdentityManager();
    final identities = mgr.loadIdentities();
    // For an existing event, show the OWNING identity (event.identityId).
    // For a new event, show the currently-active identity.
    // S459 KAL-N3: `event.identityId` is the user identifier
    // (`Identity.nodeIdHex`), not the folder name `Identity.id`
    // ("identity-N"); compared with the folder name the card never showed.
    final shownId = allowSwitch
        ? mgr.getActiveIdentity()?.id
        : identities
            .where((i) => i.nodeIdHex == event.identityId)
            .map((i) => i.id)
            .firstOrNull;
    final shown = identities.where((i) => i.id == shownId).firstOrNull;
    if (shown == null) return const SizedBox.shrink();
    final brightness = Theme.of(context).brightness;
    final shownColor =
        Skins.byId(shown.skinId).effectiveColor(brightness);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                color: shownColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    locale.get(captionKey),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant,
                        ),
                  ),
                  Text(shown.displayName,
                      style: Theme.of(context).textTheme.titleMedium),
                ],
              ),
            ),
            if (allowSwitch && identities.length > 1)
              DropdownButton<String>(
                value: shown.id,
                underline: const SizedBox.shrink(),
                items: [
                  for (final id in identities)
                    DropdownMenuItem(
                      value: id.id,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              color: Skins.byId(id.skinId)
                                  .effectiveColor(brightness),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(id.displayName),
                        ],
                      ),
                    ),
                ],
                onChanged: (newId) {
                  if (newId == null || newId == shown.id) return;
                  final picked =
                      identities.firstWhere((i) => i.id == newId);
                  appState.switchIdentity(picked);
                },
              ),
          ],
        ),
      ),
    );
  }
}
