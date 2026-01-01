/// NAT-Troubleshooting-Wizard — Step 3: Instructions + "Jetzt pruefen" (§27.9.2).
///
/// Renders resolved i18n steps + admin-URL hints (clickable via url_launcher),
/// plus a "Jetzt pruefen" action that calls the service-side recheck and
/// displays the result inline. Explicit close via "Fertig" — no auto-close.
///
/// Beside the IPv4 port forward it shows a section for IPv6 (e.g. DS-Lite,
/// where the connection has no own public IPv4 and a forward does not
/// help): the steps for a firewall allow rule (pinhole, §7.3) for this
/// device and the UDP port, the port, and the device's global IPv6 address
/// when it is known. All IPv6 step texts are drafts whose menu paths may
/// differ per firmware; a visible hint says so (S440 E-3).
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:cleona/main.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/platform/router_db.dart';
import 'package:cleona/core/util/local_addresses.dart'
    show isExternallyReachable;
import 'package:cleona/ui/components/app_screenshot_button.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_dialog.dart'
    show NatCarrierNatNote, NatNote, NatRouterRefusedNote;

enum _CheckState { idle, running, success, fail }

/// The global IPv6 address of THIS device that a router allow rule has to
/// name, or `null` when none is known.
///
/// Only an address that sits on one of the device's own interfaces counts
/// ([localAddresses] = `ICleonaService.localIps`: link-local and tunnel
/// forms already left out); a ULA (`fc00::/7`) and every other form that
/// nobody outside reaches is dropped ([isExternallyReachable]). An observed
/// public address ([publicAddress], §7.3) is preferred only when it is one
/// of these own addresses — an address a neighbour saw that does not belong
/// to the device is never shown, the caller shows a hint instead.
String? ownGlobalIpv6(Iterable<String> localAddresses, String? publicAddress) {
  final own = <String>[];
  for (final address in localAddresses) {
    if (!address.contains(':')) continue;
    if (!isExternallyReachable(address)) continue;
    own.add(address.split('%').first);
  }
  if (own.isEmpty) return null;
  final observed = publicAddress?.trim().toLowerCase();
  if (observed != null && observed.contains(':')) {
    for (final address in own) {
      if (address.toLowerCase() == observed) return address;
    }
  }
  return own.first;
}

class NatWizardInstructionsScreen extends StatefulWidget {
  final RouterDbEntry entry;
  final int currentPort;
  final String? localIp;
  final Future<bool> Function() onRecheck;

  /// IPv4 is evidenced behind CGNAT/DS-Lite (S447 B-2): the note
  /// `nat_wizard_cgnat_info` stands above the IPv4 steps — they cannot
  /// help, the IPv6 section below can.
  final bool carrierNat;

  /// The own router refused the forward (`RouterReport.refused`, S447 B-2).
  final bool routerRefused;

  /// The desktop system whose own firewall the section "This computer's
  /// firewall" (S447 B-3) addresses: 'linux', 'macos', or `null` for none
  /// (Windows has its own banner, phones have no such firewall). Defaults to
  /// the running platform; a test hands one in.
  final String? hostFirewallOs;

  NatWizardInstructionsScreen({
    super.key,
    required this.entry,
    required this.currentPort,
    required this.localIp,
    required this.onRecheck,
    this.carrierNat = false,
    this.routerRefused = false,
    String? hostFirewallOs,
  }) : hostFirewallOs = hostFirewallOs ?? _runningFirewallOs;

  static String? get _runningFirewallOs {
    if (kIsWeb) return null;
    if (Platform.isLinux) return 'linux';
    if (Platform.isMacOS) return 'macos';
    return null;
  }

  @override
  State<NatWizardInstructionsScreen> createState() =>
      _NatWizardInstructionsScreenState();
}

