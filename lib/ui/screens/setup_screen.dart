// ignore_for_file: depend_on_referenced_packages, use_build_context_synchronously, deprecated_member_use
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:printing/printing.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/crypto/keyring_service.dart';
import 'package:cleona/core/crypto/seed_phrase.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/platform/first_start_wipe.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/ui/components/language_selector.dart';
import 'package:cleona/ui/components/reconcile_widgets.dart';
import 'package:cleona/ui/components/app_screenshot_button.dart';
import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/ui/date_format.dart' as df;
import 'package:cleona/ui/focus_trace.dart';

class SetupScreen extends StatefulWidget {
  /// S413 (finding D): the master seed is present but not readable and no
  /// takeover can read it (`CleonaAppState.seedRestoreOnlyDue`). Then only
  /// the restore from the 24 words is offered — a new setup would be
  /// refused anyway (`generateSeedPhrase`, §4.5.2).
  final bool restoreOnly;

  const SetupScreen({super.key, this.restoreOnly = false});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _nameController = TextEditingController();
  bool _loading = false;
  String? _error;
  Future<dynamic>? _pqPrewarmFuture;

  /// §13.3.4 (D-103): identities this device removed because a recovery on
  /// another device retired them — shown until the user dismisses the
  /// notice (marked as read in the device database, local only). Read
  /// once; nothing readable is nothing to show.
  late List<({String name, DateTime at})> _retired = _retiredUnseen();

  List<({String name, DateTime at})> _retiredUnseen() {
    try {
      return [
        for (final r in IdentityManager().retiredIdentities())
          if (!r.seen) (name: r.name, at: r.at)
      ];
    } on Object {
      return const [];
    }
  }

  void _retiredDismiss() {
    try {
      IdentityManager().retiredIdentitiesSeen();
    } on Object {
      // Not writable: the notice comes again at the next start.
    }
    setState(() => _retired = const []);
  }

  /// §14.4 (S422): this device was locked out by the user's other devices
  /// and removed every identity on itself — the interface says why, once.
  late bool _lockedOut = _lockedOutUnseen();

  bool _lockedOutUnseen() {
    try {
      final n = IdentityManager().lockedOutSelf();
      return n != null && !n.seen;
    } on Object {
      return false;
    }
  }

