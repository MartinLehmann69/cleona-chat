import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:provider/provider.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/ipc/ipc_client.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/service/cleona_service.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/storage/channel_index.dart' show channelsVisibleTo;
import 'package:cleona/ui/screens/chat_screen.dart';
import 'package:cleona/ui/screens/system_channel_screen.dart';
import 'package:cleona/ui/screens/contacts_screen.dart';
import 'package:cleona/ui/screens/settings_screen.dart';
import 'package:cleona/ui/components/language_selector.dart';
import 'package:cleona/ui/components/tab_with_badge.dart';
import 'package:cleona/ui/components/system_notice_text.dart';
import 'package:cleona/ui/screens/network_stats_screen.dart';
import 'package:cleona/ui/screens/qr_contact_screen.dart';
import 'package:cleona/ui/theme/skins.dart';
import 'package:cleona/ui/theme/character_profile.dart';
import 'package:cleona/ui/theme/theme_access.dart';
import 'package:cleona/ui/theme/skin_foreground.dart';
import 'package:cleona/ui/components/app_bar_scaffold.dart';
import 'package:cleona/ui/components/chat_list_tile.dart';
import 'package:cleona/ui/components/contact_name.dart';
import 'package:cleona/ui/components/create_group_dialog.dart';
import 'package:cleona/ui/components/reduced_mode_banner.dart';
import 'package:cleona/ui/components/reconcile_widgets.dart';
import 'package:cleona/ui/components/enrolment_banner.dart';
import 'package:cleona/ui/components/distress_panel.dart';
import 'package:cleona/ui/components/windows_firewall_banner.dart';
import 'package:cleona/ui/components/nat_offer_banner.dart';
import 'package:cleona/ui/components/profile_avatar.dart';
import 'package:cleona/ui/screens/identity_detail_screen.dart';
import 'package:cleona/ui/screens/donation_screen.dart';
import 'package:cleona/ui/screens/nfc_exchange_screen.dart';
import 'package:cleona/ui/screens/calendar_screen.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_dialog.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_router_select_screen.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_instructions_screen.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_flow.dart';
import 'package:cleona/core/platform/router_db.dart';
import 'package:cleona/core/contact/nfc_platform_bridge.dart' show isNfcAvailable;
import 'package:cleona/core/channels/system_channels.dart' as sys_ch;
import 'package:cleona/ui/components/invitation_pending.dart';
import 'package:cleona/ui/components/invitation_messages.dart'
    show invitationExpiryWarning;
import 'package:cleona/ui/components/invitation_redeem.dart';
import 'package:cleona/core/contact/channel_uri.dart';
import 'package:share_plus/share_plus.dart';
import 'package:cleona/core/service/gui_device_setting.dart';
import 'package:cleona/core/tray/tray_status.dart';
import 'package:cleona/ui/components/skin_fab.dart';
import 'package:cleona/ui/components/share_cleona_dialog.dart';
import 'package:cleona/ui/date_format.dart' as df;
import 'package:cleona/ui/components/app_screenshot_button.dart';
import 'package:cleona/ui/components/moderation_notices.dart'
    show badgeLabelKey, formatModerationInstant;
import 'package:cleona/ui/components/moderation_requests.dart'
    show JuryRequestCard, kJuryVotingAttached, openJuryRequests;

/// The languages the create-channel dialog offers: those of the app (§24.1).
/// §16.3: a public channel has "exactly one language" — "multi" is offered
/// for a private channel only (S444 K5b).
List<String> channelCreateLanguages({required bool isPublic}) => [
      for (final l in supportedLocales) l.code,
      if (!isPublic) 'multi',
    ];

