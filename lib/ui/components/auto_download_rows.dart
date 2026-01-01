// The rows for automatic loading (v4_2 §9.4 "Automatic loading", §24.4.5):
// one size limit per type, "images without size limit" and mobile data. The
// device settings and the settings of every chat, group and channel show the
// same rows under the same names; in a chat each row starts at "as in the
// device settings" and names the value that applies there.

import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_types.dart';

/// The rows for the settings [device] — or, with [chat], for what one chat
/// sets differently from them. A choice is written into [chat], else into
/// [device], and then [onChanged] is called.
List<Widget> autoDownloadRows(
  AppLocale locale, {
  required MediaSettings device,
  ChatAutoLoad? chat,
  required VoidCallback onChanged,
}) {
  final applies = device.forChat(chat);

  Widget limit(IconData icon, String key, int ofDevice, int? ofChat,
          void Function(int?) set) =>
      _LimitRow(
        icon: icon,
        label: locale.get(key),
        ofDevice: ofDevice,
        inChat: chat != null,
        ofChat: ofChat,
        onChosen: (v) {
          set(v);
          onChanged();
        },
      );

  Widget onOff(IconData icon, String key, bool ofDevice, bool? ofChat,
          void Function(bool?) set, {bool enabled = true}) =>
      _OnOffRow(
        icon: icon,
        label: locale.get(key),
        explanation: locale.get('${key}_sub'),
        ofDevice: ofDevice,
        inChat: chat != null,
        ofChat: ofChat,
        enabled: enabled,
        onChosen: (v) {
          set(v);
          onChanged();
        },
      );

  return [
    limit(
        Icons.image,
        'media_images',
        device.maxAutoDownloadImage,
        chat?.maxImage,
        (v) => chat != null
            ? chat.maxImage = v
            : device.maxAutoDownloadImage = v!),
    // With the limit for images at 0 no image loads by itself: there is
    // nothing to lift.
    onOff(
        Icons.photo_size_select_large,
        'media_images_no_limit',
        device.imagesWithoutLimit,
        chat?.imagesWithoutLimit,
        (v) => chat != null
            ? chat.imagesWithoutLimit = v
            : device.imagesWithoutLimit = v!,
        enabled: applies.maxAutoDownloadImage > 0),
    limit(
        Icons.videocam,
        'media_videos',
        device.maxAutoDownloadVideo,
        chat?.maxVideo,
        (v) => chat != null
            ? chat.maxVideo = v
            : device.maxAutoDownloadVideo = v!),
    limit(
        Icons.insert_drive_file,
        'media_files',
        device.maxAutoDownloadFile,
        chat?.maxFile,
        (v) =>
            chat != null ? chat.maxFile = v : device.maxAutoDownloadFile = v!),
    limit(
        Icons.mic,
        'media_voice',
        device.maxAutoDownloadVoice,
        chat?.maxVoice,
        (v) => chat != null
            ? chat.maxVoice = v
            : device.maxAutoDownloadVoice = v!),
    onOff(
        Icons.cell_tower,
        'media_mobile_download',
        device.autoDownloadOnMobile,
        chat?.onMobile,
        (v) => chat != null
            ? chat.onMobile = v
            : device.autoDownloadOnMobile = v!),
  ];
}

const _mb = 1024 * 1024;
const _limits = [0, _mb, 5 * _mb, 10 * _mb, 25 * _mb, 50 * _mb, 100 * _mb];

String _size(AppLocale locale, int bytes) =>
    bytes == 0 ? locale.get('off') : '${bytes ~/ _mb} MB';

String _asDevice(AppLocale locale, String value) =>
    locale.get('media_as_device').replaceAll('{value}', value);

class _LimitRow extends StatelessWidget {
  const _LimitRow({
    required this.icon,
    required this.label,
    required this.ofDevice,
    required this.inChat,
    required this.ofChat,
    required this.onChosen,
  });

  final IconData icon;
  final String label;
  final int ofDevice;
  final bool inChat;
  final int? ofChat;
  final void Function(int?) onChosen;

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    if (!inChat) {
      return ListTile(
        leading: Icon(icon),
        title: Text(label),
        trailing: DropdownButton<int>(
          value: _limits.contains(ofDevice) ? ofDevice : _limits.last,
          items: [
            for (final v in _limits)
              DropdownMenuItem(value: v, child: Text(_size(locale, v))),
          ],
          onChanged: (v) {
            if (v != null) onChosen(v);
          },
        ),
      );
    }
    final asDevice = _asDevice(locale, _size(locale, ofDevice));
    return _ChatRow(
      icon: icon,
      label: label,
      shown: ofChat == null ? asDevice : _size(locale, ofChat!),
      // -1: as in the device settings.
      choices: {-1: asDevice, for (final v in _limits) v: _size(locale, v)},
      onChosen: (v) => onChosen(v < 0 ? null : v),
    );
  }
}

class _OnOffRow extends StatelessWidget {
  const _OnOffRow({
    required this.icon,
    required this.label,
    required this.explanation,
    required this.ofDevice,
    required this.inChat,
    required this.ofChat,
    required this.enabled,
    required this.onChosen,
  });

  final IconData icon;
  final String label;
  final String explanation;
  final bool ofDevice;
  final bool inChat;
  final bool? ofChat;
  final bool enabled;
  final void Function(bool?) onChosen;

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    if (!inChat) {
      return SwitchListTile(
        secondary: Icon(icon),
        title: Text(label),
        subtitle: Text(explanation),
        // Locked, it lifts nothing: shown as off, the choice itself stays.
        value: enabled && ofDevice,
        onChanged: enabled ? onChosen : null,
      );
    }
    String name(bool on) => locale.get(on ? 'on' : 'off');
    final asDevice = _asDevice(locale, name(ofDevice));
    // Locked, a deviation can still be taken back.
    return _ChatRow(
      icon: icon,
      label: label,
      shown: !enabled
          ? name(false)
          : ofChat == null
              ? asDevice
              : name(ofChat!),
      choices: {-1: asDevice, if (enabled) 1: name(true), if (enabled) 0: name(false)},
      onChosen: enabled || ofChat != null
          ? (v) => onChosen(v < 0 ? null : v == 1)
          : null,
    );
  }
}

/// One row in the settings of a chat: the value that applies below the name,
/// the choices in a menu, as the other rows of that dialog.
class _ChatRow extends StatelessWidget {
  const _ChatRow({
    required this.icon,
    required this.label,
    required this.shown,
    required this.choices,
    required this.onChosen,
  });

  final IconData icon;
  final String label;
  final String shown;
  final Map<int, String> choices;
  final void Function(int)? onChosen;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(label),
        subtitle: Text(shown),
        enabled: onChosen != null,
        trailing: PopupMenuButton<int>(
          enabled: onChosen != null,
          onSelected: onChosen,
          itemBuilder: (_) => [
            for (final c in choices.entries)
              PopupMenuItem(value: c.key, child: Text(c.value)),
          ],
        ),
      );
}