  void _lockedOutDismiss() {
    try {
      IdentityManager().lockedOutSelfSeen();
    } on Object {
      // Not writable: the notice comes again at the next start.
    }
    setState(() => _lockedOut = false);
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final material = MaterialLocalizations.of(context);

    return Scaffold(
      body: SafeArea(child: Stack(
        children: [
          // Language selector top-right
          Positioned(
            top: 8,
            right: 16,
            child: const LanguageSelector(),
          ),
          Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.lock_outline,
                  size: 64,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 16),
                Text(
                  'Cleona Chat',
                  style: Theme.of(context).textTheme.headlineLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  locale.get('app_subtitle'),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 32),
                if (_lockedOut)
                  LockedOutNotice(onDismiss: _lockedOutDismiss),
                for (var i = 0; i < _retired.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            locale.tr('identity_retired', {
                              'name': _retired[i].name,
                              'date': df.formatDateNumeric(_retired[i].at, locale),
                            }),
                            key: Key('setup_identity_retired_$i'),
                          ),
                        ),
                        if (i == 0)
                          IconButton(
                            key: const Key('setup_identity_retired_dismiss'),
                            icon: const Icon(Icons.close),
                            tooltip: material.closeButtonTooltip,
                            onPressed: _retiredDismiss,
                          ),
                      ],
                    ),
                  ),
                if (widget.restoreOnly) ...[
                  Text(
                    locale.get('keyring_unreadable_restore_hint'),
                    textAlign: TextAlign.center,
                  ),
                ] else ...[
                TextField(
                  controller: _nameController,
                  decoration: InputDecoration(
                    labelText: locale.get('your_name'),
                    hintText: locale.get('your_name_hint'),
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.person),
                  ),
                  autofocus: true,
                  onSubmitted: (_) => _start(),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    _error!,
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ],
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _loading ? null : _start,
                  icon: _loading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow),
                  label: Text(_loading ? locale.get('starting') : locale.get('start')),
                ),
                ],
                const SizedBox(height: 16),
                // §13.0 (S449 E-10 way a): the words make this a further
                // device while another one lives, and recover otherwise —
                // the button names what the user has, not what follows.
                OutlinedButton.icon(
                  key: const Key('setup_have_words'),
                  onPressed: _loading ? null : _showRestore,
                  icon: const Icon(Icons.restore),
                  label: Text(locale.get('join_have_words')),
                ),
              ],
            ),
          ),
        ),
          ), // Center
        ], // Stack children
      )), // SafeArea + Stack
    );
  }

  Future<void> _start() async {
    final locale = AppLocale.read(context);
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _error = locale.get('please_enter_name'));
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    // Diagnostic timestamps (E2E gui-00 0.06 91.5s timeout analysis).
    // debugPrint survives Flutter Linux Release; stderr.writeln is swallowed.
    final sw = Stopwatch()..start();
    void log(String phase) {
      debugPrint('[setup-timing] t=${sw.elapsedMilliseconds}ms $phase');
    }
    log('start');

    try {
      // Create identity via IdentityManager
      final identityMgr = IdentityManager();

      if (!identityMgr.hasMasterSeed()) {
        final words = identityMgr.generateSeedPhrase();
        log('seed-phrase generated');
        // Kick off deterministic PQ keygen NOW — runs in a background isolate
        // and overlaps with the seed-phrase dialog. On slow VMs the keygen
        // takes 15-30s; the dialog reading time covers most of it.
        final masterSeed = identityMgr.loadMasterSeed()!;
        final hdIndex = identityMgr.nextHdIndex();
        final pqFuture = identityMgr.preWarmPqKeysDeterministic(masterSeed, hdIndex);
        setState(() { _pqPrewarmFuture = pqFuture; });
        log('deterministic prewarm kicked (hdIndex=$hdIndex)');
        if (mounted) {
          await _showSeedPhraseBackup(words);
          log('seed-dialog dismissed');
        }
      } else {
        // Seed already exists (restore/re-create case). Still use
        // deterministic prewarm — random keys would be discarded by
        // _preGenerateKeys because masterSeed != null.
        final masterSeed = identityMgr.loadMasterSeed()!;
        final hdIndex = identityMgr.nextHdIndex();
        final pqFuture = identityMgr.preWarmPqKeysDeterministic(masterSeed, hdIndex);
        setState(() { _pqPrewarmFuture = pqFuture; });
        log('deterministic prewarm kicked (existing seed, hdIndex=$hdIndex)');
      }

      final identity = await identityMgr.createIdentity(name);
      log('createIdentity returned (nodeIdHex=${identity.nodeIdHex ?? "null"})');
      identityMgr.setActiveIdentity(identity);

      final appState = context.read<CleonaAppState>();
      await appState.initialize();
      log('appState.initialize returned');
    } catch (e, st) {
      debugPrint('[setup-timing] t=${sw.elapsedMilliseconds}ms EXCEPTION: $e');
      debugPrint('$st');
      if (mounted) {
        setState(() {
          _loading = false;
          _error = locale.tr('error_generic', {'error': '$e'});
        });
      }
    }
  }

  Future<void> _showSeedPhraseBackup(List<String> words) async {
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final locale = AppLocale.of(ctx);
        return PopScope(
          canPop: false,
          child: AlertDialog(
          title: Text(locale.get('your_recovery_phrase')),
          content: SizedBox(
            width: 400,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(ctx).colorScheme.errorContainer.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          locale.get('seed_phrase_backup_warning'),
                          style: const TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 8),
                        // v4_1 §13.8: "this limit must be communicated to
                        // the user actively and unambiguously during
                        // onboarding and at the seed display." Until S361
                        // this place only said "only backup" — the
                        // LIMIT (phrase plus all devices gone = no
                        // recovery, and no circle of contacts
                        // helps) stood nowhere. Second mandatory place:
                        // the same line in the settings dialog
                        // (`settings_screen.dart`, `_SeedPhraseDialog`).
                        Text(
                          locale.get('social_recovery_gone_body'),
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        // S363, measurement question 2: THE AVAILABILITY PRICE
                        // BELONGS BEFORE THE DECISION — and the
                        // decision is made HERE, at this one
                        // button ("I have written them down"). The
                        // lock from point 1 makes the copy in the device
                        // fragile: a removed or changed
                        // screen lock destroys the auth-bound
                        // key and with it the 24 words. Until now this
                        // was only said afterwards
                        // (`seed_phrase_gate_invalidated`), i.e. exactly when
                        // there is nothing left to decide. Only on
                        // a build WITH the lock; on the desktop
                        // the sentence would be wrong.
                        if (IdentityManager().hasDeviceGate) ...[
                          const SizedBox(height: 8),
                          Text(
                            locale.get('seed_phrase_device_copy_note'),
                            style: const TextStyle(fontSize: 13),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: List.generate(words.length, (i) {
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${i + 1}. ${words[i]}',
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                        ),
                      );
                    }),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton.icon(
              icon: const Icon(Icons.copy, size: 16),
              label: Text(locale.get('copy')),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: words.join(' ')));
                ScaffoldMessenger.of(ctx).showSnackBar(
                  SnackBar(content: Text(locale.get('copied_to_clipboard'))),
                );
              },
            ),
            TextButton.icon(
              icon: const Icon(Icons.print, size: 16),
              label: Text(locale.get('print')),
              onPressed: () => _printSeedPhrase(words),
            ),
            FutureBuilder<dynamic>(
              future: _pqPrewarmFuture,
              builder: (ctx, snap) {
                final ready = snap.connectionState == ConnectionState.done;
                return FilledButton(
                  onPressed: ready ? () => Navigator.of(ctx).pop() : null,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!ready) ...[
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Theme.of(ctx).colorScheme.onPrimary),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Text(locale.get('i_have_noted_them')),
                    ],
                  ),
                );
              },
            ),
          ],
          ),
        );
      },
    );
  }

  Future<void> _printSeedPhrase(List<String> words) async {
    final doc = pw.Document();
    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4,
      build: (pw.Context ctx) {
        return pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Text('Cleona Recovery Phrase', style: pw.TextStyle(fontSize: 24, fontWeight: pw.FontWeight.bold)),
            pw.SizedBox(height: 8),
            pw.Text('Keep this safe! Anyone with these words can restore your identity.', style: const pw.TextStyle(fontSize: 12)),
            pw.SizedBox(height: 20),
            pw.Wrap(
              spacing: 16,
              runSpacing: 8,
              children: List.generate(words.length, (i) {
                return pw.Container(
                  width: 120,
                  padding: const pw.EdgeInsets.all(6),
                  decoration: pw.BoxDecoration(border: pw.Border.all(width: 0.5)),
                  child: pw.Text('${i + 1}. ${words[i]}', style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
                );
              }),
            ),
            pw.SizedBox(height: 30),
            pw.Text('Date: ${DateTime.now().toString().substring(0, 10)}', style: const pw.TextStyle(fontSize: 10)),
          ],
        );
      },
    ));
    await Printing.layoutPdf(onLayout: (format) => doc.save());
  }

  void _showRestore() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const _RestoreScreen()),
    );
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }
}