/// The name of the channel language [code] as the language selector shows
/// it; [code] is one of [channelCreateLanguages].
String channelLanguageLabel(String code, AppLocale locale) => code == 'multi'
    ? locale.get('language_multi')
    : supportedLocales.firstWhere((l) => l.code == code).nativeName;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with SingleTickerProviderStateMixin {
  late TabController _tabController;
  int _lastGoBackCounter = 0;
  /// Tracks `CleonaAppState.natWizardResetCounter` — bumped by the test-only
  /// `gui_action('reset_nat_wizard_latch')` to force `_natWizardShown` back
  /// to false between gui-53 tests.
  int _lastNatWizardResetCounter = 0;

  /// §25.9 NAT-Wizard: latch so the offer never shows twice per process,
  /// even if the trigger event fires again across identity switches.
  bool _natWizardShown = false;

  /// §25.9 (D-164, S451 F-2): the offer is on screen as the notice
  /// [NatOfferBanner] at the top of the home screen — not a dialog.
  bool _natOfferVisible = false;

  /// Tracks `CleonaAppState.natOfferCloseCounter`.
  int _lastNatOfferCloseCounter = 0;
  /// Track which service instance we have wired our callback on, so we don't
  /// repeatedly overwrite the callback on every `build()`.
  ICleonaService? _natWizardWiredService;

  static const _tabs = ['Recent', 'Favoriten', 'Chats', 'Gruppen', 'Channels', 'Inbox'];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: _tabs.length, vsync: this);
    _tabController.addListener(() {
      if (_tabController.index != _lastTabIndex) {
        _lastTabIndex = _tabController.index;
        if (_lastTabIndex == _requestsTabIndex) _requestsTabOpened();
      }
      setState(() {});
    });
  }

  /// Index of the "Requests" tab (`tab_inbox`) in [_tabs].
  static const int _requestsTabIndex = 5;
  int _lastTabIndex = 0;

  /// §16.0 "The stock at an edge", §16.4 "Pull instead of push": opening the
  /// "Requests" tab is an edge of the moderation channel — once per opening,
  /// never on a rebuild (S444 K5 `openJuryRequests`).
  void _requestsTabOpened() {
    context.read<CleonaAppState>().service?.openJuryRequests();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  /// Wire NAT-wizard callbacks once per service instance. If the service is
  /// swapped (e.g. user switches identity), re-wire on the new instance.
  ///
  /// Two distinct callbacks:
  ///   - [onNatWizardTriggered]      — the service holds an offer (§25.9,
  ///     S440 F13). Taken with `takeNatWizardOffer` — here on wiring
  ///     (connect, identity switch) and on every event, because an event
  ///     alone is lost for a surface that was not connected. Guarded by the
  ///     `_natWizardShown` one-shot latch.
  ///   - [onNatWizardUserRequested]  — opened by the user (network
  ///     statistics, switch "router mapping"). Bypasses the latch entirely:
  ///     a deliberate tap is always allowed to re-open the dialog, even after
  ///     the user dismissed the offer earlier in the session.
  void _wireNatWizardCallback(ICleonaService service) {
    if (identical(_natWizardWiredService, service)) return;
    _natWizardWiredService = service;
    service.onNatWizardTriggered =
        () => unawaited(_takeNatWizardOffer(service));
    unawaited(_takeNatWizardOffer(service));
    service.onNatWizardUserRequested = () {
      if (!mounted) return;
      _natWizardShown = true;
      // Opening by hand spends a held offer (`requestNatWizard`): the
      // notice goes with it.
      if (_natOfferVisible) setState(() => _natOfferVisible = false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showNatWizardDialog(service);
      });
      _forceFrameForScheduledDialog();
    };
  }

  /// §25.9 (S440 F13): takes the offer the service holds and shows it — as
  /// the notice [NatOfferBanner] (D-164, S451 F-2): no route, no barrier,
  /// no focus change, so a click or key press elsewhere is never swallowed.
  Future<void> _takeNatWizardOffer(ICleonaService service) async {
    bool offer;
    try {
      offer = await service.takeNatWizardOffer();
    } catch (_) {
      return; // the daemon is gone — nothing to show
    }
    if (!offer) return;
    // Consume any pending latch-reset before evaluating the guard —
    // the counter bump (from gui_action('reset_nat_wizard_latch'))
    // and this callback can race when both fire between two build()s.
    if (mounted) {
      final appState = context.read<CleonaAppState>();
      if (appState.natWizardResetCounter != _lastNatWizardResetCounter) {
        _lastNatWizardResetCounter = appState.natWizardResetCounter;
        _natWizardShown = false;
      }
    }
    if (_natWizardShown) return;
    _natWizardShown = true;
    if (!mounted) return;
    setState(() => _natOfferVisible = true);
    _forceFrameForScheduledDialog();
  }

  /// The three actions of the notice (§25.9): open the assistant, "later"
  /// (7 days), "do not show again". Each removes the notice; the service
  /// call is the same the dialog's buttons make.
  void _natOfferOpen(ICleonaService service) {
    setState(() => _natOfferVisible = false);
    unawaited(_showNatWizardDialog(service));
  }

  void _natOfferLater(ICleonaService service) {
    setState(() => _natOfferVisible = false);
    service.dismissNatWizard(durationSeconds: 7 * 24 * 3600);
  }

  void _natOfferNever(ICleonaService service) {
    setState(() => _natOfferVisible = false);
    service.dismissNatWizard(durationSeconds: 0);
  }

  /// `addPostFrameCallback` registers a callback for the next frame — it does
  /// NOT schedule one. On an idle desktop instance no further frame may be
  /// produced for a long time, and the callback simply never runs.
  ///
  /// Measured on a test node, 2026-07-28: at every NAT-wizard trigger the scheduler
  /// reported `SchedulerPhase.idle` with `hasScheduledFrame=false`, and the
  /// callback only fired once some unrelated action redrew the app — 17 s,
  /// 44 s and once over 60 s later. The E2E assertion window is 3-5 s, which
  /// is why the first trigger of a session appeared to work (a navigation had
  /// just redrawn) and every later one did not. It was never a latch problem:
  /// `_natWizardShown` was false on entry in all measured runs.
  void _forceFrameForScheduledDialog() {
    WidgetsBinding.instance.scheduleFrame();
  }

  Future<void> _showNatWizardDialog(ICleonaService service) async {
    // §25.9 (S447 B-2/B-5/B-7): the router's answer — own address in the
    // router's network, CGNAT evidence, router model — read before opening.
    final report = await natRouterReport(service);
    if (!mounted) return;
    final localIp = natWizardLocalIp(service, report);
    final carrierNat = report?.carrierNat ?? false;
    final routerRefused = report?.refused ?? false;
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      // barrierDismissible kept `true` (was `false` originally) so a user-
      // initiated tap can be cancelled by tapping outside, matching the
      // explain-dialog UX for the other tiers.
      barrierDismissible: true,
      builder: (ctx) {
        return NatWizardDialog(
        currentPort: service.port,
        localIp: localIp,
        carrierNat: carrierNat,
        routerRefused: routerRefused,
        onShowInstructions: () async {
          Navigator.of(ctx).pop();
          final routerDb = await RouterDb.load();
          if (!mounted) return;
          // §25.9 "router info" (S447 B-7): the model the UPnP device
          // description named when the router was asked — no extra packet.
          // `null` when no description was read; the user picks from the
          // list then.
          final detectedInfo = natDetectedRouter(report);
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => NatWizardRouterSelectScreen(
                routerDb: routerDb,
                detectedInfo: detectedInfo,
                onEntrySelected: (entry) {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => NatWizardInstructionsScreen(
                        entry: entry,
                        currentPort: service.port,
                        localIp: localIp,
                        carrierNat: carrierNat,
                        routerRefused: routerRefused,
                        onRecheck: () => service.recheckNatWizard(),
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
        onLater: () {
          // +7 days.
          service.dismissNatWizard(durationSeconds: 7 * 24 * 3600);
          Navigator.of(ctx).pop();
        },
        onNeverAgain: () {
          // Forever — duration 0 is interpreted as "never again" by the service.
          service.dismissNatWizard(durationSeconds: 0);
          Navigator.of(ctx).pop();
        },
      );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<CleonaAppState>();
    final service = appState.service;
    if (service == null) return const SizedBox();

    // §27.9 NAT-Wizard: register single listener on the current service
    // instance (re-wires on identity switch). The latch lives in _this_ state.
    _wireNatWizardCallback(service);

    // Test-only (E2E gui-53): clear the one-shot latch when the harness
    // bumps natWizardResetCounter via `gui_action('reset_nat_wizard_latch')`.
    if (appState.natWizardResetCounter != _lastNatWizardResetCounter) {
      _lastNatWizardResetCounter = appState.natWizardResetCounter;
      _natWizardShown = false;
    }
    // §25.9 (D-164): "later"/"never" set from outside (gui_action
    // `nat_wizard_dialog_action`) removes the offer notice.
    if (appState.natOfferCloseCounter != _lastNatOfferCloseCounter) {
      _lastNatOfferCloseCounter = appState.natOfferCloseCounter;
      _natOfferVisible = false;
    }

    // §22.8, D-125 (3): a tapped notification opens its conversation — here
    // and nowhere else, so it never lands over a screen before the home
    // screen (mandatory update, wipe notice, setup …).
    if (appState.pendingNotificationOpen != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(appState.runPendingNotificationOpen());
      });
    }

    // Reset to "Aktuell" tab when go_back IPC is triggered
    if (appState.goBackCounter != _lastGoBackCounter) {
      _lastGoBackCounter = appState.goBackCounter;
      if (_tabController.index != 0) {
        _tabController.animateTo(0);
      }
    }

    final locale = AppLocale.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final character = theme.character;
    final isPhotoMode = character.surfaceRenderMode == SurfaceRenderMode.photo;
    final isSlateMode = character.surfaceRenderMode == SurfaceRenderMode.cssSlate;
    final needsOverlay = isPhotoMode || isSlateMode;

    // Multi-layer drop shadow for text that sits over the photo surface.
    final overlayShadows = <Shadow>[
      const Shadow(color: Color(0xE6000000), blurRadius: 2, offset: Offset(0, 1)),
      const Shadow(color: Color(0x99000000), blurRadius: 8, offset: Offset(0, 2)),
    ];

    final tabLabelStyle = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: needsOverlay ? Colors.white : null,
      shadows: isPhotoMode ? overlayShadows : null,
    );
    final tabUnselectedStyle = TextStyle(
      fontSize: 12,
      color: needsOverlay ? Colors.white.withValues(alpha: 0.7) : null,
      shadows: isPhotoMode ? overlayShadows : null,
    );

    // Sort: unread first, then by lastActivity DESC
    List<Conversation> sortUnreadFirst(List<Conversation> list) {
      list.sort((a, b) {
        final aUnread = a.unreadCount > 0 ? 0 : 1;
        final bUnread = b.unreadCount > 0 ? 0 : 1;
        if (aUnread != bUnread) return aUnread.compareTo(bUnread);
        return b.lastActivity.compareTo(a.lastActivity);
      });
      return list;
    }

    // Count unreads per category
    final allConvs = sortUnreadFirst(service.sortedConversations);
    final dmConvs = sortUnreadFirst(allConvs.where((c) => !c.isGroup && !c.isChannel).toList());
    final groupConvs = sortUnreadFirst(allConvs.where((c) => c.isGroup).toList());
    final channelConvs = sortUnreadFirst(allConvs.where((c) => c.isChannel).toList());
    final favConvs = sortUnreadFirst(allConvs.where((c) => c.isFavorite).toList());

    final pendingCount = service.pendingContacts.length +
        // B13, §28.8; counted only once voting is attached (S444 E-9, F-19 b).
        (kJuryVotingAttached
            ? openJuryRequests(service.pendingJuryRequests)
            : 0);
    final totalUnread = allConvs.fold<int>(0, (s, c) => s + c.unreadCount);
    final dmUnread = dmConvs.fold<int>(0, (s, c) => s + c.unreadCount);
    final groupUnread = groupConvs.fold<int>(0, (s, c) => s + c.unreadCount);
    final channelUnread = channelConvs.fold<int>(0, (s, c) => s + c.unreadCount);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && Platform.isAndroid) {
          SystemNavigator.pop();
        }
      },
      child: AppBarScaffold(
      title: 'Cleona',
      subtitle: service.displayName,
      actions: [
        // Language selector
        const LanguageSelector(),
        // The ONE connection display: the readiness state (§22.9,
        // owner decision E3 = A). The reachability mark next to it
        // went away with E5 = a.
        _ConnectionStatusIcon(appState: appState),
        // Network Stats — combined health indicator + peer count, opens stats page
        IconButton(
          // §25.4: "The badge mirrors the readiness state 1:1 and applies
          // no threshold logic of its own." Before, two
          // invented thresholds on a peer COUNT stood here (>= 10 green, >= 3
          // orange) — §25.4 on this verbatim: "A threshold on an
          // acquaintance count does not carry weight here … many sync
          // partners in the same island are not deliverable."
          //
          // The number on the badge is now the one on which `ready` depends:
          // the INDEPENDENT partners (§25.4 "not the gross count").
          icon: Badge(
            label: Text('${service.independentSyncPartners}'),
            // §25.4 "Health badge": ready green, connecting yellow,
            // searching red — the same colours as the statistics screen.
            backgroundColor:
                readinessColor(service.readinessState, colorScheme),
            textColor: readinessOnColor(service.readinessState),
            child: const Icon(Icons.bar_chart),
          ),
          tooltip: AppLocale.read(context).get('stats_title'),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: appState),
                ChangeNotifierProvider.value(value: locale),
              ],
              child: Scaffold(
                appBar: AppBar(
                    title: Text(locale.get('stats_title')),
                    actions: const [AppScreenshotButton()]),
                body: SafeArea(top: false, child: NetworkStatsScreen(service: service)),
              ),
            )),
          ),
        ),
        // Calendar (§23)
        IconButton(
          icon: const Icon(Icons.calendar_month),
          tooltip: locale.get('calendar'),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: appState),
                ChangeNotifierProvider.value(value: locale),
              ],
              child: const CalendarScreen(),
            )),
          ),
        ),
        // Settings
        IconButton(
          icon: const Icon(Icons.settings),
          tooltip: locale.get('settings'),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: appState),
                ChangeNotifierProvider.value(value: locale),
              ],
              child: SettingsScreen(service: service),
            )),
          ),
        ),
      ],
      body: Column(
        children: [
          // sec-h5 §8.2 / T12: persistent red warning bar shown when the user
          // dismissed the [UpdateRequiredScreen] splash with "Open anyway
          // (limited)". Send/receive of user-messages is short-circuited
          // until the next restart (which re-shows the splash).
          if (service.reducedMode) const ReducedModeBanner(),
          EnrolmentBanner(service: service), // B-4b, §13.0, D-40
          DistressPanel(service: service), // §13.4.3, §13.4.4 (D-160)
          // §14.6.3 (S422): "reconciling state".
          if (service.reconcileView['running'] == true)
            const ReconcileRunningBar(),
          // v4_2 §22.x Windows Desktop: inbound firewall rule of the daemon.
          if (Platform.isWindows && service is IpcClient)
            WindowsFirewallBanner(client: service),
          // §25.9 (D-164): the assistant's own offer — a notice, not a dialog.
          if (_natOfferVisible)
            NatOfferBanner(
              onOpen: () => _natOfferOpen(service),
              onLater: () => _natOfferLater(service),
              onNeverAgain: () => _natOfferNever(service),
            ),
          // Identity tabs
          SizedBox(
            height: 36,
            child: _IdentityTabBar(appState: appState),
          ),
          // Category tabs
          TabBar(
            controller: _tabController,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            labelPadding: const EdgeInsets.symmetric(horizontal: 6),
            labelStyle: tabLabelStyle,
            unselectedLabelStyle: tabUnselectedStyle,
            // Photo/slate modes: explicit white from tabLabelStyle/tabUnselectedStyle.
            // Default modes: tab*Style.color is null; Linux Skia renders the labels
            // invisible without an explicit labelColor (AVM/WIN fall back to
            // colorScheme.onSurface implicitly), so we fall back here ourselves.
            // See gui-02-navigation Linux-only OCR fail 2026-05-14 + docs/UI.md.
            labelColor: tabLabelStyle.color ?? colorScheme.onSurface,
            unselectedLabelColor: tabUnselectedStyle.color ?? colorScheme.onSurface.withValues(alpha: 0.7),
            tabs: [
              tabWithBadge(locale.get('tab_recent'), totalUnread),
              Tab(text: locale.get('tab_favorites')),
              tabWithBadge(locale.get('tab_chats'), dmUnread),
              tabWithBadge(locale.get('tab_groups'), groupUnread),
              tabWithBadge(locale.get('tab_channels'), channelUnread),
              tabWithBadge(locale.get('tab_inbox'), pendingCount),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                // Recent: all conversations (with donation banner)
                _ConversationListView(conversations: allConvs, service: service, emptyKey: 'no_chats', showDonationBanner: true),
                // Favorites: conversations marked as favorite
                _ConversationListView(conversations: favConvs, service: service, emptyKey: 'no_favorites'),
                // Contacts (S367 §3.1): ContactsScreen replaces the former
                // inline build (dmConvs + contactsWithoutConv merged by
                // hand) — it now carries the merge itself, plus the four
                // verification levels and the §9.5.2a issue-report path
                // the inline build never had access to.
                ContactsScreen(service: service),
                // Groups: only groups
                _ConversationListView(conversations: groupConvs, service: service, emptyKey: 'no_groups'),
                // Channels: sub-tabs (Subscribed | My Channels | Search)
                ChannelTabView(channelConvs: channelConvs, service: service),
                // Inbox: pending requests
                _InboxView(service: service),
              ],
            ),
          ),
        ],
      ),
      floatingActionButton: _buildFab(context, service),
    ),
    );
  }

  Widget? _buildFab(BuildContext context, ICleonaService service) {
    final skin = Skins.byId(IdentityManager().getActiveIdentity()?.skinId);

    switch (_tabController.index) {
      case 0: // Recent — add contact
      case 2: // Contacts — add contact
        return SkinFab(
          onPressed: () => _showAddContactDialog(context),
          icon: skin.addContactIcon,
          heroTag: 'fab_contact',
        );
      case 3: // Groups — new group
        return SkinFab(
          onPressed: () => _showCreateGroupDialog(context, service),
          icon: skin.addGroupIcon,
          heroTag: 'fab_group',
        );
      case 4: // Channels — new channel
        return SkinFab(
          onPressed: () => _showCreateChannelDialog(context, service),
          icon: skin.addChannelIcon,
          heroTag: 'fab_channel',
        );
      default:
        return null;
    }
  }

  // ── Dialogs ──────────────────────────────────────────────────────

  void _showCreateGroupDialog(BuildContext context, ICleonaService service) {
    showDialog(
      context: context,
      builder: (ctx) => CreateGroupDialog(
        contacts: service.acceptedContacts,
        onCreate: (name, members) async {
          await service.createGroup(name, members);
        },
      ),
    );
  }

  void _showCreateChannelDialog(BuildContext context, ICleonaService service) {
    final nameController = TextEditingController();
    final descController = TextEditingController();
    final contacts = service.acceptedContacts;
    final selected = <String>{};
    final locale = AppLocale.read(context);
    var isPublic = false;
    var isAdult = true; // Default: NSFW ON (must be explicitly disabled)
    // The app language: the one the registration names first (§16.5).
    var language = locale.currentLocale;
    var category = 'general';
    // §16.3, D-148: why a public channel cannot be created yet — the
    // dialog stays open and says so (S444 K7).
    List<String> createHints = const [];
    const categories = [
      'general', 'technology', 'news', 'entertainment', 'gaming',
      'music', 'sports', 'education', 'finance', 'health',
      'food', 'travel', 'humor', 'crypto', 'regional',
    ];

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(locale.get('create_channel')),
          content: SizedBox(
            width: 340,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nameController,
                    autofocus: true,
                    // Rebuild per keystroke so the Create button tracks the
                    // name field — see the group dialog for the rationale.
                    onChanged: (_) => setDialogState(() {}),
                    decoration: InputDecoration(
                      labelText: locale.get('channel_name_label'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: descController,
                    maxLines: 2,
                    maxLength: 200,
                    decoration: InputDecoration(
                      labelText: locale.get('channel_description'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  // Language selector
                  DropdownButtonFormField<String>(
                    value: language, // ignore: deprecated_member_use
                    isExpanded: true, // a long name fits a small screen
                    decoration: InputDecoration(
                      labelText: locale.get('channel_language'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: channelCreateLanguages(isPublic: isPublic)
                        .map((l) => DropdownMenuItem(
                      value: l,
                      child: Text(channelLanguageLabel(l, locale)),
                    )).toList(),
                    onChanged: (v) => setDialogState(
                        () => language = v ?? locale.currentLocale),
                  ),
                  const SizedBox(height: 8),
                  // Category selector (only for public channels)
                  if (isPublic)
                    DropdownButtonFormField<String>(
                      initialValue: category,
                      decoration: InputDecoration(
                        labelText: locale.get('channel_category'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: categories.map((c) => DropdownMenuItem(
                        value: c,
                        child: Text(locale.get('channel_cat_$c')),
                      )).toList(),
                      onChanged: (v) => setDialogState(() => category = v ?? 'general'),
                    ),
                  if (isPublic) const SizedBox(height: 8),
                  // Public/Private toggle
                  SwitchListTile(
                    title: Text(locale.get('channel_public_toggle')),
                    value: isPublic,
                    contentPadding: EdgeInsets.zero,
                    onChanged: (v) => setDialogState(() {
                      isPublic = v;
                      // "multi" is not offered for a public channel (§16.3).
                      if (v && language == 'multi') {
                        language = locale.currentLocale;
                      }
                    }),
                  ),
                  // NSFW toggle (only for public channels)
                  if (isPublic)
                    SwitchListTile(
                      title: Text(locale.get('channel_nsfw_toggle')),
                      subtitle: Text(locale.get('channel_nsfw_default_hint'),
                          style: Theme.of(ctx).textTheme.bodySmall),
                      value: isAdult,
                      contentPadding: EdgeInsets.zero,
                      onChanged: (v) => setDialogState(() => isAdult = v),
                    ),
                  if (isPublic && createHints.isNotEmpty)
                    Padding(
                      key: const Key('channel_create_hint'),
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final k in createHints)
                            Text(locale.get(k),
                                style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(ctx).colorScheme.error)),
                        ],
                      ),
                    ),
                  const Divider(),
                  if (!isPublic || contacts.isNotEmpty) ...[
                    Text(locale.get('select_subscribers'),
                        style: const TextStyle(fontWeight: FontWeight.w500)),
                    const SizedBox(height: 8),
                    // S417 B2: ONE scroll area, as in CreateGroupDialog. The
                    // subscriber list scrolls as part of the outer
                    // SingleChildScrollView; a capped inner list of its own
                    // kept the swipe once the keyboard squeezed the dialog,
                    // and the last contacts stayed out of reach.
                    ListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: contacts.length,
                      itemBuilder: (_, i) {
                        final c = contacts[i];
                        return CheckboxListTile(
                          title: Text(shownContactName(c.displayName, locale)),
                          value: selected.contains(c.nodeIdHex),
                          dense: true,
                          onChanged: (v) => setDialogState(() {
                            if (v == true) {
                              selected.add(c.nodeIdHex);
                            } else {
                              selected.remove(c.nodeIdHex);
                            }
                          }),
                        );
                      },
                    ),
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
            FilledButton(
              // Same defect as the group dialog: the enabled state ignored the
              // name while the callback required it, so the button was
              // clickable and silently did nothing.
              onPressed: ((!isPublic && selected.isEmpty) ||
                      nameController.text.trim().isEmpty)
                  ? null
                  : () async {
                      final name = nameController.text.trim();
                      if (isPublic) {
                        // §16.3: an effective publisher registration that
                        // names the channel's language (D-148). A missing
                        // language is taken up into the next registration
                        // generation (owner E-22 "a": it counts from that
                        // generation's age) — the line says so. A taken or
                        // invalid name (§16.3 "Directory", "Name FCFS") is
                        // named instead of creating nothing silently.
                        final refusal =
                            await service.publicChannelRefusal(name, language);
                        final hints = switch (refusal) {
                          'notRegistered' => const [
                              'channel_create_needs_registration'
                            ],
                          'languageMissing' => const [
                              'channel_create_language_added',
                            ],
                          // §16.5: one to eight languages per registration.
                          'languagesFull' => const [
                              'channel_create_languages_full'
                            ],
                          'nameTaken' => const ['channel_create_name_taken'],
                          'nameInvalid' => const [
                              'channel_create_name_invalid'
                            ],
                          _ => const <String>[],
                        };
                        if (hints.isNotEmpty) {
                          if (ctx.mounted) {
                            setDialogState(() => createHints = hints);
                          }
                          return;
                        }
                      }
                      if (!ctx.mounted) return;
                      Navigator.pop(ctx);
                      final desc = descController.text.trim();
                      await service.createChannel(name, selected.toList(),
                        isPublic: isPublic,
                        isAdult: isAdult,
                        language: language,
                        category: isPublic ? category : 'general',
                        description: desc.isNotEmpty ? desc : null,
                      );
                    },
              child: Text(locale.get('create')),
            ),
          ],
        ),
      ),
    );
  }

  void _showAddContactDialog(BuildContext context) {
    final controller = TextEditingController();
    // V4.2 §15.6: the finding on the pasted text stands IN the dialog, so that
    // the user can paste anew instead of reopening the dialog.
    final hint = ValueNotifier<({String text, bool error})?>(null);
    // §15.3: a card that expires soon warns on reading. The first press
    // shows the warning, the second sends.
    String? warnedText;
    final locale = AppLocale.read(context);
    final service = context.read<CleonaAppState>().service;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('add_contact')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // QR buttons
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.qr_code),
                    label: Text(locale.get('qr_show_my_code')),
                    onPressed: () {
                      Navigator.pop(ctx);
                      if (service == null) return;
                      Navigator.push(context, MaterialPageRoute(
                        builder: (_) => QrShowScreen(service: service),
                      ));
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.qr_code_scanner),
                    label: Text(locale.get('qr_scan_contact')),
                    onPressed: () {
                      Navigator.pop(ctx);
                      if (service == null) return;
                      Navigator.push(context, MaterialPageRoute(
                        builder: (_) => QrScanScreen(service: service),
                      ));
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // NFC button — only visible when NFC hardware is available + enabled
            FutureBuilder<bool>(
              future: isNfcAvailable(),
              builder: (context, snapshot) {
                if (snapshot.data != true) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.nfc),
                      label: Text(locale.get('nfc_contact_exchange')),
                      onPressed: () {
                        Navigator.pop(ctx);
                        if (service == null) return;
                        Navigator.push(context, MaterialPageRoute(
                          builder: (_) => NfcExchangeScreen(service: service),
                        ));
                      },
                    ),
                  ),
                );
              },
            ),
            // ── Share Cleona ───────────────────────────────────
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.share, size: 18),
                label: Text(locale.get('share_cleona')),
                onPressed: () {
                  Navigator.pop(ctx);
                  final svc = service;
                  if (svc != null) {
                    ShareCleonaDialog.show(context, svc);
                  }
                },
              ),
            ),
            const Divider(),
            const SizedBox(height: 8),
            // V4.2 §15.2/§15.6: an invitation as a text line. The bare
            // node ID and the ContactSeed URI of the V4.1 line are gone —
            // V4.2 knows no first contact without a card.
            TextField(
              controller: controller,
              decoration: InputDecoration(
                labelText: locale.get('card_paste_label'),
                hintText: 'cleona:2:…',
                border: const OutlineInputBorder(),
              ),
              minLines: 2,
              maxLines: 4,
            ),
            ValueListenableBuilder<({String text, bool error})?>(
              valueListenable: hint,
              builder: (c, h, _) => h == null
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        h.text,
                        style: h.error
                            ? TextStyle(color: Theme.of(c).colorScheme.error)
                            : null,
                      ),
                    ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            onPressed: () {
              final input = controller.text;
              final svc = service;
              if (svc == null) return;
              // Reading happens HERE, before any packet (§15.2 channel, §15.3
              // expiry, §15.6 the five read findings) — the same reader that
              // the service uses when redeeming.
              final reading = InvitationRedeem.readText(input);
              final reason = InvitationRedeem.errorOf(locale, reading);
              if (reason != null) {
                hint.value = (text: reason, error: true);
                return;
              }
              if (reading.expiresSoon && warnedText != input) {
                warnedText = input;
                hint.value = (
                  text: invitationExpiryWarning(locale, reading.hoursLeft!),
                  error: false,
                );
                return;
              }
              // The message follows the RESULT (S368) — `send` shows the
              // named outcome, never an unexamined "sent".
              final messenger = ScaffoldMessenger.of(context);
              final errorColor = Theme.of(context).colorScheme.error;
              Navigator.pop(ctx);
              InvitationRedeem.send(
                service: svc,
                messenger: messenger,
                locale: locale,
                errorColor: errorColor,
                text: input,
              );
            },
            child: Text(locale.get('send')),
          ),
        ],
      ),
    );
  }
}

