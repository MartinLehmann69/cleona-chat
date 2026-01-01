import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:cleona/core/contact/invitation_card_reader.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/ui/components/invitation_card_view.dart';
import 'package:cleona/ui/components/invitation_messages.dart';
import 'package:cleona/ui/components/invitation_redeem.dart';
import 'package:cleona/ui/components/app_screenshot_button.dart';

/// The own invitation card as a separate screen (FAB dialog → "My
/// QR code"). The same view as in the identity details.
///
/// V4.2 §12.4: the card needs no network — therefore no
/// convergence gate stands here any more (V4.1 waited for `ContactSeedBuilder.isReady`).
class QrShowScreen extends StatelessWidget {
  final ICleonaService service;
  const QrShowScreen({super.key, required this.service});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    return Scaffold(
      appBar: AppBar(
          title: Text(locale.get('qr_my_code')),
          actions: const [AppScreenshotButton()]),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: InvitationCardView(
            service: service,
            showShareCleonaButton: true,
          ),
        ),
      ),
    );
  }
}

/// Scan a foreign card or paste its text (V4.2 §15.2, §15.6).
class QrScanScreen extends StatefulWidget {
  final ICleonaService service;
  const QrScanScreen({super.key, required this.service});

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

/// Whether the QR scanner is shown, and if not: why not.
///
/// Owner decision of 10.09.2026: "Scanning follows the camera, not the
/// platform." The camera is asked; only where `mobile_scanner` brings no
/// producer at all does the text input stand from the outset.
enum _ScannerSituation {
  /// The camera has not been asked yet (the start is running).
  checking,

  /// There is a camera, and the package can operate it.
  camera,

  /// No usable camera — named fallback to the text input.
  noCamera,
}

/// Whether `mobile_scanner` brings a producer for the running platform.
/// Looked up in `~/.pub-cache/hosted/pub.dev/mobile_scanner-7.4.2/pubspec.yaml`,
/// `flutter: plugin: platforms:` — android, ios, macos (shared darwin
/// source on Apple Vision since 7.0), web. For Linux and
/// Windows there is no QR decoder in the tree; there the text input stays.
bool get _scannerPacketCarriesPlatform =>
    Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

class _QrScanScreenState extends State<QrScanScreen> {
  /// The finding of a found card — also of an expired or
  /// foreign one, so that the reason becomes visible instead of scanning on.
  InvitationReading? _reading;

  /// Exactly one of the two carries the found card.
  String? _text;
  Uint8List? _packed;

  bool _processing = false;

  /// A request for the shown card was sent once already (S405 V3).
  bool _attempted = false;
  String? _error;
  final _manualController = TextEditingController();
  _ScannerSituation _scannerSituation = _ScannerSituation.checking;

  // Measurement (S423 U-2, gui-14a 14.A01: the scanner read nothing and
  // left no line). One line per DIFFERENT detected code (format and
  // lengths as the key — the scanner reports up to 15 times a second for a
  // code that stays in view), never its content: the card is secret.
  static final _log = CLogger.get('qr-scan', profileDir: AppPaths.dataDir);
  final _detectionsLogged = <String>{};
  int _detections = 0;

  @override
  void initState() {
    super.initState();
    // The camera answers by running or failing
    // (`MobileScanner.errorBuilder`); a separate pre-start took away
    // the camera image on Android (S380, measured in the field).
    _scannerSituation = _scannerPacketCarriesPlatform
        ? _ScannerSituation.camera
        : _ScannerSituation.noCamera;
    _log.info('scanner opened (${_scannerSituation.name})');
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    return Scaffold(
      appBar: AppBar(
          title: Text(locale.get('qr_scan_title')),
          actions: const [AppScreenshotButton()]),
      body: SafeArea(
        top: false,
        child: _reading != null
            ? _buildResult(context, locale, _reading!)
            : switch (_scannerSituation) {
                _ScannerSituation.checking =>
                  const Center(child: CircularProgressIndicator()),
                _ScannerSituation.camera => _buildCameraScanner(context, locale),
                _ScannerSituation.noCamera => _buildManualInput(context, locale),
              },
      ),
    );
  }