/// Screen for restoring identity from a 24-word seed phrase.
class _RestoreScreen extends StatefulWidget {
  const _RestoreScreen();

  @override
  State<_RestoreScreen> createState() => _RestoreScreenState();
}

class _RestoreScreenState extends State<_RestoreScreen> {
  final List<TextEditingController> _wordControllers =
      List.generate(24, (_) => TextEditingController());
  final _nameController = TextEditingController();
  // S435 E-11 measurement M-1 (00w.05): length and number of text changes
  // per word field on leaving it, never the text — beta desktop builds
  // only, the same switch as the key trace in `main.dart`. Null elsewhere:
  // the fields then keep the focus nodes `TextField` creates itself.
  late final WordFieldTrace? _wordTrace =
      (Platform.isLinux || Platform.isWindows || Platform.isMacOS) &&
              activeNetworkChannel == NetworkChannel.beta
          ? WordFieldTrace(
              CLogger.get('gui-input', profileDir: AppPaths.dataDir).info,
              _wordControllers,
              label: 'restore word field')
          : null;
  bool _loading = false;
  String? _error;
  bool _restoreStarted = false;
  // §13.0 (D-40; S449 E-10 way a): no question up front — while another
  // device lives, the words make this one a further device; otherwise the
  // user chooses "Lock out other devices" afterwards (the enrolment banner
  // on the home screen).

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);

    return Scaffold(
      appBar: AppBar(
          title: Text(locale.get('restore')),
          actions: const [AppScreenshotButton()]),
      body: SafeArea(top: false, child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.restore,
                  size: 48,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 16),
                Text(
                  locale.get('enter_recovery_phrase'),
                  style: Theme.of(context).textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  locale.get('enter_24_words'),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),

                // 24 word input fields in a 3-column grid
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    childAspectRatio: 3.0,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                  ),
                  itemCount: 24,
                  itemBuilder: (ctx, i) {
                    return TextField(
                      controller: _wordControllers[i],
                      focusNode: _wordTrace?.node(i),
                      decoration: InputDecoration(
                        labelText: '${i + 1}',
                        border: const OutlineInputBorder(),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      ),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                      textInputAction: i < 23 ? TextInputAction.next : TextInputAction.done,
                    );
                  },
                ),

                const SizedBox(height: 16),
                TextField(
                  controller: _nameController,
                  decoration: InputDecoration(
                    labelText: locale.get('your_name'),
                    hintText: locale.get('your_name_hint'),
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.person),
                  ),
                ),

                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],

                if (_restoreStarted) ...[
                  const SizedBox(height: 12),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(locale.get('restore_in_progress'),
                              style: Theme.of(context).textTheme.titleSmall),
                          const SizedBox(height: 8),
                          const LinearProgressIndicator(),
                        ],
                      ),
                    ),
                  ),
                ],

                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _loading ? null : _restore,
                  icon: _loading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.restore),
                  label: Text(_loading ? locale.get('restoring') : locale.get('restore')),
                ),
              ],
            ),
          ),
        ),
      )),
    );
  }

  Future<void> _restore() async {
    final locale = AppLocale.read(context);
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _error = locale.get('please_enter_name'));
      return;
    }

    final words = _wordControllers.map((c) => c.text.trim().toLowerCase()).toList();
    if (words.any((w) => w.isEmpty)) {
      setState(() => _error = locale.get('please_enter_all_words'));
      return;
    }

    // Validate seed phrase
    if (!SeedPhrase.isValid(words)) {
      setState(() => _error = locale.get('invalid_recovery_phrase'));
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      // ── §13.5.2 "WIPE BEFORE RECOVERY" — THE SECOND CALL SITE ────
      //
      // v4_1 §13.5.2: "Before the seed is entered, any existing profile
      // data is deleted completely (first-start deletion rule, §21)."
      //
      // **The same building block, a different call.** The first-start path in
      // `IdentityContext.initCrypto` decides by itself and checks the
      // V4.1 markers for that; here the USER decides, and therefore
      // nothing is checked — [FirstStartWipe.wipeBeforeRecovery] deletes
      // unconditionally. Merging the two into one function is
      // the way in which a user action turns into a silent
      // start process (S363 proposal section 10).
      //
      // **The timing, exactly.** §13.5.2 says "before the seed is
      // entered". Here the call stands after the CHECK of the 24 words
      // and before their first PERSISTING: `restoreFromPhrase` is the
      // first line that writes the seed to disk
      // (`identity_manager.dart` `_storeMasterSeed`/`_storeSeedPhrase`).
      // Between input and wipe no profile data is read and
      // none written; deleting earlier would mean sacrificing a profile for
      // an input that turns out to be invalid.
      //
      // **The keyring belongs to it (RB-4, S370).** "deleted
      // completely" does not mean "the files". On Android, iOS and macOS
      // the UI initialised the keyring itself
      // (`main.dart:163-171`) and passes it in. On Linux and Windows
      // the DAEMON owns it, the UI there deliberately runs without
      // `initCrypto` — `isInitialized` is then `false`, and the old
      // entry falls instead because `restoreFromPhrase`
      // right below stores the NEW seed and the next
      // daemon start pulls it into the keyring via `KeyMigration.migrateIfNeeded`
      // (the marker `.keyring_migrated` fell with the wipe).
      FirstStartWipe.wipeBeforeRecovery(AppPaths.dataDir,
          keyring: KeyringService.isInitialized
              ? KeyringService.instance
              : null);

      final identityMgr = IdentityManager();
      identityMgr.restoreFromPhrase(words);
      // §13 (S382): THE ONE PLACE at which an identity arises from the
      // 24-word phrase. Only from here may `restoredFromPhrase`
      // come — it is the answer to "freshly created or
      // restored", and this question can later no longer be reconstructed
      // from any state (a fresh and a
      // restored identity look alike afterwards: seed there,
      // no contacts). Exactly that is where the old probe failed.
      //
      // Whether another device still runs under this phrase is NOT asked
      // here (B-4b, §13.0, D-40): the device searches for the bundle and
      // collects no post until the bundle or the user decides.
      await identityMgr.createIdentity(name, restoredFromPhrase: true);

      setState(() => _restoreStarted = true);

      final appState = context.read<CleonaAppState>();
      await appState.initialize();
      // §13.7: the other identities of the words are found by the
      // derivation run, which this identity opened (`createIdentity`
      // above); it asks at the collection edges, and the host starts each
      // find (`CleonaService.onIdentityFound`).
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = locale.tr('error_generic', {'error': '$e'});
        });
      }
    }
  }

  @override
  void dispose() {
    _wordTrace?.dispose();
    for (final c in _wordControllers) {
      c.dispose();
    }
    _nameController.dispose();
    super.dispose();
  }
}