// ── Conversation List View ─────────────────────────────────────────────

/// Channel tab with sub-tabs: Subscribed | My Channels | Search. Public for
/// its widget test (`smoke_channel_tab_arrival`).
class ChannelTabView extends StatefulWidget {
  final List<Conversation> channelConvs;
  final ICleonaService service;

  const ChannelTabView(
      {super.key, required this.channelConvs, required this.service});

  @override
  State<ChannelTabView> createState() => ChannelTabViewState();
}

class ChannelTabViewState extends State<ChannelTabView> with SingleTickerProviderStateMixin {
  late TabController _subTabController;

  @override
  void initState() {
    super.initState();
    // Default to Search tab (index 2) if no channels subscribed yet
    final initialIndex = widget.channelConvs.isEmpty ? 2 : 0;
    _subTabController = TabController(length: 3, vsync: this, initialIndex: initialIndex);
  }

  /// S407 G-2 (a): the sub-tab is chosen once, in [initState] — with no
  /// channel yet it is "Search". A channel that arrives while this tab is
  /// open (an invitation, possibly days late from a post box) then stood in
  /// "Subscribed" unseen behind the search. When the first channel arrives
  /// while the default search is shown, the view moves to the sub-tab that
  /// holds it. A user who already has channels keeps the sub-tab chosen.
  @override
  void didUpdateWidget(covariant ChannelTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.channelConvs.isNotEmpty || _subTabController.index != 2) {
      return;
    }
    final arrived = widget.channelConvs.firstOrNull;
    if (arrived == null) return;
    final ch = widget.service.channels[arrived.id];
    final mine = ch != null &&
        (ch.ownerNodeIdHex == widget.service.nodeIdHex ||
            ch.members[widget.service.nodeIdHex]?.role == 'admin');
    _subTabController.index = mine ? 1 : 0;
  }

  @override
  void dispose() {
    _subTabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final channels = widget.service.channels;
    final myNodeId = widget.service.nodeIdHex;

    // Split conversations
    final subscribedConvs = widget.channelConvs.where((c) {
      final ch = channels[c.id];
      return ch != null && ch.ownerNodeIdHex != myNodeId;
    }).toList();
    final ownedConvs = widget.channelConvs.where((c) {
      final ch = channels[c.id];
      return ch != null && (ch.ownerNodeIdHex == myNodeId ||
          ch.members[myNodeId]?.role == 'admin');
    }).toList();

    // S443 B12: the jury-request banner and its vote dialog stood here —
    // the receiving end of the 3.x push jury (S440 A-13: wrong place).
    // §16.4 "Pull instead of push": the request is a locally computed
    // template, shown in the "Requests" tab (§28.8) by moderation block B6.
    return Column(
      children: [
        Builder(builder: (ctx) {
          final character = Theme.of(ctx).character;
          final isPhoto = character.surfaceRenderMode == SurfaceRenderMode.photo;
          final isSlate = character.surfaceRenderMode == SurfaceRenderMode.cssSlate;
          final needsOverlay = isPhoto || isSlate;
          final shadows = isPhoto
              ? const <Shadow>[
                  Shadow(color: Color(0xE6000000), blurRadius: 2, offset: Offset(0, 1)),
                  Shadow(color: Color(0x99000000), blurRadius: 6, offset: Offset(0, 2)),
                ]
              : null;
          final labelColor = needsOverlay ? Colors.white : null;
          final unselectedColor = needsOverlay
              ? Colors.white.withValues(alpha: 0.7)
              : null;
          return TabBar(
            controller: _subTabController,
            labelStyle: TextStyle(fontSize: 11, color: labelColor, shadows: shadows),
            unselectedLabelStyle: TextStyle(fontSize: 11, color: unselectedColor, shadows: shadows),
            labelColor: labelColor,
            unselectedLabelColor: unselectedColor,
            tabs: [
              Tab(text: locale.get('channel_tab_subscribed')),
              Tab(text: locale.get('channel_tab_owned')),
              Tab(text: locale.get('channel_tab_search')),
            ],
          );
        }),
        Expanded(
          child: TabBarView(
            controller: _subTabController,
            children: [
              _ConversationListView(
                conversations: subscribedConvs,
                service: widget.service,
                emptyKey: 'no_channels',
              ),
              _ConversationListView(
                conversations: ownedConvs,
                service: widget.service,
                emptyKey: 'no_channels',
              ),
              _ChannelSearchView(service: widget.service),
            ],
          ),
        ),
      ],
    );
  }

}