  /// [scanned]: read by the camera — then a redeemable card without expiry
  /// warning sends at once (S405 V3, [InvitationRedeem.sendsAtOnce]).
  void _found(InvitationReading r,
      {String? text, Uint8List? packed, bool scanned = false}) {
    setState(() {
      _reading = r;
      _text = text;
      _packed = packed;
      _error = null;
      _attempted = false;
    });
    if (scanned && InvitationRedeem.sendsAtOnce(r)) _send();
  }

  void _onDetect(BarcodeCapture capture, AppLocale locale) {
    if (_reading != null) return;
    for (final barcode in capture.barcodes) {
      // §15.2: the card stands in binary form in the QR code. The decoded
      // payload without QR header/padding: on Android the ML Kit bytes (the
      // same value 6.x delivered as `rawBytes`), on iOS/macOS the payload
      // Vision decodes (mobile_scanner 7.2+, `rawDecodedBytes`).
      final raw = switch (barcode.rawDecodedBytes) {
        DecodedBarcodeBytes(:final bytes) => bytes,
        DecodedVisionBarcodeBytes(:final bytes) => bytes,
        null => null,
      };
      _detections++;
      final key = '${barcode.format.name} raw=${raw?.length ?? 0} B '
          'text=${barcode.rawValue?.length ?? 0} chars';
      if (_detectionsLogged.length < 20 && _detectionsLogged.add(key)) {
        _log.info('detected: $key');
      }
      if (raw != null && raw.isNotEmpty) {
        final bytes = Uint8List.fromList(raw);
        final r = InvitationRedeem.readBytes(bytes);
        if (InvitationRedeem.isCard(r)) {
          _found(r, packed: bytes, scanned: true);
          return;
        }
      }
      // A QR code that carries the TEXT FORM (§15.2: "or 128–195 base64url
      // characters") comes as a string.
      final value = barcode.rawValue;
      if (value != null && value.isNotEmpty) {
        final r = InvitationRedeem.readText(value);
        if (InvitationRedeem.isCard(r)) {
          _found(r, text: value, scanned: true);
          return;
        }
        // A blurry image is not a finding; a recognisably broken
        // invitation is — it is named, scanning continues anyway.
        if (r.error != InvitationReadError.notFound && mounted) {
          setState(() => _error = InvitationRedeem.errorOf(locale, r));
        }
      }
    }
  }

  Widget _buildCameraScanner(BuildContext context, AppLocale locale) {
    return Column(
      children: [
        Expanded(
          child: MobileScanner(
            // NO `controller:` — only a self-created controller attaches
            // the lifecycle observer (S380; in 7.x `useAppLifecycleState`,
            // default true, applies to exactly that case).
            errorBuilder: (context, error) {
              debugPrint('[QR-SCAN] camera not available: '
                  '${error.errorCode} ${error.errorDetails?.message ?? ""}');
              return _buildManualInput(context, AppLocale.read(context));
            },
            onDetect: (capture) => _onDetect(capture, locale),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Text(locale.get('qr_scan_instruction'),
                  textAlign: TextAlign.center),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!,
                    textAlign: TextAlign.center,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => _ManualInputScreen(
                      onParsed: (r, text) {
                        _found(r, text: text);
                        Navigator.pop(context);
                      },
                    ),
                  ),
                ),
                child: Text(locale.get('qr_manual_input')),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildManualInput(BuildContext context, AppLocale locale) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          Icon(
              _scannerSituation == _ScannerSituation.noCamera
                  ? Icons.no_photography_outlined
                  : Icons.qr_code_2,
              size: 64,
              color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 16),
          Text(locale.get('qr_manual_input'),
              style: Theme.of(context).textTheme.titleMedium),
          if (_scannerSituation == _ScannerSituation.noCamera) ...[
            const SizedBox(height: 8),
            Text(locale.get('qr_no_camera'),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall),
          ],
          const SizedBox(height: 16),
          TextField(
            controller: _manualController,
            decoration: InputDecoration(
              labelText: locale.get('card_paste_label'),
              hintText: 'cleona:2:…',
              border: const OutlineInputBorder(),
            ),
            minLines: 2,
            maxLines: 4,
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () {
              final input = _manualController.text;
              final r = InvitationRedeem.readText(input);
              if (InvitationRedeem.isCard(r)) {
                _found(r, text: input);
              } else {
                setState(() => _error = InvitationRedeem.errorOf(locale, r));
              }
            },
            child: Text(locale.get('card_send_request')),
          ),
        ],
      ),
    );
  }