class _NatWizardInstructionsScreenState
    extends State<NatWizardInstructionsScreen> {
  _CheckState _state = _CheckState.idle;

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // Silently ignore — user sees the URL anyway and can type it manually.
    }
  }

  Future<void> _copy(BuildContext context, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!context.mounted) return;
    final locale = AppLocale.read(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(locale.get('copied_to_clipboard')),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _runRecheck() async {
    setState(() => _state = _CheckState.running);
    final ok = await widget.onRecheck();
    if (!mounted) return;
    setState(() => _state = ok ? _CheckState.success : _CheckState.fail);
  }

  /// Split multi-line i18n text into individual step lines, skipping blanks.
  List<String> _splitSteps(String raw) {
    return raw
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
  }

  Widget _buildUrlHint(BuildContext context, String url) {
    final entry = widget.entry;
    final displayUrl =
        entry.deeplinkPath != null ? '$url${entry.deeplinkPath}' : url;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          const Icon(Icons.open_in_new, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: InkWell(
              onTap: () => _openUrl(displayUrl),
              child: Text(
                displayUrl,
                style: TextStyle(
                  color: theme.colorScheme.primary,
                  decoration: TextDecoration.underline,
                  fontFamily: 'monospace',
                  fontSize: 13,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: AppLocale.read(context).get('copy_to_clipboard'),
            icon: const Icon(Icons.copy, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: () => _copy(context, displayUrl),
          ),
        ],
      ),
    );
  }

  /// Numbered step list (one line of the i18n text per step).
  List<Widget> _buildStepList(ThemeData theme, List<String> steps) {
    return List.generate(steps.length, (i) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 28,
              child: Text(
                '${i + 1}.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Expanded(child: Text(steps[i])),
          ],
        ),
      );
    });
  }

  /// The IPv6 section: heading, firmware hint, port + own IPv6 address
  /// (or a hint when none is known), then the IPv6 steps of this router.
  List<Widget> _buildIpv6Section(
    BuildContext context,
    AppLocale locale,
    ThemeData theme,
    String port,
  ) {
    final service = context.watch<CleonaAppState?>()?.service;
    final ipv6 = service == null
        ? null
        : ownGlobalIpv6(service.localIps, service.publicIp);
    final steps = _splitSteps(locale.get(widget.entry.ipv6StepsI18nKey));
    const mono = TextStyle(fontFamily: 'monospace', fontSize: 14);
    return [
      const SizedBox(height: 24),
      Text(
        locale.get('nat_wizard_ipv6_heading'),
        style: theme.textTheme.titleSmall,
      ),
      const SizedBox(height: 8),
      Card(
        color: theme.colorScheme.tertiaryContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline,
                  size: 18, color: theme.colorScheme.onTertiaryContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  locale.get('nat_wizard_ipv6_firmware_hint'),
                  style:
                      TextStyle(color: theme.colorScheme.onTertiaryContainer),
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 8),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('${locale.get('nat_wizard_port_label')}: '),
                  SelectableText(port, style: mono),
                  IconButton(
                    tooltip: locale.get('copy_to_clipboard'),
                    icon: const Icon(Icons.copy, size: 16),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _copy(context, port),
                  ),
                ],
              ),
              if (ipv6 != null)
                Row(
                  children: [
                    Text('${locale.get('nat_wizard_ipv6_address_label')}: '),
                    Expanded(child: SelectableText(ipv6, style: mono)),
                    IconButton(
                      tooltip: locale.get('copy_to_clipboard'),
                      icon: const Icon(Icons.copy, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _copy(context, ipv6),
                    ),
                  ],
                )
              else ...[
                const SizedBox(height: 4),
                Text('${locale.get('nat_wizard_ipv6_address_label')}:'),
                const SizedBox(height: 2),
                Text(
                  locale.get('nat_wizard_ipv6_address_unknown'),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 8),
      ..._buildStepList(theme, steps),
    ];
  }

  /// S447 B-3: the computer's own firewall on Linux and macOS. Whether it
  /// blocks incoming UDP on the port cannot be evidenced without root (ufw's
  /// rules, nftables and iptables need it), so the section names what to
  /// allow and, on Linux, the commands with this port — nothing is asked of
  /// the system, no root right is requested. Windows has its own check and
  /// banner (`windows_firewall_banner.dart`).
  List<Widget> _buildPcFirewallSection(
    BuildContext context,
    AppLocale locale,
    ThemeData theme,
    String port,
  ) {
    final os = widget.hostFirewallOs;
    if (os != 'linux' && os != 'macos') return const [];
    const mono = TextStyle(fontFamily: 'monospace', fontSize: 13);
    // Shell commands, not prose: they are the same in every language.
    final commands = os == 'linux'
        ? <String>[
            'sudo ufw allow $port/udp',
            'sudo firewall-cmd --permanent --add-port=$port/udp && '
                'sudo firewall-cmd --reload',
          ]
        : const <String>[];
    return [
      const SizedBox(height: 24),
      Text(
        locale.get('nat_wizard_pc_firewall_heading'),
        key: const ValueKey('nat-instructions-pc-firewall'),
        style: theme.textTheme.titleSmall,
      ),
      const SizedBox(height: 8),
      Text(locale.get(os == 'linux'
          ? 'nat_wizard_pc_firewall_linux'
          : 'nat_wizard_pc_firewall_macos')),
      for (final c in commands)
        Row(
          children: [
            Expanded(child: SelectableText(c, style: mono)),
            IconButton(
              tooltip: locale.get('copy_to_clipboard'),
              icon: const Icon(Icons.copy, size: 16),
              visualDensity: VisualDensity.compact,
              onPressed: () => _copy(context, c),
            ),
          ],
        ),
    ];
  }

  Widget _buildStatusBanner(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);

    switch (_state) {
      case _CheckState.idle:
        return const SizedBox.shrink();
      case _CheckState.running:
        return Card(
          color: theme.colorScheme.surfaceContainerHighest,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(locale.get('nat_wizard_check_running')),
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
              ],
            ),
          ),
        );
      case _CheckState.success:
        return Card(
          color: Colors.green.shade100,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(Icons.check_circle, color: Colors.green.shade700),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    locale.get('nat_wizard_check_success'),
                    style: TextStyle(color: Colors.green.shade900),
                  ),
                ),
              ],
            ),
          ),
        );
      case _CheckState.fail:
        return Card(
          color: Colors.red.shade100,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(Icons.error, color: Colors.red.shade700),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    locale.get('nat_wizard_check_fail'),
                    style: TextStyle(color: Colors.red.shade900),
                  ),
                ),
              ],
            ),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    final theme = Theme.of(context);
    final entry = widget.entry;

    final stepsRaw = locale.get(entry.stepsI18nKey);
    final notesRaw = locale.get(entry.notesI18nKey);
    final steps = _splitSteps(stepsRaw);
    final hasNotes = notesRaw.isNotEmpty && notesRaw != entry.notesI18nKey;

    final port = widget.currentPort.toString();
    final ip = widget.localIp ?? '—';

    final isChecking = _state == _CheckState.running;

    return Scaffold(
      appBar: AppBar(
          title: Text(entry.displayName),
          actions: const [AppScreenshotButton()]),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (widget.carrierNat) ...[
              const NatCarrierNatNote(key: ValueKey('nat-instructions-cgnat')),
              const SizedBox(height: 8),
            ],
            if (widget.routerRefused) ...[
              const NatRouterRefusedNote(
                  key: ValueKey('nat-instructions-router-refused')),
              const SizedBox(height: 8),
            ],
            // Copy-values reminder card (what the user has to enter).
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      locale.get('nat_wizard_values_hint'),
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text('${locale.get('nat_wizard_port_label')}: '),
                        SelectableText(
                          port,
                          style: const TextStyle(
                              fontFamily: 'monospace', fontSize: 14),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy, size: 16),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _copy(context, port),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Text('${locale.get('nat_wizard_local_ip_label')}: '),
                        Expanded(
                          child: SelectableText(
                            ip,
                            style: const TextStyle(
                                fontFamily: 'monospace', fontSize: 14),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy, size: 16),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _copy(context, ip),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            // S447 B-4: a fixed IPv4 address for this device, else the
            // forward points elsewhere after a new DHCP lease (phones above
            // all); the router's own menu path where the entry names one.
            const SizedBox(height: 8),
            const NatNote(
                key: ValueKey('nat-instructions-fixed-ip'),
                textKey: 'nat_wizard_fixed_ip_hint'),
            if (entry.fixedIpI18nKey != null)
              NatNote(
                  key: const ValueKey('nat-instructions-fixed-ip-router'),
                  textKey: entry.fixedIpI18nKey!),
            // S447 B-6: let the router grant the forward itself by UPnP
            // (FRITZ!Box: "Permit independent port sharing").
            if (entry.upnpHintI18nKey != null)
              NatNote(
                  key: const ValueKey('nat-instructions-upnp-hint'),
                  textKey: entry.upnpHintI18nKey!),
            const SizedBox(height: 16),
            if (entry.adminUrlHints.isNotEmpty) ...[
              Text(
                locale.get('nat_wizard_admin_url_hint'),
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 4),
              ...entry.adminUrlHints.map((u) => _buildUrlHint(context, u)),
              const SizedBox(height: 16),
            ],
            Text(
              locale.get('nat_wizard_steps_heading'),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            ..._buildStepList(theme, steps),
            if (hasNotes) ...[
              const SizedBox(height: 16),
              Card(
                color: theme.colorScheme.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        locale.get('nat_wizard_notes_heading'),
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.onSecondaryContainer,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        notesRaw,
                        style: TextStyle(
                          color: theme.colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            ..._buildIpv6Section(context, locale, theme, port),
            ..._buildPcFirewallSection(context, locale, theme, port),
            const SizedBox(height: 24),
            _buildStatusBanner(context),
            const SizedBox(height: 16),
            FilledButton.icon(
              icon: isChecking
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
              label: Text(locale.get('nat_wizard_check_now')),
              onPressed: isChecking ? null : _runRecheck,
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: isChecking ? null : () => Navigator.of(context).pop(),
              child: Text(locale.get('nat_wizard_done')),
            ),
          ],
        ),
      ),
    );
  }
}