/// Search view for discovering public channels.
class _ChannelSearchView extends StatefulWidget {
  final ICleonaService service;
  const _ChannelSearchView({required this.service});

  @override
  State<_ChannelSearchView> createState() => _ChannelSearchViewState();
}

class _ChannelSearchViewState extends State<_ChannelSearchView> {
  final _searchController = TextEditingController();
  List<ChannelIndexEntry> _results = [];
  String? _filterLanguage;
  // §16.3: the default is the norm's sort signal — the day of the channel's
  // latest directory renewal, labeled "last updated" (`lastUpdated`). The
  // service returns the results in exactly that order, a badge of stage 1–2
  // sorted down first (§16.4, `DirectoryService.search`).
  String _sortMode = 'last_updated';
  String? _filterCategory;

  static const _categoryNames = [
    'general', 'technology', 'news', 'entertainment', 'gaming',
    'music', 'sports', 'education', 'finance', 'health',
    'food', 'travel', 'humor', 'crypto', 'regional',
  ];

  @override
  void initState() {
    super.initState();
    _doSearch();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// The over-18 self-declaration of the active identity (§15.10), read
  /// fresh on every search so a change in the identity screen applies at
  /// the next search. No identity record → no declaration (fail closed).
  bool _adultDeclared() {
    try {
      return IdentityManager().getActiveIdentity()?.isAdult ?? false;
    } catch (_) {
      return false;
    }
  }

  void _doSearch() async {
    // §16.3: "NSFW entries are hidden client-side for identities without an
    // activated over-18 self-declaration" — bound to the declaration only,
    // no switch of this view can change it (S440 A-7).
    final adultDeclared = _adultDeclared();
    var results = await widget.service.searchPublicChannels(
      query: _searchController.text.trim().isEmpty ? null : _searchController.text.trim(),
      language: _filterLanguage,
      includeAdult: adultDeclared,
    );
    results = channelsVisibleTo(results, adultDeclared: adultDeclared);
    // Client-side category filter
    if (_filterCategory != null) {
      results = results.where((e) => e.category == _filterCategory).toList();
    }
    // Client-side sort. 'last_updated' keeps the order of the service
    // (`DirectoryService.search`: badge stage, then `lastUpdated` newest
    // first, §16.3); a subscriber count is no sort key — "A subscriber count
    // does not exist" (S440 A-8).
    switch (_sortMode) {
      case 'last_updated':
        break;
      case 'newest':
        results.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        break;
      case 'name':
        results.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
    }
    if (mounted) setState(() => _results = results);
  }

  String _categoryLabel(String cat, AppLocale locale) {
    return locale.get('channel_cat_$cat');
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final colorScheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: locale.get('channel_search_hint'),
                    prefixIcon: const Icon(Icons.search, size: 20),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                    border: const OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _doSearch(),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: Badge(
                  isLabelVisible: _filterCategory != null || _filterLanguage != null,
                  smallSize: 8,
                  child: const Icon(Icons.filter_list, size: 20),
                ),
                tooltip: locale.get('channel_filter_category'),
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (ctx) => StatefulBuilder(
                      builder: (ctx, setSheetState) => DraggableScrollableSheet(
                        expand: false,
                        initialChildSize: 0.6,
                        minChildSize: 0.3,
                        maxChildSize: 0.85,
                        // The languages end the sheet: above the Android
                        // navigation bar (edge-to-edge).
                        builder: (ctx, scrollController) => SafeArea(
                          top: false,
                          child: SingleChildScrollView(
                          controller: scrollController,
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // Sort mode. §16.3: sorting is by the latest
                              // directory renewal, labeled "last updated" in
                              // the UI.
                              Text(locale.get('channel_sort_heading'),
                                  style: Theme.of(ctx).textTheme.titleSmall),
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 8,
                                children: [
                                  ChoiceChip(
                                    label: Text(locale.get('channel_sort_last_updated')),
                                    selected: _sortMode == 'last_updated',
                                    onSelected: (_) {
                                      setSheetState(() => _sortMode = 'last_updated');
                                      setState(() => _sortMode = 'last_updated');
                                      _doSearch();
                                    },
                                  ),
                                  ChoiceChip(
                                    label: Text(locale.get('channel_sort_newest')),
                                    selected: _sortMode == 'newest',
                                    onSelected: (_) {
                                      setSheetState(() => _sortMode = 'newest');
                                      setState(() => _sortMode = 'newest');
                                      _doSearch();
                                    },
                                  ),
                                  ChoiceChip(
                                    label: Text(locale.get('channel_sort_name')),
                                    selected: _sortMode == 'name',
                                    onSelected: (_) {
                                      setSheetState(() => _sortMode = 'name');
                                      setState(() => _sortMode = 'name');
                                      _doSearch();
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              // Category filter
                              Text(locale.get('channel_filter_category'),
                                  style: Theme.of(ctx).textTheme.titleSmall),
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  ChoiceChip(
                                    label: Text(locale.get('filter_all')),
                                    selected: _filterCategory == null,
                                    onSelected: (_) {
                                      setSheetState(() => _filterCategory = null);
                                      setState(() => _filterCategory = null);
                                      _doSearch();
                                    },
                                  ),
                                  ..._categoryNames.map((cat) => ChoiceChip(
                                    label: Text(_categoryLabel(cat, locale)),
                                    selected: _filterCategory == cat,
                                    onSelected: (_) {
                                      setSheetState(() => _filterCategory = cat);
                                      setState(() => _filterCategory = cat);
                                      _doSearch();
                                    },
                                  )),
                                ],
                              ),
                              const SizedBox(height: 12),
                              // Language filter
                              Text(locale.get('channel_language'),
                                  style: Theme.of(ctx).textTheme.titleSmall),
                              Wrap(
                                spacing: 8,
                                children: [null, ...channelCreateLanguages(isPublic: true)].map((l) {
                                  return ChoiceChip(
                                    label: Text(l == null ? locale.get('filter_all') : channelLanguageLabel(l, locale)),
                                    selected: _filterLanguage == l,
                                    onSelected: (_) {
                                      setSheetState(() => _filterLanguage = l);
                                      setState(() => _filterLanguage = l);
                                      _doSearch();
                                    },
                                  );
                                }).toList(),
                              ),
                              // No NSFW switch here (§16.3, S440 A-7): NSFW
                              // entries follow the over-18 self-declaration
                              // of the identity alone (`_doSearch`).
                            ],
                          ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: _results.isEmpty
              ? Center(child: Text(locale.get('channel_no_results'),
                  style: TextStyle(color: colorScheme.onSurfaceVariant)))
              : ListView.builder(
                  // The "new channel" FAB stands over the lower right (S470 L5-15).
                  padding: const EdgeInsets.only(bottom: kFabListClearance),
                  itemCount: _results.length,
                  itemBuilder: (_, i) {
                    final entry = _results[i];
                    final alreadyJoined = widget.service.channels.containsKey(entry.channelIdHex);
                    return ListTile(
                      leading: CircleAvatar(
                        backgroundColor: entry.isAdult
                            ? Colors.red.shade100
                            : colorScheme.primaryContainer,
                        child: Icon(
                          entry.isAdult ? Icons.eighteen_up_rating : Icons.campaign,
                          color: entry.isAdult ? Colors.red : colorScheme.primary,
                        ),
                      ),
                      title: Row(
                        children: [
                          Flexible(child: Text(entry.name, overflow: TextOverflow.ellipsis)),
                          const SizedBox(width: 4),
                          Text(entry.language.toUpperCase(),
                              style: TextStyle(fontSize: 10, color: colorScheme.onSurfaceVariant)),
                          if (entry.category != 'general') ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                              decoration: BoxDecoration(
                                color: colorScheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                _categoryLabel(entry.category, locale),
                                style: TextStyle(fontSize: 9, color: colorScheme.onSecondaryContainer),
                              ),
                            ),
                          ],
                          // §16.4 "Bad-badge escalation": never hidden —
                          // stages 1–2 a warning icon, stage 3 a clearly
                          // visible notice (B13).
                          if (entry.badBadgeLevel > 0) ...[
                            const SizedBox(width: 4),
                            Tooltip(
                              message: locale.get(badgeLabelKey(entry.badBadgeLevel)!),
                              child: Icon(Icons.warning, size: 14,
                                  color: entry.badBadgeLevel >= 3
                                      ? Colors.red : Colors.orange),
                            ),
                            if (entry.badBadgeLevel >= 3) ...[
                              const SizedBox(width: 2),
                              Text(locale.get(badgeLabelKey(entry.badBadgeLevel)!),
                                  style: const TextStyle(
                                      fontSize: 10,
                                      color: Colors.red,
                                      fontWeight: FontWeight.bold)),
                            ],
                          ],
                        ],
                      ),
                      // §16.3: "A subscriber count does not exist" — the
                      // row shows the description (S440 A-8) and the sort
                      // signal "last updated" (S444 K7, P41-4).
                      subtitle: (entry.description?.isNotEmpty ?? false) ||
                              entry.lastUpdated != null
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (entry.description?.isNotEmpty ?? false)
                                  Text(
                                    entry.description!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                if (entry.lastUpdated != null)
                                  Text(
                                    locale.tr('channel_last_updated', {
                                      'date': formatModerationInstant(
                                          entry.lastUpdated!, locale),
                                    }),
                                    key: Key('channel_last_updated_${entry.channelIdHex}'),
                                    style: const TextStyle(fontSize: 11),
                                  ),
                              ],
                            )
                          : null,
                      trailing: alreadyJoined
                          ? const Icon(Icons.check, color: Colors.green)
                          : FilledButton.tonal(
                              onPressed: () async {
                                // Age gate for NSFW channels
                                if (entry.isAdult) {
                                  final confirmed = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      title: Text(locale.get('age_gate_title')),
                                      content: Text(locale.get('age_gate_message')),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(ctx, false),
                                          child: Text(locale.get('cancel')),
                                        ),
                                        FilledButton(
                                          onPressed: () => Navigator.pop(ctx, true),
                                          child: Text(locale.get('age_gate_confirm')),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (confirmed != true) return;
                                }
                                await widget.service.joinPublicChannel(entry.channelIdHex);
                                _doSearch();
                              },
                              child: Text(locale.get('channel_join')),
                            ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _ConversationListView extends StatefulWidget {
  final List<Conversation> conversations;
  final ICleonaService service;
  final String emptyKey;
  final bool showDonationBanner;

  const _ConversationListView({
    required this.conversations,
    required this.service,
    required this.emptyKey,
    this.showDonationBanner = false,
  });

  @override
  State<_ConversationListView> createState() => _ConversationListViewState();
}

class _ConversationListViewState extends State<_ConversationListView> {
  bool _isSearching = false;
  final _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _isGroupManager(String groupId) {
    final group = widget.service.groups[groupId];
    if (group == null) return false;
    final role = group.members[widget.service.nodeIdHex]?.role;
    return role == 'owner' || role == 'admin';
  }

  List<Conversation> get _filteredConversations {
    if (_searchQuery.isEmpty) return widget.conversations;
    final q = _searchQuery.toLowerCase();
    return widget.conversations.where((c) {
      if (c.displayName.toLowerCase().contains(q)) return true;
      if (c.messages.isNotEmpty) {
        final lastMsg = c.messages.last;
        if (lastMsg.text.toLowerCase().contains(q)) return true;
      }
      return false;
    }).toList();
  }

  /// S451 A-6 measurement (AVM 60.A01: the list showed m11 eleven seconds
  /// after m15 had arrived): the values a row of this list shows, keyed by
  /// list and conversation; a line is written only when they change.
  final Map<String, String> _loggedRows = {};

  /// Writes, per conversation whose row values changed, which youngest
  /// message the list shows (id and time, never a text), how many messages
  /// the conversation holds in memory and in total, the unread count, and
  /// the notification that last asked for a rebuild. In-process services
  /// only (Android, iOS): the desktop GUI would write into the daemon's
  /// log directory.
  void _logShownRows(List<Conversation> convs) {
    final svc = widget.service;
    if (svc is IpcClient) return;
    String short(String s) => s.length > 8 ? s.substring(0, 8) : s;
    CleonaAppState? app;
    try {
      app = Provider.of<CleonaAppState>(context, listen: false);
    } catch (_) {
      app = null;
    }
    final now = DateTime.now();
    for (final conv in convs) {
      final last = conv.messages.isNotEmpty ? conv.messages.last : null;
      // The window size IS the measured value, nothing is loaded here: one
      // read, listed as a window exception in smoke_lazy_load_coverage.dart.
      final inMemory = conv.messages.length;
      final row = '${last == null ? '-' : short(last.id)}|'
          '${last?.timestamp.toIso8601String() ?? '-'}|'
          '$inMemory|${conv.totalMessages}|'
          '${conv.messagesLoaded}|${conv.unreadCount}';
      final key = '${widget.emptyKey}:${conv.id}';
      if (_loggedRows[key] == row) continue;
      _loggedRows[key] = row;
      final at = app?.lastNotifyAt;
      CLogger.get('chat-list', profileDir: svc.profileDir).info(
          'chat list [${widget.emptyKey}] conv ${short(conv.id)}: shows youngest '
          '${last == null ? 'none' : '${short(last.id)} of ${last.timestamp.toIso8601String()}'}, '
          'in memory $inMemory, total ${conv.totalMessages}, '
          'loaded ${conv.messagesLoaded}, unread ${conv.unreadCount} — '
          'rebuild after notify #${app?.notifySeq ?? -1} '
          '"${app?.lastNotifyCause ?? '?'}"'
          '${at == null ? '' : ' ${now.difference(at).inMilliseconds} ms ago'}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final conversations = _filteredConversations;
    _logShownRows(widget.conversations);

    if (widget.conversations.isEmpty) {
      return _EmptyState(
        icon: Icons.chat_bubble_outline,
        text: locale.get(widget.emptyKey),
        subtext: 'Node-ID: ${widget.service.nodeIdHex.length >= 16 ? widget.service.nodeIdHex.substring(0, 16) : widget.service.nodeIdHex}...',
      );
    }

    final bannerOffset = widget.showDonationBanner ? 1 : 0;

    return Column(
      children: [
        // Search toggle row
        AnimatedCrossFade(
          firstChild: Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              icon: const Icon(Icons.search, size: 20),
              // On the photo/slate background (S412).
              color: skinBackgroundForeground(context),
              tooltip: locale.get('search_conversations'),
              onPressed: () => setState(() => _isSearching = true),
            ),
          ),
          secondChild: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    autofocus: true,
                    decoration: InputDecoration(
                      hintText: locale.get('search_conversations'),
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (v) => setState(() => _searchQuery = v.trim()),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => setState(() {
                    _isSearching = false;
                    _searchController.clear();
                    _searchQuery = '';
                  }),
                ),
              ],
            ),
          ),
          crossFadeState: _isSearching ? CrossFadeState.showSecond : CrossFadeState.showFirst,
          duration: const Duration(milliseconds: 200),
        ),
        // List
        Expanded(
          child: conversations.isEmpty && _searchQuery.isNotEmpty
              ? Center(child: Text(locale.get('search_no_results'),
                  style: TextStyle(
                      color: skinBackgroundForeground(context) ??
                          Theme.of(context).colorScheme.onSurfaceVariant,
                      shadows: skinBackgroundTextShadows(context))))
              : ListView.builder(
      // Recent and Groups show a FAB over the lower right; Favorites gets
      // the same room so the tabs look alike (S470 L5-15).
      padding: const EdgeInsets.only(bottom: kFabListClearance),
      itemCount: conversations.length + bannerOffset,
      itemBuilder: (context, index) {
        if (widget.showDonationBanner && index == 0) {
          return const _DonationBanner();
        }
        final convIndex = index - bannerOffset;
        final conv = conversations[convIndex];
        final lastMsg = conv.messages.isNotEmpty ? conv.messages.last : null;
        final colorScheme = Theme.of(context).colorScheme;

        // Build avatar widget for ChatListTile.avatarOverride
        final avatarWidget = _avatar(context, conv);

        // Build context-menu trailing widget
        final contextMenu = PopupMenuButton<String>(
          iconSize: 20,
          padding: EdgeInsets.zero,
          onSelected: (action) {
            if (action == 'favorite') {
              widget.service.toggleFavorite(conv.id);
            } else if (action == 'rename_contact') {
              final contact = widget.service.getContact(conv.id);
              if (contact != null) {
                _showRenameContactDialogFromConv(context, widget.service, contact);
              }
            } else if (action == 'delete_contact') {
              _showDeleteContactDialog(context, conv, colorScheme);
            } else if (action == 'leave') {
              if (conv.isGroup) {
                _showLeaveGroupDialog(context, conv, colorScheme);
              } else if (conv.isChannel) {
                _showLeaveChannelDialog(context, conv, colorScheme);
              }
            } else if (action == 'info') {
              if (conv.isGroup) {
                _showGroupInfoDialog(context, conv.id, widget.service);
              } else if (conv.isChannel) {
                _showChannelInfoDialog(context, conv.id, widget.service);
              }
            } else if (action == 'share_channel') {
              _showShareChannelDialog(context, conv.id, widget.service);
            }
          },
          itemBuilder: (_) {
            // Reuses the `locale` captured in build() above — must NOT call
            // AppLocale.read(context) here: this itemBuilder closure is
            // stored on the PopupMenuButton and invoked lazily whenever the
            // menu is opened, by which point `context` (this item's build
            // context) may already be deactivated if a skin/locale change
            // rebuilt the tree in between (see route-builder fix elsewhere
            // in this file for the same class of bug).
            return [
              // Favorite toggle — for all types
              PopupMenuItem(value: 'favorite', child: Row(children: [
                Icon(conv.isFavorite ? Icons.star : Icons.star_border, size: 18, color: conv.isFavorite ? Colors.amber : null),
                const SizedBox(width: 8),
                Text(conv.isFavorite ? locale.get('remove_from_favorites') : locale.get('add_to_favorites')),
              ])),
              // Type-specific entries
              if (conv.isGroup) ...[
                PopupMenuItem(value: 'info', child: Row(children: [
                  const Icon(Icons.info_outline, size: 18), const SizedBox(width: 8),
                  Text(locale.get(_isGroupManager(conv.id) ? 'group_management' : 'group_info')),
                ])),
                PopupMenuItem(value: 'leave', child: Row(children: [const Icon(Icons.exit_to_app, size: 18, color: Colors.red), const SizedBox(width: 8), Text(locale.get('leave_group'), style: const TextStyle(color: Colors.red))])),
              ],
              if (conv.isChannel) ...[
                PopupMenuItem(value: 'info', child: Row(children: [const Icon(Icons.info_outline, size: 18), const SizedBox(width: 8), Text(locale.get('channel_info'))])),
                if (!sys_ch.SystemChannels.isSystemChannel(conv.id))
                  PopupMenuItem(value: 'share_channel', child: Row(children: [const Icon(Icons.share, size: 18), const SizedBox(width: 8), Text(locale.get('share'))])),
                if (!sys_ch.SystemChannels.isSystemChannel(conv.id))
                  PopupMenuItem(value: 'leave', child: Row(children: [const Icon(Icons.exit_to_app, size: 18, color: Colors.red), const SizedBox(width: 8), Text(locale.get('leave'), style: const TextStyle(color: Colors.red))])),
              ],
              if (!conv.isGroup && !conv.isChannel) ...[
                PopupMenuItem(value: 'rename_contact', child: Row(children: [const Icon(Icons.edit, size: 18), const SizedBox(width: 8), Text(locale.get('rename_contact'))])),
                PopupMenuItem(value: 'delete_contact', child: Row(children: [const Icon(Icons.person_remove, size: 18, color: Colors.red), const SizedBox(width: 8), Text(locale.get('delete_contact'), style: const TextStyle(color: Colors.red))])),
              ],
            ];
          },
        );

        // Build preview text: prefix deleted/media/text
        final previewText = invitationPending(conv, widget.service)
            ? locale.get('invitation_label')
            : lastMsg != null
                ? _lastMessagePreview(context, lastMsg)
                : '';

        // Build timestamp string from last message or last activity
        final timestampStr = lastMsg != null
            ? df.formatConversationTime(lastMsg.timestamp, locale)
            : df.formatConversationTime(conv.lastActivity, locale);

        // §15.7: counterpart deleted their identity — the conversation stays
        // (archived, read-only in ChatScreen), so its list entry keeps
        // showing name and picture with a "(deleted)" suffix. DMs only —
        // `conv.id` is a groupId/channelId for those, never a contact's
        // nodeId, so `getContact` correctly returns null and this is a
        // no-op there.
        final isDeletedContact = !conv.isGroup && !conv.isChannel &&
            (widget.service.getContact(conv.id)?.isDeleted ?? false);

        // Favourite star prefix baked into name for ChatListTile
        final shownName = shownContactName(conv.displayName, locale);
        final displayName = conv.isFavorite
            ? '★ $shownName'
            : shownName;
        final tileName = isDeletedContact
            ? '$displayName${locale.get('contact_deleted_suffix')}'
            : displayName;

        // ChatListTile has no trailing slot — overlay the context-menu button
        // via a Stack so the long-press popup is still reachable.
        return Stack(
          children: [
            ChatListTile(
              // isPeerOnline: Conversation has no online-presence field.
              // The routing layer tracks ackConfirmed per-node but does not
              // expose it at conversation level. Defaulting to false is safe —
              // Task 21 (contacts_screen) can add presence once the service
              // interface exposes it.
              isOnline: false,
              name: tileName,
              preview: previewText,
              timestamp: timestampStr,
              unreadCount: conv.unreadCount,
              avatarOverride: avatarWidget,
              onTap: () {
                // Bug #U3+#U15: no longer set conv.unreadCount=0 directly.
                // markConversationRead is the only source of truth and
                // updates (a) in-app badge, (b) Android launcher badge
                // via MethodChannel, (c) Android notification cancel, (d)
                // sends ReadReceipts. The direct assignment bypassed (b-d).
                // ChatScreen calls markConversationRead in the postFrameCallback
                // again anyway — the double call is idempotent
                // (no-op at unreadCount==0).
                final appState = context.read<CleonaAppState>();
                appState.service?.markConversationRead(conv.id);
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ChangeNotifierProvider.value(
                      value: appState,
                      child: systemChannelPage(
                              widget.service, conv.id, conv.displayName) ??
                          ChatScreen(
                            conversationId: conv.id,
                            displayName: conv.displayName,
                            isGroup: conv.isGroup,
                            isChannel: conv.isChannel,
                          ),
                    ),
                  ),
                );
              },
            ),
            // Context-menu overlay — positioned at trailing edge so it doesn't
            // occlude the unread badge (badge is inside ChatListTile content row).
            Positioned(
              top: 0,
              right: 0,
              bottom: 0,
              child: Align(
                alignment: Alignment.centerRight,
                // Card colour, not the scheme's (S412: dark menu on the dark
                // photo card — practically invisible with "Ocean").
                child: SkinCardControls(child: contextMenu),
              ),
            ),
          ],
        );
      },
    ),
        ),
      ],
    );
  }

  void _showLeaveGroupDialog(BuildContext context, Conversation conv, ColorScheme colorScheme) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('leave_group_title')),
        content: Text(locale.tr('leave_confirm', {'name': conv.displayName})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: colorScheme.error),
            onPressed: () {
              Navigator.pop(ctx);
              widget.service.leaveGroup(conv.id, via: 'group_list_menu');
            },
            child: Text(locale.get('leave_group')),
          ),
        ],
      ),
    );
  }

  void _showLeaveChannelDialog(BuildContext context, Conversation conv, ColorScheme colorScheme) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('leave_channel_title')),
        content: Text(locale.tr('leave_confirm', {'name': conv.displayName})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: colorScheme.error),
            onPressed: () {
              Navigator.pop(ctx);
              widget.service.leaveChannel(conv.id);
            },
            child: Text(locale.get('leave')),
          ),
        ],
      ),
    );
  }

  void _showRenameContactDialogFromConv(BuildContext context, ICleonaService service, ContactInfo contact) {
    final locale = AppLocale.read(context);
    final controller = TextEditingController(text: contact.localAlias ?? '');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('rename_contact_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${locale.get('original_name')}: ${shownContactName(contact.displayName, locale)}',
              style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                color: Theme.of(ctx).colorScheme.outline,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: locale.get('rename_contact_hint'),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (v) {
                service.renameContact(contact.nodeIdHex, v.isEmpty ? null : v);
                Navigator.pop(ctx);
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            onPressed: () {
              final v = controller.text.trim();
              service.renameContact(contact.nodeIdHex, v.isEmpty ? null : v);
              Navigator.pop(ctx);
            },
            child: Text(locale.get('save')),
          ),
        ],
      ),
    );
  }

  void _showDeleteContactDialog(BuildContext context, Conversation conv, ColorScheme colorScheme) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('delete_contact_title')),
        content: Text(locale.tr('delete_contact_confirm', {'name': shownContactName(conv.displayName, locale)})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: colorScheme.error),
            onPressed: () {
              Navigator.pop(ctx);
              widget.service.deleteContact(conv.id, source: 'conversation_dialog');
            },
            child: Text(locale.get('delete')),
          ),
        ],
      ),
    );
  }

  Widget _avatar(BuildContext context, Conversation conv) {
    final colorScheme = Theme.of(context).colorScheme;
    if (conv.profilePictureBase64 != null && conv.profilePictureBase64!.isNotEmpty) {
      return ProfileAvatar(base64: conv.profilePictureBase64);
    }
    if (conv.isGroup) {
      return CircleAvatar(
        backgroundColor: colorScheme.tertiaryContainer,
        child: Icon(Icons.group, color: colorScheme.onTertiaryContainer),
      );
    }
    if (conv.isChannel) {
      if (conv.id == sys_ch.SystemChannels.bugLogChannelIdHex) {
        return CircleAvatar(
          backgroundColor: colorScheme.errorContainer,
          child: Icon(Icons.bug_report, color: colorScheme.onErrorContainer),
        );
      }
      if (conv.id == sys_ch.SystemChannels.featureReqChannelIdHex) {
        return CircleAvatar(
          backgroundColor: colorScheme.tertiaryContainer,
          child: Icon(Icons.lightbulb_outline, color: colorScheme.onTertiaryContainer),
        );
      }
      return CircleAvatar(
        backgroundColor: colorScheme.secondaryContainer,
        child: Icon(Icons.campaign, color: colorScheme.onSecondaryContainer),
      );
    }
    return CircleAvatar(
      backgroundColor: colorScheme.primaryContainer,
      child: Text(
        conv.displayName.isNotEmpty ? conv.displayName[0].toUpperCase() : '?',
        style: TextStyle(color: colorScheme.onPrimaryContainer),
      ),
    );
  }

  void _showGroupInfoDialog(BuildContext context, String groupIdHex, ICleonaService service) {
    final group = service.groups[groupIdHex];
    if (group == null) return;
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final currentGroup = service.groups[groupIdHex];
          if (currentGroup == null) {
            return AlertDialog(
              title: Text(locale.get('group_not_found')),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('ok')))],
            );
          }
          final myRole = currentGroup.members[service.nodeIdHex]?.role ?? 'member';
          final canManage = myRole == 'owner' || myRole == 'admin';
          final isOwner = myRole == 'owner';

          return AlertDialog(
            title: Row(children: [
              const Icon(Icons.group),
              const SizedBox(width: 8),
              Expanded(child: Text(currentGroup.name)),
            ]),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(locale.tr('members_count', {'count': '${currentGroup.members.length}'}),
                      style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView(
                      shrinkWrap: true,
                      children: currentGroup.members.values.map((m) {
                        final isSelf = m.nodeIdHex == service.nodeIdHex;
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            m.role == 'owner' ? Icons.star : m.role == 'admin' ? Icons.shield : Icons.person,
                            size: 20,
                            color: m.role == 'owner' ? Colors.amber : m.role == 'admin' ? theme.colorScheme.primary : null,
                          ),
                          title: Text('${m.displayName}${isSelf ? " ${locale.get('you_suffix')}" : ""}'),
                          subtitle: Text(
                            m.role == 'owner' ? locale.get('role_owner') : m.role == 'admin' ? locale.get('role_admin') : locale.get('role_member'),
                            style: TextStyle(fontSize: 11, color: m.role == 'owner' ? Colors.amber.shade700 : null),
                          ),
                          trailing: !isSelf && canManage
                              ? PopupMenuButton<String>(
                                  iconSize: 18,
                                  padding: EdgeInsets.zero,
                                  onSelected: (action) async {
                                    if (action == 'remove') {
                                      await service.removeMemberFromGroup(groupIdHex, m.nodeIdHex);
                                      setDialogState(() {});
                                    } else if (action.startsWith('role_')) {
                                      final newRole = action.substring(5);
                                      await service.setMemberRole(groupIdHex, m.nodeIdHex, newRole);
                                      setDialogState(() {});
                                    }
                                  },
                                  itemBuilder: (_) => [
                                    if (isOwner && m.role != 'admin')
                                      PopupMenuItem(value: 'role_admin', child: Row(children: [
                                        Icon(Icons.shield, size: 18), SizedBox(width: 8), Text(locale.get('make_admin')),
                                      ])),
                                    if (isOwner && m.role != 'member')
                                      PopupMenuItem(value: 'role_member', child: Row(children: [
                                        Icon(Icons.person, size: 18), SizedBox(width: 8), Text(locale.get('make_member')),
                                      ])),
                                    if (isOwner)
                                      PopupMenuItem(value: 'role_owner', child: Row(children: [
                                        Icon(Icons.star, size: 18, color: Colors.amber), SizedBox(width: 8), Text(locale.get('transfer_ownership')),
                                      ])),
                                    if (canManage)
                                      PopupMenuItem(value: 'remove', child: Row(children: [
                                        Icon(Icons.person_remove, size: 18, color: Colors.red),
                                        SizedBox(width: 8),
                                        Text(locale.get('remove'), style: TextStyle(color: Colors.red)),
                                      ])),
                                  ],
                                )
                              : null,
                        );
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              if (canManage)
                TextButton.icon(
                  icon: const Icon(Icons.person_add, size: 18),
                  label: Text(locale.get('invite')),
                  onPressed: () => _showInviteMemberDialog(ctx, groupIdHex, service, setDialogState),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(locale.get('close')),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showInviteMemberDialog(BuildContext context, String groupIdHex, ICleonaService service, void Function(void Function()) refreshParent) {
    final group = service.groups[groupIdHex];
    if (group == null) return;
    final locale = AppLocale.read(context);

    // Show contacts not yet in the group
    final candidates = service.acceptedContacts
        .where((c) => !group.members.containsKey(c.nodeIdHex))
        .toList();

    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('all_contacts_in_group'))),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('invite_member')),
        content: SizedBox(
          width: 280,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: candidates.length,
            itemBuilder: (_, i) {
              final c = candidates[i];
              return ListTile(
                leading: const Icon(Icons.person),
                title: Text(shownContactName(c.displayName, locale)),
                onTap: () async {
                  Navigator.pop(ctx);
                  await service.inviteToGroup(groupIdHex, c.nodeIdHex);
                  refreshParent(() {});
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
        ],
      ),
    );
  }

  void _showChannelInfoDialog(BuildContext context, String channelIdHex, ICleonaService service) {
    final channel = service.channels[channelIdHex];
    if (channel == null) return;
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final currentChannel = service.channels[channelIdHex];
          if (currentChannel == null) {
            return AlertDialog(
              title: Text(locale.get('channel_not_found')),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('ok')))],
            );
          }
          final isSysChannel = sys_ch.SystemChannels.isSystemChannel(channelIdHex);
          final myRole = currentChannel.members[service.nodeIdHex]?.role ?? 'subscriber';
          final canManage = myRole == 'owner' || myRole == 'admin';
          final isOwner = myRole == 'owner';

          return AlertDialog(
            title: Row(children: [
              const Icon(Icons.campaign),
              const SizedBox(width: 8),
              Expanded(child: Text(currentChannel.name)),
            ]),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isSysChannel) ...[
                    Text(locale.get('channel_public'), style: theme.textTheme.titleSmall),
                  ] else ...[
                    Text(locale.tr('subscribers_count', {'count': '${currentChannel.members.length}'}),
                        style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 280),
                      child: ListView(
                        shrinkWrap: true,
                        children: currentChannel.members.values.map((m) {
                          final isSelf = m.nodeIdHex == service.nodeIdHex;
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              m.role == 'owner' ? Icons.star : m.role == 'admin' ? Icons.shield : Icons.person,
                              size: 20,
                              color: m.role == 'owner' ? Colors.amber : m.role == 'admin' ? theme.colorScheme.primary : null,
                            ),
                            title: Text('${m.displayName}${isSelf ? " ${locale.get('you_suffix')}" : ""}'),
                            subtitle: Text(
                              m.role == 'owner' ? locale.get('role_owner') : m.role == 'admin' ? locale.get('role_admin') : locale.get('role_subscriber'),
                              style: TextStyle(fontSize: 11, color: m.role == 'owner' ? Colors.amber.shade700 : null),
                            ),
                            trailing: !isSelf && canManage
                                ? PopupMenuButton<String>(
                                    iconSize: 18,
                                    padding: EdgeInsets.zero,
                                    onSelected: (action) async {
                                      if (action == 'remove') {
                                        await service.removeFromChannel(channelIdHex, m.nodeIdHex);
                                        setDialogState(() {});
                                      } else if (action.startsWith('role_')) {
                                        final newRole = action.substring(5);
                                        await service.setChannelRole(channelIdHex, m.nodeIdHex, newRole);
                                        setDialogState(() {});
                                      }
                                    },
                                    itemBuilder: (_) => [
                                      if (isOwner && m.role != 'admin')
                                        PopupMenuItem(value: 'role_admin', child: Row(children: [
                                          Icon(Icons.shield, size: 18), SizedBox(width: 8), Text(locale.get('make_admin')),
                                        ])),
                                      if (isOwner && m.role != 'subscriber')
                                        PopupMenuItem(value: 'role_subscriber', child: Row(children: [
                                          Icon(Icons.person, size: 18), SizedBox(width: 8), Text(locale.get('make_subscriber')),
                                        ])),
                                      if (isOwner)
                                        PopupMenuItem(value: 'role_owner', child: Row(children: [
                                          Icon(Icons.star, size: 18, color: Colors.amber), SizedBox(width: 8), Text(locale.get('transfer_ownership')),
                                        ])),
                                      if (canManage)
                                        PopupMenuItem(value: 'remove', child: Row(children: [
                                          Icon(Icons.person_remove, size: 18, color: Colors.red),
                                          SizedBox(width: 8),
                                          Text(locale.get('remove'), style: TextStyle(color: Colors.red)),
                                        ])),
                                    ],
                                  )
                                : null,
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (canManage && !isSysChannel)
                TextButton.icon(
                  icon: const Icon(Icons.person_add, size: 18),
                  label: Text(locale.get('invite')),
                  onPressed: () => _showInviteToChannelDialog(ctx, channelIdHex, service, setDialogState),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(locale.get('close')),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showInviteToChannelDialog(BuildContext context, String channelIdHex, ICleonaService service, void Function(void Function()) refreshParent) {
    final channel = service.channels[channelIdHex];
    if (channel == null) return;
    final locale = AppLocale.read(context);

    final candidates = service.acceptedContacts
        .where((c) => !channel.members.containsKey(c.nodeIdHex))
        .toList();

    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('all_contacts_in_channel'))),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('invite_subscriber')),
        content: SizedBox(
          width: 280,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: candidates.length,
            itemBuilder: (_, i) {
              final c = candidates[i];
              return ListTile(
                leading: const Icon(Icons.person),
                title: Text(shownContactName(c.displayName, locale)),
                onTap: () async {
                  Navigator.pop(ctx);
                  await service.inviteToChannel(channelIdHex, c.nodeIdHex);
                  if (ctx.mounted) refreshParent(() {});
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
        ],
      ),
    );
  }

  void _showShareChannelDialog(BuildContext context, String channelIdHex, ICleonaService service) {
    final channel = service.channels[channelIdHex];
    if (channel == null) return;
    final locale = AppLocale.read(context);
    final uri = ChannelUri(channelIdHex: channelIdHex, name: channel.name);

    final targets = <MapEntry<String, String>>[];
    for (final c in service.acceptedContacts) {
      targets.add(MapEntry(c.nodeIdHex, c.displayName));
    }
    for (final g in service.groups.values) {
      targets.add(MapEntry(g.groupIdHex, '${g.name} (${locale.get('group')})'));
    }
    for (final ch in service.channels.values) {
      if (ch.channelIdHex == channelIdHex) continue;
      final myRole = ch.members[service.nodeIdHex]?.role ?? 'subscriber';
      if (myRole == 'owner' || myRole == 'admin') {
        targets.add(MapEntry(ch.channelIdHex, '${ch.name} (${locale.get('channel')})'));
      }
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(children: [
          const Icon(Icons.share, size: 22),
          const SizedBox(width: 8),
          Expanded(child: Text('${locale.get('share')}: ${channel.name}',
              overflow: TextOverflow.ellipsis)),
        ]),
        content: SizedBox(
          width: 320,
          height: 400,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(locale.get('share_via_cleona'),
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            ),
            Expanded(
              child: targets.isEmpty
                  ? Center(child: Text(locale.get('no_contacts_yet')))
                  : ListView.builder(
                      itemCount: targets.length,
                      itemBuilder: (_, i) {
                        final target = targets[i];
                        return ListTile(
                          dense: true,
                          leading: const Icon(Icons.person, size: 20),
                          title: Text(target.value),
                          onTap: () {
                            Navigator.pop(ctx);
                            service.sendTextMessage(target.key, uri.toUri());
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(locale.get('channel_link_sent'))),
                            );
                          },
                        );
                      },
                    ),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.open_in_new),
              title: Text(locale.get('share_external')),
              onTap: () {
                Navigator.pop(ctx);
                Share.share(uri.toShareText());
              },
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
        ],
      ),
    );
  }

  String _lastMessagePreview(BuildContext context, UiMessage msg) {
    final locale = AppLocale.read(context);
    if (msg.isMedia) return '${msg.isOutgoing ? "${locale.get('you_prefix')} " : ""}📎 ${msg.filename ?? locale.get('file_fallback')}';
    if (msg.senderNodeIdHex.isEmpty) {
      return systemNoticeText(locale, msg.text); // System message
    }
    return '${msg.isOutgoing ? "${locale.get('you_prefix')} " : ""}${messageShownText(locale, msg)}';
  }

}