  Widget _buildResult(
      BuildContext context, AppLocale locale, InvitationReading r) {
    final scheme = Theme.of(context).colorScheme;
    // The reason stands BEFORE the button, not behind it (S380): a button that
    // certainly fails is not an offer.
    final lock = InvitationRedeem.errorOf(locale, r);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.person_add, size: 64, color: scheme.primary),
            const SizedBox(height: 16),
            Text(locale.get('card_scan_found'),
                style: Theme.of(context).textTheme.headlineSmall),
            if (r.card != null) ...[
              const SizedBox(height: 8),
              Text(invitationFingerprintText(locale, r.card!.fingerprint),
                  style:
                      const TextStyle(fontFamily: 'monospace', fontSize: 13)),
            ],
            if (lock != null) ...[
              const SizedBox(height: 8),
              Text(lock,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: scheme.error)),
            ] else if (r.expiresSoon) ...[
              // §15.3: „reading the card warns … rather than proceeding
              // without comment".
              const SizedBox(height: 8),
              Text(invitationExpiryWarning(locale, r.hoursLeft!),
                  textAlign: TextAlign.center),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: (_processing || lock != null) ? null : _send,
              icon: _processing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.person_add),
              // After a failed attempt the same button sends again (S405 V3).
              label: Text(locale.get(
                  _attempted ? 'card_send_again' : 'card_send_request')),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => setState(() {
                _reading = null;
                _text = null;
                _packed = null;
                _error = null;
              }),
              child: Text(locale.get('qr_scan_again')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _send() async {
    final locale = AppLocale.read(context);
    final messenger = ScaffoldMessenger.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    final navigator = Navigator.of(context);
    setState(() {
      _processing = true;
      _attempted = true;
    });
    final ok = await InvitationRedeem.send(
      service: widget.service,
      messenger: messenger,
      locale: locale,
      errorColor: errorColor,
      text: _text,
      packed: _text == null ? _packed : null,
    );
    if (!mounted) return;
    if (ok) {
      navigator.pop();
    } else {
      setState(() => _processing = false);
    }
  }

  @override
  void dispose() {
    _log.info('scanner closed after $_detections detected code(s)'
        '${_reading != null ? ', a card was read' : ''}');
    _manualController.dispose();
    super.dispose();
  }
}

/// Text input as a separate screen (reachable from the camera scanner).
class _ManualInputScreen extends StatefulWidget {
  final void Function(InvitationReading reading, String text) onParsed;
  const _ManualInputScreen({required this.onParsed});

  @override
  State<_ManualInputScreen> createState() => _ManualInputScreenState();
}

class _ManualInputScreenState extends State<_ManualInputScreen> {
  final _controller = TextEditingController();
  String? _error;

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    return Scaffold(
      appBar: AppBar(
          title: Text(locale.get('qr_manual_input')),
          actions: const [AppScreenshotButton()]),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              TextField(
                controller: _controller,
                decoration: InputDecoration(
                  labelText: locale.get('card_paste_label'),
                  hintText: 'cleona:2:…',
                  border: const OutlineInputBorder(),
                ),
                minLines: 2,
                maxLines: 4,
                autofocus: true,
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () {
                  final input = _controller.text;
                  final r = InvitationRedeem.readText(input);
                  if (InvitationRedeem.isCard(r)) {
                    widget.onParsed(r, input);
                  } else {
                    setState(
                        () => _error = InvitationRedeem.errorOf(locale, r));
                  }
                },
                child: Text(locale.get('card_send_request')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}
