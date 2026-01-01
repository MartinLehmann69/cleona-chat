/// The notice in the chat of a public channel this identity reads when its
/// last collection found no fixed neighbour to relay it (v4_2 §16.3, §8.1,
/// §16.2.5 step 4; S446 K8a `CollectEnd.noRelay`). Data:
/// `ICleonaService.channelCannotCollect`; the next collection — an edge,
/// never a clock — sets it anew.
library;

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';

/// A plain line: new posts cannot be collected right now.
class ChannelCannotCollectNotice extends StatelessWidget {
  const ChannelCannotCollectNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('channel_read_cannot_collect'),
      width: double.infinity,
      color: scheme.surfaceContainerHighest,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Icon(Icons.cloud_off, size: 16, color: scheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(locale.get('channel_read_cannot_collect'),
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}