// ── Inbox View (Pending Requests) ──────────────────────────────────────

class _InboxView extends StatelessWidget {
  final ICleonaService service;
  const _InboxView({required this.service});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final pending = service.pendingContacts;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final character = theme.character;
    final isPhoto = character.surfaceRenderMode == SurfaceRenderMode.photo;
    final isSlate = character.surfaceRenderMode == SurfaceRenderMode.cssSlate;
    final needsOverlay = isPhoto || isSlate;
    final overlayShadows = isPhoto
        ? const <Shadow>[
            Shadow(color: Color(0xE6000000), blurRadius: 2, offset: Offset(0, 1)),
            Shadow(color: Color(0x99000000), blurRadius: 6, offset: Offset(0, 2)),
          ]
        : null;
    final titleColor = needsOverlay ? Colors.white : null;
    final subtitleColor = needsOverlay
        ? Colors.white.withValues(alpha: 0.7)
        : null;

    // §14.6.1 step 2 (S449 E-10 way a): a new device of this identity is
    // added without the user — nothing waits here for a decision. What
    // stays is what this device refused by itself:
    // §14.8 (D-99): a device refused because the user has five devices.
    final refused = service.enrolmentView.refusedAtCap;
    // D-108: a device refused because its request is of the earlier form.
    final refusedOlder = service.enrolmentView.refusedOlderForm;
    // §16.4 "Pull instead of push", §28.8: the jury requests this device
    // computed for itself (B6) — clickable here, in the "Requests" tab (B13).
    final jury = service.pendingJuryRequests;

    if (pending.isEmpty &&
        refused == null &&
        refusedOlder == null &&
        jury.isEmpty) {
      return _EmptyState(
        icon: Icons.inbox_outlined,
        text: locale.get('inbox_empty'),
        subtext: locale.get('contact_requests_appear_here'),
      );
    }

    return ListView(
      children: [
        if (refused != null)
          Card(
            key: const Key('enrol_refused_at_cap'),
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: ListTile(
              leading: Icon(Icons.block, color: colorScheme.error),
              title: Text(locale.tr('enrol_refused_at_cap', {'name': refused}),
                  style: TextStyle(color: colorScheme.error)),
            ),
          ),
        if (refusedOlder != null)
          Card(
            key: const Key('enrol_refused_older_form'),
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: ListTile(
              leading: Icon(Icons.system_update, color: colorScheme.error),
              title: Text(
                  locale.tr('join_refused_older_form', {'name': refusedOlder}),
                  style: TextStyle(color: colorScheme.error)),
            ),
          ),
        if (jury.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Text(
              locale.tr('jury_requests_count', {'count': '${jury.length}'}),
              style: theme.textTheme.titleSmall?.copyWith(
                    color: needsOverlay ? Colors.white : colorScheme.primary,
                    fontWeight: FontWeight.w600,
                    shadows: overlayShadows,
                  ),
            ),
          ),
        for (final r in jury)
          JuryRequestCard(
            request: r,
            // §16.4 "Vote via Linkable Ring Signature" (S444 K5).
            onVote: (choice) =>
                service.castJuryVote(r.juryId, r.juryRound, choice),
            // §16.4: the evidence posts, collected when the request opens
            // (S446 K8c).
            onEvidence: () => service.juryEvidence(r.juryId, r.juryRound),
            // §16.6: the posting frequency the plausibility jury sees, read
            // when its request opens (S446 P1).
            onFrequency: () => service.channelPostingFrequency(r.channelIdHex),
          ),
        if (pending.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            locale.tr('contact_requests_count', {'count': '${pending.length}'}),
            style: theme.textTheme.titleSmall?.copyWith(
                  color: needsOverlay ? Colors.white : colorScheme.primary,
                  fontWeight: FontWeight.w600,
                  shadows: overlayShadows,
                ),
          ),
        ),
        ...pending.map((c) => ListTile(
              leading: ProfileAvatar(
                base64: c.profilePictureBase64,
                backgroundColor: Colors.orange.shade100,
                fallback: const Icon(Icons.person_add, color: Colors.orange),
              ),
              title: Text(
                shownContactName(c.displayName, locale),
                style: TextStyle(
                  fontWeight: FontWeight.w500,
                  color: titleColor,
                  shadows: overlayShadows,
                ),
              ),
              subtitle: Text(
                c.nodeIdHex.substring(0, 16),
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  color: subtitleColor,
                  shadows: overlayShadows,
                ),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: Icon(Icons.close, color: colorScheme.error),
                    tooltip: locale.get('reject'),
                    onPressed: () {
                      showDialog(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: Text(locale.get('delete_contact_title')),
                          content: Text(locale.tr('delete_contact_confirm', {'name': shownContactName(c.displayName, locale)})),
                          actions: [
                            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
                            FilledButton(
                              style: FilledButton.styleFrom(backgroundColor: colorScheme.error),
                              onPressed: () {
                                Navigator.pop(ctx);
                                service.deleteContact(c.nodeIdHex, source: 'inbox_reject');
                              },
                              child: Text(locale.get('delete')),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.check, color: Colors.green),
                    tooltip: locale.get('accept'),
                    onPressed: () async {
                      final ok = await service.acceptContactRequest(c.nodeIdHex);
                      // §15.3 (S449 G-4): held until the invitation list is
                      // reconciled — accepted then without a second tap.
                      if (!ok &&
                          service.contactAcceptHeld(c.nodeIdHex) &&
                          context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content:
                                Text(locale.get('contact_accept_held'))));
                      }
                    },
                  ),
                ],
              ),
            )),
      ],
    );
  }

}

// ── Empty State ────────────────────────────────────────────────────────

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String text;
  final String? subtext;

  const _EmptyState({required this.icon, required this.text, this.subtext});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // On the photo/slate background the scheme's outline grey sat dark on
    // dark (S412); there the page foreground with the photo shadow.
    final fg = skinBackgroundForeground(context);
    final color = fg ?? colorScheme.outline;
    final shadows = skinBackgroundTextShadows(context);
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 56, color: color, shadows: shadows),
          const SizedBox(height: 12),
          Text(text, style: Theme.of(context).textTheme.titleMedium?.copyWith(color: color, shadows: shadows)),
          if (subtext != null) ...[
            const SizedBox(height: 4),
            Text(subtext!, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color, shadows: shadows)),
          ],
        ],
      ),
    );
  }
}

// ── Identity Tab Bar ──────────────────────────────────────────────────

class _IdentityTabBar extends StatelessWidget {
  final CleonaAppState appState;
  const _IdentityTabBar({required this.appState});

  @override
  Widget build(BuildContext context) {
    final identityMgr = IdentityManager();
    final identities = identityMgr.loadIdentities();
    final activeIdentity = identityMgr.getActiveIdentity();
    final creatingName = appState.creatingIdentityName;
    // Total items: existing identities + 1 placeholder if creating.
    final extraCount = creatingName != null ? 1 : 0;
    return Row(
      children: [
        Expanded(
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            itemCount: identities.length + extraCount,
            itemBuilder: (context, index) {
              // Placeholder "creating..." chip at the end
              if (index >= identities.length) {
                final brightness = Theme.of(context).brightness;
                final skinColor = Skins.byId(activeIdentity?.skinId)
                    .effectiveColor(brightness);
                return Padding(
                  padding: const EdgeInsets.only(right: 2),
                  child: _IdentityCreatingTab(
                    name: creatingName!,
                    skinColor: skinColor,
                  ),
                );
              }
              final identity = identities[index];
              final isActive = activeIdentity?.id == identity.id;

              // Get unread count for this identity from IPC client
              int unread = 0;
              if (!isActive && identity.nodeIdHex != null && appState.service is IpcClient) {
                unread = (appState.service as IpcClient).identityUnreadCounts[identity.nodeIdHex!] ?? 0;
              }

              final skin = Skins.byId(identity.skinId);
              final brightness = Theme.of(context).brightness;

              return Padding(
                padding: const EdgeInsets.only(right: 2),
                child: _IdentityTab(
                  name: identity.displayName,
                  isActive: isActive,
                  unreadCount: unread,
                  skinColor: skin.effectiveColor(brightness),
                  onTap: isActive
                      ? () => _openIdentityDetail(context, identity)
                      : () => appState.switchIdentity(identity),
                ),
              );
            },
          ),
        ),
        IconButton(
          onPressed: creatingName != null ? null : () => _showCreateDialog(context),
          icon: Icon(
            Skins.byId(IdentityManager().getActiveIdentity()?.skinId).addIdentityIcon,
            color: Skins.byId(IdentityManager().getActiveIdentity()?.skinId)
                .effectiveColor(Theme.of(context).brightness),
          ),
          iconSize: 28,
          padding: const EdgeInsets.only(right: 8),
        ),
      ],
    );
  }

  void _openIdentityDetail(BuildContext context, Identity identity) {
    final service = appState.service;
    if (service == null) return;
    final locale = AppLocale.read(context);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: appState),
            ChangeNotifierProvider.value(value: locale),
          ],
          child: IdentityDetailScreen(service: service, identity: identity),
        ),
      ),
    );
  }

  void _showCreateDialog(BuildContext context) {
    final controller = TextEditingController();
    final locale = AppLocale.read(context);
    final messenger = ScaffoldMessenger.of(context);
    void limitReached() => messenger.showSnackBar(
        SnackBar(content: Text(locale.get('identity_limit_reached'))));
    if (IdentityManager().loadIdentities().length >= kMaxIdentitiesPerDevice) {
      limitReached();
      return;
    }
    // §4.5.1, §13.7 (S413 B-4): no new index while the search for the
    // identities of the words runs — it might be one in use elsewhere.
    void runOpen() => messenger.showSnackBar(
        SnackBar(content: Text(locale.get('identity_run_open'))));
    if (IdentityManager().identityRunOpen()) {
      runOpen();
      return;
    }
    void create(BuildContext ctx, String name) {
      Navigator.pop(ctx);
      appState.createAndSwitchIdentity(name).catchError((Object e) {
        if (e is IdentityLimitReached) {
          limitReached();
          return;
        }
        if (e is IdentityRunOpen) {
          runOpen();
          return;
        }
        if (e is IdentityCreateFailed) {
          messenger.showSnackBar(SnackBar(
              content: Text(locale.tr('error_generic', {'error': '$e'}))));
          return;
        }
        throw e;
      });
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('new_identity')),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(labelText: locale.get('name_label'), hintText: locale.get('identity_name_hint'), border: const OutlineInputBorder()),
          autofocus: true,
          onSubmitted: (_) {
            final name = controller.text.trim();
            if (name.isNotEmpty) create(ctx, name);
          },
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(locale.get('cancel'))),
          FilledButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) create(ctx, name);
            },
            child: Text(locale.get('create')),
          ),
        ],
      ),
    );
  }
}

// ── Single Identity Tab ───────────────────────────────────────────────

class _IdentityTab extends StatelessWidget {
  final String name;
  final bool isActive;
  final int unreadCount;
  final Color skinColor;
  final VoidCallback? onTap;

  const _IdentityTab({
    required this.name,
    required this.isActive,
    this.unreadCount = 0,
    required this.skinColor,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final character = theme.character;
    final isPhotoMode = character.surfaceRenderMode == SurfaceRenderMode.photo;
    final isSlateMode = character.surfaceRenderMode == SurfaceRenderMode.cssSlate;
    final overlayShadows = isPhotoMode
        ? const <Shadow>[
            Shadow(color: Color(0xE6000000), blurRadius: 2, offset: Offset(0, 1)),
            Shadow(color: Color(0x99000000), blurRadius: 6, offset: Offset(0, 2)),
          ]
        : null;

    // Active: show a semi-transparent chip background so the active tab stands
    // out against photos. Inactive: no chip bg so the photo shines through.
    final activeChipColor = isPhotoMode
        ? Colors.black.withValues(alpha: 0.45)
        : colorScheme.surface;
    final inactiveTextColor = (isPhotoMode || isSlateMode)
        ? Colors.white.withValues(alpha: 0.85)
        : colorScheme.onSurfaceVariant;
    final activeTextColor = isPhotoMode ? Colors.white : skinColor;

    return InkWell(
        onTap: onTap,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          decoration: BoxDecoration(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
            color: isActive ? activeChipColor : Colors.transparent,
            border: isActive
                ? Border.all(color: skinColor, width: 1.5)
                : Border.all(color: Colors.transparent),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Skin color dot indicator
              Container(
                width: 8,
                height: 8,
                margin: const EdgeInsets.only(right: 4),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: skinColor,
                ),
              ),
              Text(
                name,
                style: TextStyle(
                  color: isActive ? activeTextColor : inactiveTextColor,
                  fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
                  fontSize: 12,
                  shadows: overlayShadows,
                ),
              ),
              if (unreadCount > 0) ...[
                const SizedBox(width: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: colorScheme.error,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    unreadCount > 99 ? '99+' : '$unreadCount',
                    style: TextStyle(
                      color: colorScheme.onError,
                      fontSize: 9,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
    );
  }
}

// ── Identity Creating Placeholder Tab ─────────────────────────────────

/// Shown in [_IdentityTabBar] while PQ keygen is running for a new identity.
/// Displays a dimmed chip with the identity name and a small spinner so the
/// user knows that key generation is in progress.
class _IdentityCreatingTab extends StatelessWidget {
  final String name;
  final Color skinColor;

  const _IdentityCreatingTab({
    required this.name,
    required this.skinColor,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final character = theme.character;
    final isPhotoMode = character.surfaceRenderMode == SurfaceRenderMode.photo;
    final isSlateMode = character.surfaceRenderMode == SurfaceRenderMode.cssSlate;
    final overlayShadows = isPhotoMode
        ? const <Shadow>[
            Shadow(color: Color(0xE6000000), blurRadius: 2, offset: Offset(0, 1)),
            Shadow(color: Color(0x99000000), blurRadius: 6, offset: Offset(0, 2)),
          ]
        : null;
    final textColor = (isPhotoMode || isSlateMode)
        ? Colors.white.withValues(alpha: 0.5)
        : colorScheme.onSurfaceVariant.withValues(alpha: 0.6);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
        border: Border.all(
          color: skinColor.withValues(alpha: 0.4),
          width: 1,
          strokeAlign: BorderSide.strokeAlignInside,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Spinner instead of static color dot
          SizedBox(
            width: 10,
            height: 10,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: skinColor.withValues(alpha: 0.7),
            ),
          ),
          const SizedBox(width: 4),
          Text(
            name,
            style: TextStyle(
              color: textColor,
              fontWeight: FontWeight.normal,
              fontSize: 12,
              fontStyle: FontStyle.italic,
              shadows: overlayShadows,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Connection display (§22.9, ONE indicator) ───────────────────────
//
// S388, owner decision E3 = A / E5 = a (V4.2 §22.9 in the version of the
// approved proposal A2): "The tray and the GUI show **one**
// indicator: the readiness state of §22.7 (`searching` / `connecting` /
// `ready`), with a 30-s pulse freeze … There is no separate connection
// tier and no reachability mark (§12.3)".
//
// Until S388 a five-level display stood here (`_computeTier`:
// strong/good/medium/weak/offline from connection type, outgoing
// sync partners and port mapping) and next to it a reachability mark
// (`_ReachabilityMark`, incoming sync partners). Both have gone:
// the level was a second calculation that needs no user action,
// and the mark said at most "seen from outside", not "reachable
// from outside".
//
// The mapping state -> image stands in `readinessIconName`
// (`lib/core/tray/tray_status.dart`) — the same function that both
// trays use. The state `searching` pulses and freezes after 30 s
// (a pure UI measure against software GPU load, independent of the
// network model).

class _ConnectionStatusIcon extends StatefulWidget {
  final CleonaAppState appState;
  const _ConnectionStatusIcon({required this.appState});

  @override
  State<_ConnectionStatusIcon> createState() => _ConnectionStatusIconState();
}

class _ConnectionStatusIconState extends State<_ConnectionStatusIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;

  // Pulse conveys `searching` visually, but a node without an answering
  // neighbour may stay there for a long time. After this window, freeze the
  // animation: the icon stays on `searching`, but we stop requesting a
  // repaint every frame. Resumes on the next entry into `searching`
  // (e.g. after a network change).
  static const _pulseFreezeAfter = Duration(seconds: 30);
  Timer? _pulseFreezeTimer;
  bool _pulseFrozen = false;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );
    _pulseAnimation = Tween<double>(begin: 0.3, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _pulseFreezeTimer?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    // The ONE quantity (§22.9, E3 = A). `readinessState` is the same
    // getter that the tray in the daemon and the badge in the statistics screen
    // read — no second calculation path from connection type or partner counts.
    final readiness = widget.appState.readinessState;

    final assetPath = 'assets/${readinessIconName(readiness)}.png';
    final tooltip = locale.get(readinessKey(readiness));
    final searching = readiness != kReadinessReady &&
        readiness != kReadinessConnecting;

    // Start/stop pulse animation for searching state. Auto-freeze after
    // _pulseFreezeAfter so long-running no-peer situations don't burn CPU
    // at 60 FPS (on software GPU, this amplifies to multi-100% host load).
    if (searching) {
      if (!_pulseFrozen && !_pulseController.isAnimating) {
        _pulseController.repeat(reverse: true);
      }
      _pulseFreezeTimer ??= Timer(_pulseFreezeAfter, () {
        if (!mounted) return;
        setState(() {
          _pulseFrozen = true;
          _pulseController.stop();
        });
      });
    } else {
      _pulseFreezeTimer?.cancel();
      _pulseFreezeTimer = null;
      _pulseFrozen = false;
      if (_pulseController.isAnimating) {
        _pulseController.stop();
        _pulseController.value = 1.0;
      }
    }

    final image = Image.asset(
      assetPath,
      width: 28,
      height: 28,
      filterQuality: FilterQuality.medium,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => _handleTap(readiness, locale),
          child: searching
              ? (_pulseFrozen
                  // Pulse frozen after _pulseFreezeAfter — render at static
                  // 70% opacity so a frozen `searching` stays visually
                  // distinct from the other states (which render at full
                  // opacity). Observed 2026-05-15 with the former tiers:
                  // without it, users misread the frozen icon.
                  ? Opacity(opacity: 0.7, child: image)
                  : AnimatedBuilder(
                      animation: _pulseAnimation,
                      builder: (_, child) => Opacity(
                        opacity: _pulseAnimation.value,
                        child: child,
                      ),
                      child: image,
                    ))
              : image,
        ),
      ),
    );
  }

  /// A tap answers the question in EVERY state — with the word of the
  /// state and the same explanatory text that the badge in the
  /// statistics screen shows (`readiness_*_hint`).
  ///
  /// S388: until then the tap branched by level. `strong` stayed
  /// mute (finding gui-66 66.05), `good` opened the NAT wizard
  /// via `requestNatWizard()`, the other three showed `conn_*_explain`.
  /// With the level the condition "fixed connection without port mapping"
  /// went away, on which the wizard depended; the user path there via
  /// this icon no longer exists (open point in report S388).
  void _handleTap(String readiness, AppLocale locale) {
    if (widget.appState.service == null) return;
    _showExplainDialog(
      title: locale.get(readinessKey(readiness)),
      body: locale.get(readinessHintKey(readiness)),
    );
  }

  void _showExplainDialog({required String title, required String body}) {
    final locale = AppLocale.read(context);
    // useRootNavigator: the status icon lives in an AppBar inside a nested
    // Navigator context on Android — without this flag the dialog route can
    // be pushed onto a non-visible sub-Navigator and only the barrier dim
    // reaches the screen while the AlertDialog renders in a detached tree.
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Text(body),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(locale.get('close')),
          ),
        ],
      ),
    );
  }
}


/// Signal-style donation banner — subtle card at top of conversation list.
/// Dismissible for 30 days; the date lies in the device database
/// (`gui_device_setting.dart`, v4_2 §4.5.3).
class _DonationBanner extends StatefulWidget {
  const _DonationBanner();

  @override
  State<_DonationBanner> createState() => _DonationBannerState();
}

class _DonationBannerState extends State<_DonationBanner> {
  bool _dismissed = true; // hidden until the stored date is read

  @override
  void initState() {
    super.initState();
    _checkDismissed();
  }

  void _checkDismissed() {
    final service = context.read<CleonaAppState>().service;
    // No service, no stored date: stay hidden rather than nag on every start.
    if (service == null) return;
    final until =
        service.guiDeviceSettings[kGuiFieldDonationBannerUntil] as int? ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (mounted) setState(() => _dismissed = now < until);
  }

  Future<void> _dismiss() async {
    // Dismiss for 30 days
    final until =
        DateTime.now().millisecondsSinceEpoch + 30 * 24 * 60 * 60 * 1000;
    await context
        .read<CleonaAppState>()
        .service
        ?.setGuiDeviceSetting(kGuiFieldDonationBannerUntil, until);
    if (mounted) setState(() => _dismissed = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_dismissed) return const SizedBox.shrink();

    final locale = AppLocale.read(context);
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Card(
        elevation: 0,
        // On the photo/slate background a 30 % tint left text and the
        // "dismiss" button on the photo (S412); there the card is the
        // scheme's own light surface, on which its colours were chosen.
        color: skinBackgroundForeground(context) != null
            ? colorScheme.surface.withValues(alpha: 0.92)
            : colorScheme.primaryContainer.withValues(alpha: 0.3),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.favorite_border, color: colorScheme.primary, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      locale.get('donate_banner_text'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton(
                    onPressed: _dismiss,
                    child: Text(locale.get('donate_dismiss'),
                        style: const TextStyle(fontSize: 12)),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const DonationScreen()),
                    ),
                    child: Text(locale.get('donate_button'),
                        style: const TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

