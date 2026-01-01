import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:cleona/core/channels/system_channel_hub.dart';
import 'package:cleona/core/moderation/case_candidates.dart'
    show CandidateRegistration;
import 'package:cleona/core/moderation/case_file.dart' show CaseFile;
import 'package:cleona/core/moderation/channel_report.dart' as rep;
import 'package:cleona/core/moderation/channel_report_ledger.dart';
import 'package:cleona/core/moderation/consequences.dart';
import 'package:cleona/core/moderation/csam_consumption.dart';
import 'package:cleona/core/moderation/csam_objects.dart'
    show CsamAppeal, CsamObjectType, CsamQuorumObject, csamTypeOf;
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_vote.dart';
import 'package:cleona/core/moderation/juror_pull.dart'
    show JurorSelf, JurorTemplate;
import 'package:cleona/core/moderation/moderation_config.dart'
    show JuryConsequence, ModerationConfig, ReportCategory;
import 'package:cleona/core/moderation/csam_procedure.dart';
import 'package:cleona/core/moderation/moderation_cover.dart';
import 'package:cleona/core/moderation/moderation_desk.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/objection.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/resolution.dart';
import 'package:cleona/core/moderation/role_pseudonym.dart';
import 'package:cleona/core/moderation/seat_ledger.dart' show HeldVote;
import 'package:cleona/core/moderation/verdict.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/util/hex.dart';
import 'package:cleona/core/service/public_channel_directory.dart';
import 'package:cleona/core/service/service_context.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/shared_key_state.dart' show SharedKeyState;
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;
import 'package:cleona/generated/proto/transport.pb.dart' as proto;
import 'package:cleona/core/service/harvest_event.dart';
import 'package:mycelium/durable_attestation.dart'
    show DurableAttestation, attestedMinute, attestedStart;

// ── Evidence of a channel report (§16.4) ────────────────────────────

/// §16.4: "A channel report names 3–10 concrete posts as evidence".
const int kChannelReportMinEvidence = 3;

/// Upper bound of the same rule (§16.4).
const int kChannelReportMaxEvidence = 10;

/// Whether a channel report of [category] names evidence posts. The ONE
/// place that answers it — the report dialog (`chat_screen.dart`) and the
/// send check ([ChannelModerationService.reportChannel]) ask here.
///
/// Every category except CSAM: the reporter ticks 3-10 posts. A CSAM
/// reporter ticks none, so that nobody has to look at such material in
/// order to report it; the device attaches the newest posts of the channel
/// it holds, at most [kChannelReportMaxEvidence] (§16.4, D-143).
bool channelReportNeedsEvidence(ReportCategory category) =>
    category != ReportCategory.illegalCSAM;

/// Whether [count] evidence posts satisfy §16.4 for a report of [category]:
/// 3-10 ticked posts, or for CSAM at most 10 attached ones (a channel may
/// hold fewer).
bool channelReportEvidenceValid(ReportCategory category, int count) =>
    channelReportNeedsEvidence(category)
        ? count >= kChannelReportMinEvidence &&
            count <= kChannelReportMaxEvidence
        : count <= kChannelReportMaxEvidence;

// The 32-byte evidence-post reference (§16.4: a report names
// "evidence-post references", the case orders them by "the smaller post
// hash") is the SHA-256 of the post's sealed entry as every reader of the
// channel collects it from the keepers (S446 K8c, replacing the S444 K5
// reading "SHA-256 of the message identifier" before any release carried a
// report). Two reporters of the same post name the same reference; its
// first 16 bytes are the entry hash a keeper lists, so a juror fetches
// exactly the evidence. The reporting device knows it for every post it
// took within the last 7 days ([ChannelModerationService.evidenceReference]).

// ── The desk link: one per device ─────────────────────────────────────

/// The services of this device's identities at the device's moderation
/// desk (plan S444 §3 S6, K3 report §2 "K3 ↔ K5"): the desk asks ONE
/// `selves`, ONE `onTemplate` and the store keeps ONE language set, while
/// every identity has its own service. The link holds them.
class _DeskLink {
  final ModerationDesk desk;
  final List<ChannelModerationService> services = [];
  _DeskLink(this.desk);
}

/// [DeviceStore.areaDevice]: the selection period of this device's last own
/// registration or renewal, `{'v': <period>}` — §16.5 "Feed-in" (2): "A
/// device deposits at most one registration or renewal of its own per
/// selection period", for every identity of the device alike.
const String kModerationRegistrationPeriodKey = 'moderation_registration_period';

// ── ChannelModerationService ────────────────────────────────────────

/// The moderation service of one identity: its registration (§16.3, §16.5),
/// its reports (§16.4 "Reports"), its votes (§16.4 "Vote via LRS"), the
/// operator's objection, resolution and appeal (§16.4, §16.6), and the
/// consequences as the UI reads them. Everything goes over the device's
/// moderation desk (`moderation_desk.dart`); moderation objects are objects,
/// not messages, and never go over `sendToUser()` (§16.0, §22.5).
///
/// No traffic of its own and no clock (CLAUDE.md rule 5): every call
/// answers the user's action or an event the desk reports (an object held,
/// an edge of §16.0, the user opened the search or the requests tab).
class ChannelModerationService {
  final ServiceContext _ctx;
  final CLogger _log;

  ModerationConfig moderationConfig;

  /// The drawn requests of this identity (§16.4 "Pull instead of push"),
  /// keyed `<case id hex>/<round>`; with the own vote once cast.
  final Map<String, JuryRequest> pendingJuryRequests = {};

  /// The own reports of this identity (report hash hex → framed report),
  /// with the consumption object of a CSAM report ([_ownConsumptions]).
  final Map<String, Uint8List> _ownReports = {};
  final Map<String, Uint8List> _ownConsumptions = {};

  /// The hub of this device, set by the service (`cleona_service.dart`).
  /// Read when needed: the hub needs the device database.
  SystemChannelHub? Function()? hubOf;

  void Function(JuryRequest request)? onJuryRequestReceived;

  /// The CSAM special procedure over the held objects of the moderation
  /// channel (§16.6, `csam_procedure.dart`); built with the desk link.
  CsamProcedureDesk? csamDesk;

  ModerationDesk? _desk;
  RolePseudonym? _pseudonym;
  bool _pseudonymTried = false;

  /// The channel directory of this identity (§16.3; plan S444 K6): creating
  /// a public channel, the own entry, the search.
  late final PublicChannelDirectory directory = PublicChannelDirectory(
      desk: () => desk,
      pseudonym: () => rolePseudonym,
      store: _ctx.store,
      profileDir: _ctx.profileDir);

  /// The shared-key state of a channel (§16.2.5) — the reading material of
  /// its directory entry; set by the service (`cleona_service.dart`).
  SharedKeyState? Function(String channelIdHex)? sharedKeyOf;

  /// Takes the reading material of a held directory entry into the shared
  /// key state of a reader and collects (§16.3 "A reader takes the reading
  /// material from the entry"); set by the service (`cleona_service.dart`).
  /// Returns whether the material was taken.
  bool Function(String channelIdHex, DirectoryEntry entry)? readFrom;

  /// An owner restored from its bundle waits for the held directory entry of
  /// its public channel before it draws the next generation (§13.2.1); asked
  /// when a directory entry is held here and at every edge of §16.0. Set by
  /// the recovery path (`cleona_service_recovery_groups.dart`).
  void Function()? ownEntryAwaited;

  /// Takes a channel into the service's own channel list; set by the
  /// service (`cleona_service.dart`). The service hands its context
  /// `channels` out as an unmodifiable view — writing into it threw in
  /// [joinPublicChannel] (S446 K8b, smoke_public_channel_read J8). `null`:
  /// a context whose `channels` map is writable (the probes' contexts).
  void Function(ChannelInfo channel)? channelAdd;

  /// The evidence-post reference of the post [messageId] in the public
  /// channel [channelIdHex] (§16.4 "Reports", S446 K8c): the SHA-256 of
  /// its sealed entry, `null` when this device did not take the post from
  /// a keeper within the last 7 days; set by the service
  /// (`cleona_service.dart`). Without it no post can be named.
  Uint8List? Function(String channelIdHex, String messageId)? evidenceReference;

  ChannelModerationService(this._ctx, {ModerationConfig? config})
      : moderationConfig = config ?? ModerationConfig.production(),
        _log = CLogger.get('moderation', profileDir: _ctx.profileDir);

  /// List of pending jury requests (for IPC/UI).
  List<JuryRequest> get pendingJuryRequestsList => pendingJuryRequests.values.toList();

  /// The minute of this event as the ages and the procedure count it: live
  /// the start of the UTC day (§16.0 "The attestation"), beta the minute.
  int get _nowMinute => csamEventMinute(DateTime.now());

  String get _identityId => _ctx.identity.userIdHex;

  /// The role pseudonym of this identity (§16.5 "Pseudonyms"), `null` for
  /// an identity without the HD derivation.
  RolePseudonym? get rolePseudonym {
    if (_pseudonymTried) return _pseudonym;
    _pseudonymTried = true;
    final seed = _ctx.identity.masterSeed;
    final index = _ctx.identity.hdIndex;
    if (seed == null || index == null) return null;
    return _pseudonym = RolePseudonym.derive(seed, index);
  }

  // ── The desk ────────────────────────────────────────────────────

  static final Expando<_DeskLink> _links = Expando('moderation-desk-link');

  /// The device's moderation desk with this service linked to it, or
  /// `null` (no hub, or a hub without the moderation channel).
  ModerationDesk? get desk {
    final d = _desk;
    if (d != null) return d;
    final hub = hubOf?.call();
    final found = hub == null ? null : ModerationDesk.of(hub);
    if (found != null) _link(found);
    return found;
  }

  /// Links this service to [d] (K3 report §2 "K3 ↔ K5"): the desk asks
  /// every linked identity's pseudonym (`selves`), hands every drawn
  /// request to every linked service ([jurorTemplateFormed] takes its own),
  /// tells every service of its edges, and the store holds the languages of
  /// every own registration. Then the juror pull derives its templates
  /// again — at the desk's start no pseudonym was known yet.
  ///
  /// The edge reaches the service through the desk's `evaluate` hook, which
  /// the procedure (package K4) sets too: the link keeps an `evaluate` that
  /// is there and calls it; a procedure attached after the link must keep
  /// the link's hook the same way (report S444-P39 §5).
  void _link(ModerationDesk d) {
    _desk = d;
    var link = _links[d];
    if (link == null) {
      final l = link = _DeskLink(d);
      _links[d] = l;
      d.selves = () => [for (final s in l.services) ?s._jurorSelf];
      d.store.ownPseudonym = (k) =>
          d.selves().any((s) => bytesToHex(s.pseudonym) == bytesToHex(k));
      d.onTemplate = (t) {
        for (final s in l.services) {
          s.jurorTemplateFormed(t, s._identityId);
        }
      };
      d.onWithdrawn = (id) {
        for (final s in l.services) {
          s.jurorCaseWithdrawn(id);
        }
      };
      final inner = d.evaluate;
      d.evaluate = (t) {
        for (final s in [...l.services]) {
          s._deskTrigger(t);
        }
        return inner?.call(t) ?? const [];
      };
    }
    if (!link.services.contains(this)) link.services.add(this);
    csamDesk ??= _buildCsamDesk(d);
    _storeLanguages();
    d.pull.restore(d.store);
  }

  JurorSelf? get _jurorSelf {
    final p = rolePseudonym;
    return p == null ? null : JurorSelf(_identityId, p.publicKey);
  }

  /// An event of the desk: an edge or the user opened the search or the
  /// requests tab (§16.0) — the own registration takes its step there
  /// (§16.5: a change, a renewal "at the next edge").
  void _deskTrigger(ModerationTrigger t) {
    switch (t.kind) {
      case ModerationTriggerKind.edge:
      case ModerationTriggerKind.opened:
        registrationAtEvent(edge: true);
        ownEntryAwaited?.call();
        // §16.3: a changed own entry is renewed at the next edge (K6).
        directory.renewOwn(_ctx.channels.values,
            (id) => sharedKeyOf?.call(id));
      case ModerationTriggerKind.kept:
        // An own renewal keeps its first generation from the deposit on
        // (`ModerationDesk.deposit`, D-212): nothing to add here. A directory
        // entry held now may be the one a restored owner waits for.
        if (t.object?.kind == ModerationKind.directoryEntry) {
          ownEntryAwaited?.call();
        }
    }
  }

  /// Links the service to the desk now — at the start of the service, so
  /// that a drawn request and an edge reach it before the user asks.
  void attachDesk() {
    desk;
  }

  // ── Own registration (§16.3 "Publisher registration", §16.5) ───────

  static const String areaRegistration = 'moderation_registration';
  static const String _kSingle = '_';

  /// The row of [areaRegistration] with the languages the user chose for a
  /// public channel its registration did not name yet (S444 K7, P41-3).
  static const String _kWished = 'wished';

  /// The wished channel languages (see [_kWished]).
  List<String> _wishedLanguages() {
    try {
      final l = _ctx.store.loadArea(areaRegistration)[_kWished]?['l'];
      return l is List ? [for (final c in l) if (c is String) c] : const [];
    } catch (e) {
      _log.warn('moderation: wished channel languages unreadable: $e');
      return const [];
    }
  }

  /// Whether this identity may create a public channel [name] in
  /// [language] now: `null` when it may, else the reason
  /// (`PublicChannelRefusal.name`). A language the registration does not
  /// name (D-148) is taken up as a wished language: [registrationLanguages]
  /// names it from now on, so the next generation goes out at the next edge
  /// (§16.5, owner E-22 "a": it counts from the age of that generation).
  /// A registration names at most eight languages (§16.5): when it already
  /// does, a further one is not wished and the answer is `languagesFull`.
  /// Sends nothing itself.
  String? publicChannelRefusal(String name, String language) {
    final r = directory.refusal(name: name, language: language);
    if (r == PublicChannelRefusal.languageMissing) {
      final l = moderationLanguageOf(language);
      final p = rolePseudonym;
      final held = p == null
          ? null
          : desk?.store.registrationLineageOf(p.publicKey)?.current;
      final own = registrationLanguages();
      final named = held == null
          ? own
          : _languagesWanted(
              held.languages, own, _broughtOf(_ownRegistrationRecord()));
      if (l != null &&
          !named.contains(l) &&
          named.length >= Registration.kMaxLanguages) {
        _log.info('moderation: channel language $l not wished — the '
            'registration names ${Registration.kMaxLanguages} languages already');
        return 'languagesFull';
      }
      final wished = _wishedLanguages();
      if (l != null && !wished.contains(l)) {
        try {
          _ctx.store.putEntry(areaRegistration, _kWished, {'l': [...wished, l]});
          _log.info('moderation: channel language $l wished for the next '
              'registration generation');
        } catch (e) {
          _log.warn('moderation: wished channel language not saved: $e');
        }
      }
    }
    return r?.name;
  }

  /// The languages a registration of this identity names (plan S444
  /// question 1 a, owner E-21 "F-43 a"): the app language, the languages of
  /// the identity's own public channels and the wished channel languages
  /// ([publicChannelRefusal]), at most eight.
  List<String> registrationLanguages() {
    final hub = hubOf?.call();
    final db = hub?.db;
    final out = <String>[];
    void add(String? code) {
      final l = moderationLanguageOf(code);
      if (l != null && !out.contains(l) && out.length < Registration.kMaxLanguages) {
        out.add(l);
      }
    }

    add(SystemChannelHub.appLanguageOf(db is DeviceStore ? db : null));
    for (final c in _ctx.channels.values) {
      if (c.isPublic && c.ownerNodeIdHex == _identityId) add(c.language);
    }
    _wishedLanguages().forEach(add);
    return out;
  }

  /// The own registration this device last sent out or took as its basis from
  /// another own device (§16.5), or `null`: `'g'` generation, `'o'` over 18,
  /// `'j'` jury, `'l'` languages, `'m'` minute, `'f'` the frame (base64),
  /// `'w'` `'d'` once deposited — absent on a record written while
  /// registrations were fed into the cover stream ([_depositFedBefore]).
  /// `'c'`: the languages this device brought in ([_broughtOf]); `'u'`: its
  /// switches [over 18, jury] as last registered or found registered
  /// ([_saidOf]); `'s'`: its switches as the user set them on this device,
  /// until this device repeated them once against another device's
  /// registration. The three are absent on a record of an older version.
  Map<String, dynamic>? _ownRegistrationRecord() {
    try {
      return _ctx.store.loadArea(areaRegistration)[_kSingle];
    } catch (e) {
      _log.warn('moderation: own registration record unreadable: $e');
      return null;
    }
  }

  void _ownRegistrationSave(Map<String, dynamic> record) {
    try {
      _ctx.store.putEntry(areaRegistration, _kSingle, record);
    } catch (e) {
      _log.warn('moderation: own registration record not saved: $e');
    }
  }

  int? _deviceLastPeriod(SystemChannelHub hub) {
    final v = hub.db?.loadArea(DeviceStore.areaDevice)[
        kModerationRegistrationPeriodKey]?['v'];
    return v is int ? v : null;
  }

  void _deviceFed(SystemChannelHub hub, int period) {
    hub.db?.putEntry(DeviceStore.areaDevice, kModerationRegistrationPeriodKey,
        {'v': period});
  }

  /// The step of the own registration at an event (§16.3, §16.5):
  ///
  ///   * none yet and "over 18" on: generation 0 — at the user's switch
  ///     ([edge] false, "registers … proactively when 'I am over 18' is
  ///     activated") and at every later edge until it went out;
  ///   * a change of the over-18 declaration, the jury opt-in or the
  ///     languages: the next generation at the next edge (owner E-22 "a");
  ///   * the validity year over (`RenewalAction.renew`): the next generation
  ///     at the edge;
  ///   * several own devices (owner S475 E-12, E-16): the held registration
  ///     is the basis on each of them; a missing own language is added, a
  ///     second object of the held generation is merged into the next one.
  ///     For a switch builds the device whose own switch changed since it
  ///     last agreed, and once more the one the user switched on.
  ///
  /// A change and a renewal carry generation 0 whole with its attestations;
  /// they wait until this device holds generation 0 with an age. At most one
  /// own registration per selection period and device (§16.5 (2)); the same
  /// one deposited again at an edge does not count. Returns a word for the
  /// log and the smoke; never sends anything but the one object — and, once
  /// per record at an edge, one fed into the cover stream before
  /// registrations were deposited ([_depositFedBefore]).
  String registrationAtEvent({required bool edge}) {
    final p = rolePseudonym;
    final d = desk;
    final hub = hubOf?.call();
    if (p == null || d == null || hub == null) return 'unavailable';
    var fed = _ownRegistrationRecord();
    final adult = _ctx.identity.isAdult;
    final langs = registrationLanguages();
    if (langs.isEmpty) return 'no-language';
    final jury = adult && _ctx.identity.reviewEnabled;
    final now = _nowMinute;
    final periods = SelectionPeriods.active;
    bool mayFeed() => periods.mayFeedOwnRegistration(
        lastFedPeriod: _deviceLastPeriod(hub), nowMinute: now);
    final own = [...langs]..sort();
    final flags = [adult, jury];

    if (edge && fed != null && fed['w'] != 'd' && _depositFedBefore(d, fed)) {
      fed = {...fed, 'w': 'd'};
      _ownRegistrationSave(fed);
    }
    if (!edge && fed != null) {
      // The user switched on this device: its word may be repeated once.
      fed = {...fed, 's': flags};
      _ownRegistrationSave(fed);
    }

    final lineage = d.store.registrationLineageOf(p.publicKey);
    final gen = (fed?['g'] as num?)?.toInt();
    if (lineage == null || (gen != null && gen > lineage.current.generation)) {
      // No registration of the pseudonym is held here, or not yet the one
      // this device sent last: the record is all there is to compare with.
      if (fed == null) {
        if (!adult) return 'none';
        if (!mayFeed()) return 'waiting-period';
        final r = Registration.create(
            pseudonym: p, languages: langs, over18: true, juryOptIn: jury);
        final o = ModerationObject.frame(ModerationKind.registration, r.bytes);
        return _registrationOut(d, hub, o, r, now, 'first',
            brought: own, said: flags, switched: edge ? null : flags);
      }
      final changed = (fed['o'] as bool? ?? false) != adult ||
          (fed['j'] as bool? ?? false) != jury ||
          (adult && _stringsOf(fed['l']).join(',') != own.join(','));
      return !changed ? 'current' : edge ? 'waiting-own' : 'pending';
    }

    // §16.5: a device that holds a registration of its pseudonym builds on
    // it, whichever own device deposited it.
    final held = lineage.current;
    final heldFlags = [held.over18, held.juryOptIn];
    final sibling = d.store.registrationSiblingOf(p.publicKey);
    final frame = base64Encode(
        ModerationObject.frame(ModerationKind.registration, held.bytes).bytes);
    var taken = false;
    if (fed == null || fed['f'] != frame) {
      if (fed != null && fed['w'] != 'd') _withdrawFedBefore(d, fed);
      final there = {...held.languages, ...?sibling?.languages};
      fed = {
        'g': held.generation,
        'o': held.over18,
        'j': held.juryOptIn,
        'l': held.languages,
        'm': now,
        'f': frame,
        'w': 'd',
        'c': [for (final l in _broughtOf(fed)) if (there.contains(l)) l],
        'u': fed == null ? flags : _saidOf(fed),
        's': ?(fed == null ? (edge ? null : flags) : fed['s']),
      };
      _ownRegistrationSave(fed);
      _storeLanguages();
      taken = true;
      _log.info('moderation: the held own registration generation '
          '${held.generation} (${held.languages.join(',')}) is the basis now');
    }
    final brought = _broughtOf(fed);
    final agree = _same(heldFlags, flags);
    if (agree && !_same(_saidOf(fed), flags)) {
      fed = {...fed, 'u': flags};
      _ownRegistrationSave(fed);
    }
    final said = _saidOf(fed);
    final switched = _flagsOf(fed['s']);
    final repeats = !agree && _same(said, flags) && _same(switched, flags);
    final switches = !agree && (repeats || !_same(said, flags));

    // What the next generation names.
    final List<String> want;
    final List<bool> wantFlags;
    if (sibling != null) {
      // §16.5: another object of the held generation was met — the first
      // eight languages of both, a switch only where both carry it. The same
      // on every own device, so that they deposit the same object.
      want = ({...held.languages, ...sibling.languages}.toList()..sort())
          .take(Registration.kMaxLanguages)
          .toList();
      wantFlags = [
        held.over18 && sibling.over18,
        held.juryOptIn && sibling.juryOptIn,
      ];
    } else {
      wantFlags = switches ? flags : heldFlags;
      // With "over 18" off the languages stay those held: the object then
      // names no role, and a change of the app language alone must not
      // deposit a generation per period.
      want = wantFlags[0]
          ? _languagesWanted(held.languages, langs, brought)
          : held.languages;
    }
    final changed = sibling != null ||
        !_same(wantFlags, heldFlags) ||
        want.join(',') != held.languages.join(',');
    // Of the languages [named] those this device brought in, now or before.
    List<String> broughtInto(List<String> named) => sibling != null
        ? brought
        : [
            for (final l in named)
              if (own.contains(l) &&
                  (brought.contains(l) || !held.languages.contains(l)))
                l,
          ];

    var renew = false;
    final renewed = lineage.renewedAtMinute;
    if (renewed != null) {
      final ages = RegistrationAges.active;
      final action = ages.renewalAtEdge(
          renewedAt: attestedStart(renewed, inMinutes: ages.ageInMinutes),
          now: DateTime.now().toUtc());
      if (action == RenewalAction.registerAnew) {
        // §16.5: "a pseudonym whose registration lapsed registers anew
        // from age zero" (S444 K5b, P39-4): the next generation marked
        // anew, without a first generation — its own attestations start
        // the age. Only with "over 18" on; at an edge, like a renewal.
        if (!adult) return 'lapsed';
        if (!edge) return 'pending';
        if (!mayFeed()) return 'waiting-period';
        final anew = sibling != null
            ? want
            : _languagesWanted(held.languages, langs, brought);
        final r = Registration.registerAnew(
            pseudonym: p,
            lapsed: held,
            languages: anew,
            over18: true,
            juryOptIn: jury);
        if (r == null) return 'no-generation';
        final o = ModerationObject.frame(ModerationKind.registration, r.bytes);
        return _registrationOut(d, hub, o, r, now, 'anew after a lapse',
            brought: broughtInto(anew), said: flags, switched: switched);
      }
      renew = action == RenewalAction.renew;
    }
    if (!changed && !renew) return taken ? 'held' : 'current';
    if (!edge) return 'pending';
    final first = _firstGenerationOf(d.store, lineage);
    if (first == null || attestedMinute(first.attestations) == null) {
      return 'waiting-age';
    }
    if (!mayFeed()) return 'waiting-period';
    final next = Registration.renewal(
        pseudonym: p,
        current: held,
        firstFrame: first.frame,
        firstAttestations: first.attestations,
        languages: want,
        over18: wantFlags[0],
        juryOptIn: wantFlags[1]);
    if (next == null) return 'no-generation';
    final o = ModerationObject.frame(
        ModerationKind.registration, next.registration.bytes);
    // §16.5: the renewal carries its first generation (S444 K5b, P39-3).
    return _registrationOut(d, hub, o, next.registration, now,
        renew && !changed ? 'renewal' : 'change',
        appendix: next.first.appendix,
        brought: broughtInto(want),
        said: sibling != null ? wantFlags : (switches ? flags : said),
        switched: sibling == null && repeats ? null : switched);
  }

  static List<String> _stringsOf(Object? v) =>
      v is List ? v.whereType<String>().toList() : const [];

  static List<bool>? _flagsOf(Object? v) =>
      v is List && v.length == 2 && v.every((x) => x is bool)
          ? v.cast<bool>()
          : null;

  static bool _same(List<bool>? a, List<bool>? b) =>
      a != null && b != null && a[0] == b[0] && a[1] == b[1];

  /// The languages this device brought into the registration; a record of
  /// an older version named its own languages alone.
  static List<String> _broughtOf(Map<String, dynamic>? fed) =>
      _stringsOf(fed?['c'] ?? fed?['l']);

  /// The switches this device last registered or found registered.
  static List<bool> _saidOf(Map<String, dynamic> fed) =>
      _flagsOf(fed['u']) ??
      [fed['o'] as bool? ?? false, fed['j'] as bool? ?? false];

  /// §16.5: the [held] languages without those this device [brought] in and
  /// no longer has, then its [own], the app language first, while fewer than
  /// eight are named.
  static List<String> _languagesWanted(
      List<String> held, List<String> own, List<String> brought) {
    final out = [
      for (final l in held)
        if (own.contains(l) || !brought.contains(l)) l,
    ];
    for (final l in own) {
      if (!out.contains(l) && out.length < Registration.kMaxLanguages) {
        out.add(l);
      }
    }
    return out..sort();
  }

  /// §16.5: this device locked another own device out — its next generation
  /// names its own languages alone; each remaining device adds its own again.
  void registrationAfterLockOut() {
    final p = rolePseudonym;
    final fed = _ownRegistrationRecord();
    if (p == null || fed == null) return;
    final held = desk?.store.registrationLineageOf(p.publicKey)?.current;
    _ownRegistrationSave({
      ...fed,
      'c': {..._broughtOf(fed), ..._stringsOf(fed['l']), ...?held?.languages}
          .toList()
        ..sort(),
    });
  }

  /// The record [fed] gives way to a held registration: what it handed to
  /// the cover stream before registrations were deposited goes out no more.
  void _withdrawFedBefore(ModerationDesk d, Map<String, dynamic> fed) {
    try {
      final o = ModerationObject.parse(base64Decode(fed['f'] as String));
      if (o != null) ModerationCover.of(d.store)?.withdraw(o);
    } catch (_) {/* a damaged record: nothing to take back */}
  }

  /// Deposits the own registration [o] (§16.5 "Feed-in" (1), D-212) and
  /// writes its record. Without a holder it rests and goes out at the next
  /// edge (`ModerationDeposits`). `'deposited'`; `'held'`: this device holds
  /// the same object from the network — another device of this identity
  /// registered it — and sends nothing; `'refused'`: the own holdings refuse
  /// it, tried again at the next event. [brought], [said] and [switched] are
  /// the record's `'c'`, `'u'` and `'s'`.
  String _registrationOut(ModerationDesk d, SystemChannelHub hub,
      ModerationObject o, Registration r, int now, String what,
      {Uint8List? appendix,
      required List<String> brought,
      required List<bool> said,
      List<bool>? switched}) {
    final held = d.own[o.hash] == null && d.store.isHeld(o.hash);
    if (!held && !d.deposit(o, appendix: appendix)) {
      _log.warn('moderation: own registration generation ${r.generation} '
          '($what) refused by the own holdings');
      return 'refused';
    }
    _ownRegistrationSave({
      'g': r.generation,
      'o': r.over18,
      'j': r.juryOptIn,
      'l': r.languages,
      'm': now,
      'f': base64Encode(o.bytes),
      'w': 'd',
      'c': brought,
      'u': said,
      's': ?switched,
    });
    if (!held) _deviceFed(hub, SelectionPeriods.active.periodOf(now));
    _storeLanguages();
    _log.info('moderation: own registration generation ${r.generation} '
        '${held ? 'held from the network already' : 'deposited'} '
        '($what, ${r.languages.join(',')}, '
        'jury ${r.juryOptIn ? 'on' : 'off'})');
    return held ? 'held' : 'deposited';
  }

  /// The own registration of the record [fed], handed to the cover stream
  /// before registrations were deposited (D-212): one still waiting for its
  /// bundle is taken out and deposited, one released without an age is
  /// deposited as well. Whether the record needs no further look; `false`:
  /// the feed-in is not attached yet or the own holdings refuse the object —
  /// looked at again at the next edge.
  bool _depositFedBefore(ModerationDesk d, Map<String, dynamic> fed) {
    ModerationObject? o;
    try {
      o = ModerationObject.parse(base64Decode(fed['f'] as String));
    } catch (_) {
      o = null; // a damaged record: nothing to move
    }
    if (o == null) return true;
    final cover = ModerationCover.of(d.store);
    if (cover == null) return false;
    final waiting = cover.waitingOwn(o);
    if (waiting == null) {
      if (d.depositFedBefore(o)) {
        _log.info('moderation: own registration without an age deposited');
      }
      return true;
    }
    // Held from the network: another device of this identity sent it.
    final held = d.own[o.hash] == null && d.store.isHeld(o.hash);
    if (!held && !d.deposit(o, appendix: waiting.appendix)) return false;
    cover.withdraw(o);
    _log.info('moderation: own registration taken out of the feed-in'
        '${held ? '' : ' and deposited'}');
    return true;
  }

  /// The first generation of [l] (generation 0, or the registration anew
  /// after a lapse) whole with its attestations: the held object itself, or
  /// the one the held renewal carries.
  static ({Uint8List frame, List<DurableAttestation> attestations})?
      _firstGenerationOf(ModerationStore s, RegistrationLineage l) {
    final cur = ModerationObject.frame(
        ModerationKind.registration, l.current.bytes);
    if (l.current.isFirst) {
      return (frame: cur.bytes, attestations: s.attestationsOf(cur.id()));
    }
    final c = s.carriedOf(cur.hash);
    return c == null
        ? null
        : (frame: c.object.bytes, attestations: c.attestations);
  }

  /// The store holds the languages of every own registration of the
  /// device's identities (§16.0 "Holders": a phone holds "its languages").
  void _storeLanguages() {
    final d = _desk;
    if (d == null) return;
    final link = _links[d];
    final all = <String>{};
    for (final s in link?.services ?? [this]) {
      final rec = s._ownRegistrationRecord();
      final l = rec?['l'];
      if (l is List) all.addAll(l.cast<String>());
    }
    d.store.languages = all;
  }

  /// The own registration as candidate registration (its age and the start
  /// of its validity year), or `null` while it has no age.
  CandidateRegistration? _ownCandidateRegistration() {
    final p = rolePseudonym;
    final d = desk;
    return p == null || d == null ? null : d.reporterRegistration(p.publicKey);
  }

  // ── Public Channel Operations ────────────────────────────────────

  Future<List<ChannelIndexEntry>> searchPublicChannels({
    String? query,
    String? language,
    bool? includeAdult,
  }) async {
    // §16.0: opening the search is an edge of the moderation channel.
    _opened();
    // §16.3 (S440 A-7): NSFW entries stay hidden for an identity without the
    // over-18 self-declaration — the identity decides, never the caller.
    // [includeAdult] is still accepted (IPC callers send it) but not read.
    // S444 K6: the search runs over the directory entries this device holds
    // (§16.3); badge and tombstone come from the verdicts, read now.
    final view = _consequences();
    final now = _nowMinute;
    return directory.search(
      query: query,
      language: language,
      adultDeclared: _ctx.identity.isAdult,
      tombstoned: _deletedNow(view),
      badgeOf: view?.badgeOfAt(now),
      hidden: _csamHiddenNow(),
      nsfw: (ch) => view?.nsfw(ch, now) ?? false,
    );
  }

  /// §16.6 stages 2 and 3: the channels the search hides now. Only a channel
  /// this device holds a temp-hide object or quorum proof of is asked — the
  /// procedure state of every other channel is "none".
  bool Function(String channelIdHex) _csamHiddenNow() {
    final d = _desk;
    final csam = csamDesk;
    if (d == null || csam == null) return (_) => false;
    final named = <String>{};
    for (final o in d.store.heldOf(ModerationKind.csam)) {
      final t = csamTypeOf(o.body);
      if (t != CsamObjectType.tempHide && t != CsamObjectType.quorumProof) {
        continue;
      }
      final q = CsamQuorumObject.parse(o.body);
      if (q != null) named.add(bytesToHex(q.channelId));
    }
    if (named.isEmpty) return (_) => false;
    final minute = csamEventMinute(DateTime.now());
    final hidden = {
      for (final ch in named)
        if (csam.stateOf(hexToBytes(ch), minute).hidden) ch,
    };
    return hidden.contains;
  }

  /// The user opened the channel search or the requests tab (§16.0).
  void _opened() {
    final hub = hubOf?.call();
    if (hub == null || desk == null) return;
    hub.channelOpened(kChannelModeration);
  }

  // ── Reports (§16.4 "Reports") ──────────────────────────────────

  /// The held directory entry of [channelIdHex] (the highest counter), or
  /// `null` — a report names a channel of the directory (§16.3).
  DirectoryEntry? _entryOf(String channelIdHex) {
    final d = desk;
    if (d == null) return null;
    DirectoryEntry? best;
    for (final o in d.store.heldOf(ModerationKind.directoryEntry)) {
      final e = DirectoryEntry.parse(o.body);
      if (e == null || e.channelIdHex != channelIdHex) continue;
      if (best == null || e.counter > best.counter) best = e;
    }
    return best;
  }

  /// The minute an own object's age counts from, or `null` (no age yet).
  int? _minuteOf(Uint8List frame) {
    final o = ModerationObject.parse(frame);
    return o == null ? null : desk?.store.attestedMinuteOf(o.hash);
  }

  /// The report hashes (hex) carried in closed cases — held here, or left
  /// after their retention — spent (owner S442 E-26 "Q-10 a").
  Set<String> _spentReports() {
    final d = desk;
    if (d == null) return const {};
    final closed = _closedWithoutResult(d);
    final spent = {
      ...d.store.spentReports,
      for (final (_, f) in d.effectiveVerdicts()) ...f.reports,
    };
    for (final o in d.store.heldOf(ModerationKind.caseFile)) {
      final c = CaseFile.parse(o.body);
      if (c != null && closed.contains(bytesToHex(d.naming.caseId(c)))) {
        spent.addAll(c.reportHashes);
      }
    }
    return spent;
  }

  ChannelReportOutcome _refusalOutcome(ReportRefusal r) => switch (r) {
        ReportRefusal.notRegistered ||
        ReportRefusal.tooYoung =>
          ChannelReportOutcome.notRegistered,
        ReportRefusal.notQualifiedForCsam => ChannelReportOutcome.notQualified,
        ReportRefusal.dailyLimit => ChannelReportOutcome.rateLimited,
        ReportRefusal.bond => ChannelReportOutcome.bondActive,
        ReportRefusal.alreadyCounting => ChannelReportOutcome.alreadyReported,
      };

  /// Files a report of [type] on [channelIdHex] (§16.4 "Reports"): the own
  /// check first ([ownReportRefusal] — the network counts the same way),
  /// then the object signed by the role pseudonym, fed into the cover
  /// stream; a CSAM report carries its consumption object (§16.6).
  ChannelReportOutcome _file({
    required rep.ReportType type,
    required String channelIdHex,
    required ReportCategory category,
    List<String> evidencePostIds = const [],
    String? postId,
    String description = '',
  }) {
    final p = rolePseudonym;
    final d = desk;
    if (p == null || d == null) {
      _log.info('moderation: report not filed — '
          '${p == null ? 'no role pseudonym' : 'no moderation desk'}');
      return ChannelReportOutcome.unavailable;
    }
    if (type == rep.ReportType.channel &&
        !channelReportEvidenceValid(category, evidencePostIds.length)) {
      _log.info('moderation: report not filed — ${evidencePostIds.length} '
          'evidence post(s) named');
      return ChannelReportOutcome.evidenceInvalid;
    }
    final entry = _entryOf(channelIdHex);
    if (entry == null) {
      _log.info('moderation: report not filed — no directory entry of '
          '${channelIdHex.length > 16 ? channelIdHex.substring(0, 16) : channelIdHex} '
          'held here (${d.store.heldOf(ModerationKind.directoryEntry).length} held)');
      return ChannelReportOutcome.notInDirectory;
    }
    final channelId = entry.channelId;
    // §16.4: a named post is one the keepers still hand out (7 days); a
    // ticked post without a reference makes the report invalid, the CSAM
    // attachment takes only posts that have one.
    Uint8List? ref(String id) => evidenceReference?.call(channelIdHex, id);
    final post = postId == null ? null : ref(postId);
    if (postId != null && post == null) {
      _log.info('moderation: report not filed — the reported post has no '
          'evidence reference here');
      return ChannelReportOutcome.evidenceInvalid;
    }
    final evidence = <Uint8List>[for (final id in evidencePostIds) ?ref(id)];
    final without = evidencePostIds.length - evidence.length;
    if (without > 0 && category != ReportCategory.illegalCSAM) {
      _log.info('moderation: report not filed — $without of '
          '${evidencePostIds.length} evidence posts without a reference here');
      return ChannelReportOutcome.evidenceInvalid;
    }
    final own = [
      for (final f in _ownReports.values)
        if (rep.ChannelReport.read(f) case final r?)
          (object: r, minute: _minuteOf(f)),
    ];
    final refusal = ownReportRefusal(
      registration: _ownCandidateRegistration(),
      type: type,
      channelId: channelId,
      category: category,
      post: post,
      ownReports: own,
      ownConsumptions: [
        for (final f in _ownConsumptions.values)
          if (CsamConsumption.read(f) case final c?)
            (object: c, minute: _minuteOf(f)),
      ],
      spent: _spentReports(),
      nowMinute: _nowMinute,
    );
    if (refusal != null) {
      _log.info('moderation: report not filed — ${refusal.name}');
      return _refusalOutcome(refusal);
    }
    final seq = nextReportSequence(
        [for (final o in own) o.object], type, channelId, category);
    final report = type == rep.ReportType.channel
        ? rep.ChannelReport.channel(
            pseudonym: p,
            channelId: channelId,
            category: category,
            evidence: evidence,
            description: category == ReportCategory.illegalCSAM
                ? _clip(description, rep.ReportRules.descriptionAtMost)
                : '',
            sequence: seq)
        : rep.ChannelReport.post(
            pseudonym: p,
            channelId: channelId,
            category: category,
            post: post!,
            sequence: seq);
    if (!d.feedIn(report.object)) {
      _log.info('moderation: report not filed — not taken by the cover stream');
      return ChannelReportOutcome.unavailable;
    }
    final key = bytesToHex(report.hash);
    _ownReports[key] = report.object.bytes;
    _persistOwnReport(key);
    if (category == ReportCategory.illegalCSAM) {
      final c = CsamConsumption.of(p, report);
      if (d.feedIn(c.object)) {
        _ownConsumptions[key] = c.object.bytes;
        _persistOwnReport(key);
      }
    }
    return ChannelReportOutcome.fedIn;
  }

  /// [text] cut to at most [bytes] bytes of UTF-8, on a character boundary.
  static String _clip(String text, int bytes) {
    var t = text;
    while (utf8.encode(t).length > bytes) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  }

  /// §16.4 channel report: 3-10 evidence posts (CSAM: the newest posts,
  /// none ticked), signed by the role pseudonym, fed into the cover stream.
  Future<ChannelReportOutcome> reportChannel(String channelIdHex, int category,
      List<String> evidencePostIds,
      {String? description}) async {
    if (category < 0 || category >= ReportCategory.values.length) {
      return ChannelReportOutcome.evidenceInvalid;
    }
    return _file(
        type: rep.ReportType.channel,
        channelIdHex: channelIdHex,
        category: ReportCategory.values[category],
        evidencePostIds: evidencePostIds,
        description: description ?? '');
  }

  /// §16.4 individual-post report — never CSAM (§16.6).
  Future<ChannelReportOutcome> reportPost(
      String channelIdHex, String postId, int category,
      {String? description}) async {
    if (category < 0 ||
        category >= ReportCategory.values.length ||
        ReportCategory.values[category] == ReportCategory.illegalCSAM) {
      return ChannelReportOutcome.evidenceInvalid;
    }
    return _file(
        type: rep.ReportType.post,
        channelIdHex: channelIdHex,
        category: ReportCategory.values[category],
        postId: postId);
  }

  /// The state of an own report (§16.4 "Feedback to the reporter"): a verdict
  /// in effect whose case carried it → `action`; a closure in effect of a case
  /// carrying it, or a closed case that carried it and has left → `noAction`;
  /// otherwise `running` (fed in, or in a running case).
  String _ownReportState(String reportHex) {
    final d = desk;
    if (d == null) return 'running';
    if (d.effectiveVerdicts().any((x) => x.$2.reports.contains(reportHex))) {
      return 'action';
    }
    if (d.store.isSpent(reportHex)) return 'noAction';
    final closed = _closedWithoutResult(d);
    for (final o in d.store.heldOf(ModerationKind.caseFile)) {
      final c = CaseFile.parse(o.body);
      if (c != null &&
          c.reportHashes.contains(reportHex) &&
          closed.contains(bytesToHex(d.naming.caseId(c)))) {
        return 'noAction';
      }
    }
    return 'running';
  }

  /// The procedures (case ID, hex) a held closure ends, as [caseResult] counts
  /// it: with a checked proof at once, else from the procedural deadline on
  /// ([closureEffective]).
  static Set<String> _closedWithoutResult(ModerationDesk d) {
    final out = <String>{};
    for (final o in d.store.heldOf(ModerationKind.closure)) {
      final c = Closure.parse(o.body);
      if (c == null) continue;
      final age = d.store.countedMinuteOf(o.hash);
      final start = d.store.countedMinuteOf(c.caseId);
      if ((c.proven && d.verdictEffective(o.hash)) ||
          (age != null &&
              start != null &&
              closureEffective(closureAgeMinute: age, caseStartMinute: start))) {
        out.add(bytesToHex(c.caseId));
      }
    }
    return out;
  }

  // ── Votes (§16.4 "Vote via Linkable Ring Signature") ───────────

  /// Casts this identity's vote on the drawn request [juryId] (the case
  /// identifier, hex) in [round]: the ring signature of the role pseudonym
  /// over the case as this device holds it, handed to the cover stream
  /// unbundled (§16.5 (3)). The request keeps the vote.
  JuryVoteOutcome castJuryVote(
      String juryId, int round, JuryVoteResult result) {
    final choice = VoteChoice.values[result.index];
    final key = '$juryId/$round';
    final request = pendingJuryRequests[key];
    if (request == null) return JuryVoteOutcome.unknownRequest;
    if (request.vote != null) return JuryVoteOutcome.alreadyVoted;
    final p = rolePseudonym;
    final d = desk;
    if (p == null || d == null) return JuryVoteOutcome.unavailable;
    // A request of the plausibility jury (§16.6 "Quorum and procedure: the
    // voting mechanics of §16.4") is voted over its plausibility case.
    final ref = d.heldCase(hexToBytes(juryId))?.ref ??
        (request.plausibility
            ? d.heldPlausibilityCase(hexToBytes(juryId))?.ref
            : null);
    if (ref == null) {
      _log.info('moderation: vote on ${juryId.substring(0, 8)} not cast — '
          'the case is not held with an age yet');
      return JuryVoteOutcome.caseNotHeld;
    }
    final JuryVote vote;
    try {
      vote = p.castVote(c: ref, juryRound: round, choice: choice);
    } on ArgumentError catch (e) {
      _log.warn('moderation: vote on ${juryId.substring(0, 8)} not cast: '
          '${e.message}');
      return JuryVoteOutcome.unknownRequest;
    }
    if (!d.feedIn(ModerationObject.frame(ModerationKind.vote, vote.bytes))) {
      return JuryVoteOutcome.unavailable;
    }
    request.vote = result;
    request.votedAt = DateTime.now();
    persistJuryRequest(key);
    _ctx.notifyStateChanged();
    return JuryVoteOutcome.cast;
  }

  /// Moderation block B6 (§16.4 "Pull instead of push"): a locally computed
  /// template of a drawn request ([JurorPull] `onTemplate`) becomes an entry
  /// of [pendingJuryRequests] — what `get_jury_requests`, the state
  /// snapshot and the `jury_request` event already carry to the "Requests"
  /// tab. Only the template of [identityId] (this service's identity) is
  /// taken. Keyed by case and round: a replacement round is a new request.
  void jurorTemplateFormed(JurorTemplate t, String identityId) {
    if (t.identityId != identityId) return;
    final key = '${bytesToHex(t.caseId)}/${t.juryRound}';
    if (pendingJuryRequests.containsKey(key)) return;
    final request = JuryRequest(
      juryId: bytesToHex(t.caseId),
      channelIdHex: bytesToHex(t.channelId),
      reportId: bytesToHex(t.reportId),
      category: t.category,
      evidencePostIds: [for (final e in t.evidence) bytesToHex(e)],
      channelName: t.channelName,
      channelLanguage: t.language,
      channelDescription: t.channelDescription,
      contentRating: t.rating?.name,
      sentAt: DateTime.fromMillisecondsSinceEpoch(
          t.formedMinute * Duration.millisecondsPerMinute,
          isUtc: true),
      epochDay: t.day,
      juryRound: t.juryRound,
      // §16.6 "Content blindness" (S446 P1): no evidence, no rating — the
      // reporters' descriptions.
      plausibility: t.plausibility,
      reporterDescriptions: t.reporterDescriptions,
    );
    pendingJuryRequests[key] = request;
    persistJuryRequest(key);
    onJuryRequestReceived?.call(request);
  }

  /// §16.4 "The case": the placement [caseId] is not drawn for — its open
  /// requests go. One already voted on stays with its vote.
  void jurorCaseWithdrawn(Uint8List caseId) {
    final id = bytesToHex(caseId);
    final gone = [
      for (final e in pendingJuryRequests.entries)
        if (e.value.juryId == id && e.value.vote == null) e.key,
    ];
    if (gone.isEmpty) return;
    for (final k in gone) {
      pendingJuryRequests.remove(k);
      persistJuryRequest(k); // no longer pending: deletes the row
    }
    _ctx.notifyStateChanged();
  }

  /// The user opened the requests tab: an edge of the moderation channel
  /// (§16.0), then the requests.
  List<JuryRequest> openJuryRequests() {
    _opened();
    return pendingJuryRequestsList;
  }

  // ── Operator: objection, resolution (§16.4) ────────────────────

  /// Whether this identity's pseudonym is owner or admin of [e].
  bool _operates(DirectoryEntry e) {
    final p = rolePseudonym;
    if (p == null) return false;
    final me = bytesToHex(p.publicKey);
    return bytesToHex(e.owner) == me ||
        e.admins.any((a) => bytesToHex(a) == me);
  }

  /// The first tombstone verdict of [channelIdHex] and the end of its
  /// objection period (§16.4 "The objection"), or `null`.
  ({ActionVerdict verdict, int until})? _objectable(String channelIdHex) {
    final view = _consequences();
    if (view == null) return null;
    final vs = verdictsOf(view.verdicts, channelIdHex,
        JuryConsequence.deleteChannel, _nowMinute);
    if (vs.isEmpty) return null;
    final first = vs.first;
    return (
      verdict: first,
      until: first.ageMinute + view.periods.objectionPeriodMinutes
    );
  }

  /// Files the operator's objection against the first tombstone verdict of
  /// [channelIdHex] (§16.4 "The objection"): signed under the publisher
  /// pseudonym of the owner or an admin the directory entry names,
  /// deposited like a verdict (§16.5 "Feed-in").
  ObjectionOutcome fileObjection(String channelIdHex) {
    final p = rolePseudonym;
    final d = desk;
    if (p == null || d == null) return ObjectionOutcome.unavailable;
    final entry = _entryOf(channelIdHex);
    if (entry == null || !_operates(entry)) return ObjectionOutcome.notOperator;
    final target = _objectable(channelIdHex);
    if (target == null || _nowMinute >= target.until) {
      return ObjectionOutcome.nothingToObject;
    }
    final o = Objection.against(
        channelId: entry.channelId,
        verdictHash: target.verdict.verdictHash,
        signerPk: p.publicKey,
        sign: p.sign);
    if (d.store.isHeld(o.object.hash)) return ObjectionOutcome.alreadyFiled;
    if (!d.deposit(o.object)) return ObjectionOutcome.unavailable;
    _log.info('moderation: objection filed for channel '
        '${channelIdHex.substring(0, 16)}');
    return ObjectionOutcome.filed;
  }

  /// Who settles on [channelIdHex] (§16.4 "Reports": "The owner settles it
  /// with a resolution object signed with the channel key, an admin with
  /// one signed under the publisher registration of an admin the directory
  /// entry names"): the channel key when this identity holds it (the
  /// owner), else the publisher pseudonym of an admin [entry] names; `null`
  /// for anyone else.
  ({Uint8List pk, Uint8List Function(Uint8List) sign})? _settler(
      String channelIdHex, DirectoryEntry entry) {
    final key = directory.keyOf(channelIdHex);
    if (key != null) return (pk: key.publicKey, sign: key.sign);
    final p = rolePseudonym;
    if (p == null || !_operates(entry)) return null;
    return (pk: p.publicKey, sign: p.sign);
  }

  /// The individual-post reports of [channelIdHex] this device holds that
  /// no valid resolution object settles yet (§16.4 "Reports") — what owner
  /// and admins may settle; empty for anyone else. `postId`: the message
  /// the report names, when this device took that post from a keeper
  /// (`SharedKeyState.postRefs`).
  List<Map<String, dynamic>> _openPostReports(
      String channelIdHex, DirectoryEntry? entry) {
    final d = desk;
    if (d == null || entry == null || _settler(channelIdHex, entry) == null) {
      return const [];
    }
    final s = d.store;
    final frames = <String, Uint8List>{};
    final open = <rep.ChannelReport>[];
    for (final o in s.heldOf(ModerationKind.report)) {
      final r = rep.ChannelReport.read(o.bytes);
      if (r == null ||
          r.type != rep.ReportType.post ||
          bytesToHex(r.channelId) != channelIdHex) {
        continue;
      }
      frames[bytesToHex(r.hash)] = o.bytes;
      open.add(r);
    }
    if (open.isEmpty) return const [];
    final settled = resolvedBy(
        resolutions: [
          for (final o in s.heldOf(ModerationKind.resolution))
            ?Resolution.parse(o.body),
        ],
        reportOf: (h) => frames[bytesToHex(h)],
        entries: [
          for (final o in s.heldOf(ModerationKind.directoryEntry))
            ?DirectoryEntry.parse(o.body),
        ]);
    final messageOf = <String, String>{
      for (final e
          in (sharedKeyOf?.call(channelIdHex)?.postRefs ?? const {}).entries)
        e.value: e.key,
    };
    return [
      for (final r in open)
        if (!settled(r.hash))
          {
            'reportId': bytesToHex(r.hash).substring(0, 16),
            'category': _categoryToString(r.category),
            if (r.post != null) 'postId': ?messageOf[bytesToHex(r.post!)],
          },
    ];
  }

  /// Settles the individual-post report [reportId] (hex of its SHA-256, or
  /// a prefix of it) on [channelIdHex] with a resolution object (§16.4
  /// "Reports"): signed by [_settler] — the channel key of the owner, the
  /// publisher pseudonym of an admin —, deposited.
  Future<bool> dismissPostReport(String channelIdHex, String reportId) async {
    final d = desk;
    if (d == null) return false;
    final entry = _entryOf(channelIdHex);
    if (entry == null) return false;
    final signer = _settler(channelIdHex, entry);
    if (signer == null) return false;
    rep.ChannelReport? target;
    for (final o in d.store.heldOf(ModerationKind.report)) {
      final r = rep.ChannelReport.read(o.bytes);
      if (r == null ||
          r.type != rep.ReportType.post ||
          bytesToHex(r.channelId) != channelIdHex ||
          !bytesToHex(r.hash).startsWith(reportId.toLowerCase())) {
        continue;
      }
      target = r;
      break;
    }
    if (target == null) return false;
    final res = Resolution.settle(
        channelId: entry.channelId,
        reportHash: target.hash,
        signerPk: signer.pk,
        sign: signer.sign);
    if (d.store.isHeld(res.object.hash)) return true;
    final ok = d.deposit(res.object);
    if (ok) _log.info('moderation: post report settled');
    return ok;
  }

  // ── Consequences (§16.4) ───────────────────────────────────────

  /// The consequences of the verdicts this device holds — on a phone only
  /// those it checked against their case (D-148, `verdictEffective`). Read
  /// at every asking event, never stored (B13 F-2); the verdicts and the
  /// objections as the procedure reads them ([ModerationDesk.actionVerdicts]).
  ConsequenceView? _consequences() {
    final d = desk;
    if (d == null) return null;
    final s = d.store;
    final verdicts = d.actionVerdicts();
    // Without a verdict in effect nothing follows: no entry is read.
    if (verdicts.isEmpty) return ConsequenceView(verdicts: const []);
    final held = [
      for (final o in s.heldOf(ModerationKind.directoryEntry))
        if (DirectoryEntry.parse(o.body) case final e?) (o, e),
    ];
    final entries = [for (final (_, e) in held) e];
    final periods = ConsequencePeriods.active;
    return ConsequenceView(
        verdicts: verdicts,
        objections: {
          for (final ch in {for (final v in verdicts) v.channelIdHex})
            ch: d.objectionsOf(ch, verdicts, entries, periods),
        },
        entries: d.entryVersions(verdicts, held),
        periods: periods);
  }

  /// The channels deleted now by the jury's verdicts this device holds
  /// (§16.4 "Verdict") — never by a tombstone object alone: "No tombstone
  /// is applied without this proof". The one place every consequence of a
  /// tombstone asks; [view]: [_consequences], if the caller has it already.
  bool Function(String channelIdHex) _deletedNow([ConsequenceView? view]) {
    if (_desk == null) return (_) => false;
    return (view ?? _consequences())?.tombstonedAt(_nowMinute) ??
        (_) => false;
  }

  /// Whether [channelIdHex] is deleted now (§16.4 "Verdict": a tombstone
  /// ends collecting). Read at every asking event, never stored.
  bool tombstonedNow(String channelIdHex) => _deletedNow()(channelIdHex);

  Map<String, dynamic> getChannelModerationInfo(String channelIdHex) {
    final channel = _ctx.channels[channelIdHex];
    _liftExpiredPreD146CsamHide(channel);
    final csam = csamDesk?.stateOf(hexToBytes(channelIdHex),
        csamEventMinute(DateTime.now()));
    final view = _desk == null ? null : _consequences();
    final now = _nowMinute;
    final badge = view?.badgeOfAt(now)(channelIdHex);
    // The verdicts decide wherever a desk reads them: nothing sets the flag of
    // the channel record any more, and one an older profile carries must not
    // hide a timely objection.
    final tombstoned = view == null
        ? channel?.tombstoned ?? false
        : _deletedNow(view)(channelIdHex);
    final ownReports = <Map<String, dynamic>>[];
    for (final e in _ownReports.entries) {
      final r = rep.ChannelReport.read(e.value);
      if (r == null || bytesToHex(r.channelId) != channelIdHex) continue;
      ownReports.add({
        'reportId': e.key.substring(0, 16),
        'category': _categoryToString(r.category),
        'type': r.type.name,
        'state': _ownReportState(e.key),
      });
    }
    final entry = _desk == null ? null : _entryOf(channelIdHex);
    final objectable = entry != null && _operates(entry)
        ? _objectable(channelIdHex)
        : null;
    final ages = RegistrationAges.active;
    final postReports = _openPostReports(channelIdHex, entry);
    final csamJson = csam?.toJson();
    final pendingStage =
        csam == null ? null : _pendingOwnAppealStage(channelIdHex, csam);
    if (csamJson != null && pendingStage != null) {
      csamJson['appealFiled'] = true;
      csamJson['appeals'] = [
        ...(csamJson['appeals'] as List),
        {'stage': pendingStage, 'verdict': PlausibilityVerdict.running.name},
      ];
    }
    return {
      'channelId': channelIdHex,
      'isPublic': channel?.isPublic ?? false,
      'isAdultContent': (channel?.isAdult ?? false) ||
          (view?.nsfw(channelIdHex, now) ?? false),
      'badBadgeLevel':
          _badgeLevelToString(badge ?? channel?.badBadgeLevel ?? 0),
      if (channel?.badBadgeSince != null) 'badBadgeSince': channel!.badBadgeSince!.millisecondsSinceEpoch,
      if (channel?.correctionSubmitted == true) 'correctionSubmitted': channel!.correctionSubmitted,
      'inDirectory': entry != null,
      'ownReports': ownReports,
      if (postReports.isNotEmpty) 'postReports': postReports,
      // §16.4 "Reports", D-151 (3): the posts a report from this device can
      // name — what the report dialog offers (S472 H6).
      if (sharedKeyOf?.call(channelIdHex) case final s?)
        'evidencePostIds': [...s.postRefs.keys],
      if (objectable != null && now < objectable.until)
        'objectionUntil': attestedStart(objectable.until,
                inMinutes: ages.ageInMinutes)
            .millisecondsSinceEpoch,
      'isTempHidden': (channel?.isCsamHidden ?? false) || (csam?.hidden ?? false),
      if (channel?.csamHiddenSince != null) 'tempHiddenSince': channel!.csamHiddenSince!.millisecondsSinceEpoch,
      'csam': ?csamJson,
      'tombstoned': tombstoned,
    };
  }

  /// The stage of an appeal of this identity for [channelIdHex] that this
  /// device holds without an age yet (§16.0: two attestations), against the
  /// object the running stage counts from; `null` when there is none or an
  /// appeal of that stage counts already. The checks are those of
  /// `evaluateCsamProcedure` except the age; the stage, the windows and the
  /// stay keep reading aged appeals only.
  int? _pendingOwnAppealStage(String channelIdHex, CsamState csam) {
    final d = _desk;
    final p = rolePseudonym;
    final target = csam.quorumProof ?? csam.tempHide;
    if (d == null || p == null || target == null || !csam.appealable) {
      return null;
    }
    if (csam.appeals.any((a) => a.appeal.stage == target.stage)) return null;
    final entry = _entryOf(channelIdHex);
    if (entry == null || !_operates(entry)) return null;
    final me = bytesToHex(p.publicKey);
    final set = bytesToHex(target.reportSet);
    for (final o in d.store.heldOf(ModerationKind.csam)) {
      if (csamTypeOf(o.body) != CsamObjectType.appeal) continue;
      if (d.store.attestedMinuteOf(o.hash) != null) continue;
      final a = CsamAppeal.parse(o.body);
      if (a == null ||
          a.stage != target.stage ||
          bytesToHex(a.channelId) != channelIdHex ||
          bytesToHex(a.reportSet) != set ||
          bytesToHex(a.signer) != me ||
          !a.verify()) {
        continue;
      }
      return a.stage;
    }
    return null;
  }

  /// S444 F-17 (owner E-7 a; BUGFIX_CURRENT S443): the stage-2 hiding a
  /// profile carries from before D-146 was lifted by the moderation timer
  /// that fell with B12; it is now lifted at the next event that reads it,
  /// once its temp-hide window has ended (§16.6, no timer). Stage 3 of that
  /// era has its own end ([_liftExpiredPreD146CsamStage3]).
  void _liftExpiredPreD146CsamHide(ChannelInfo? channel) {
    if (channel == null) return;
    if (channel.csamStage3Active) {
      _liftExpiredPreD146CsamStage3(channel);
      return;
    }
    if (!channel.isCsamHidden) return;
    final since = channel.csamHiddenSince;
    if (since == null || !legacyCsamHideExpired(since, DateTime.now())) return;
    channel.isCsamHidden = false;
    channel.csamHiddenSince = null;
    _ctx.saveChannels();
    _log.info(csamEventLine('pre-d146-hide-lifted',
        hexToBytes(channel.channelIdHex),
        {'since': since.millisecondsSinceEpoch}));
  }

  /// S444 F-8 (B9 question 8, owner E-18): stage 3 a profile carries from
  /// before D-146 has no quorum proof, and "no tombstone is applied without
  /// this proof" (§16.6) — the timer that would have tombstoned it fell
  /// with B12, and nothing may do so now. Its hiding is lifted at the next
  /// event that reads it, once the latest end of a §16.6 stage 3 has passed
  /// ([preD146CsamStage3Expired], as F-17 for stage 2, no timer). A channel
  /// already tombstoned is not touched here.
  void _liftExpiredPreD146CsamStage3(ChannelInfo channel) {
    if (channel.tombstoned) return;
    final since = channel.csamHiddenSince;
    if (since == null || !preD146CsamStage3Expired(since, DateTime.now())) {
      return;
    }
    final windowEnd = channel.csamObjectionWindowEnd;
    channel.isCsamHidden = false;
    channel.csamHiddenSince = null;
    channel.csamStage3Active = false;
    channel.csamObjectionWindowEnd = null;
    channel.csamObjectionJuryId = null;
    _ctx.saveChannels();
    _log.info(csamEventLine('pre-d146-stage3-lifted',
        hexToBytes(channel.channelIdHex), {
      'since': since.millisecondsSinceEpoch,
      if (windowEnd != null) 'windowEnd': windowEnd.millisecondsSinceEpoch,
      'reason': 'no-quorum-proof',
    }));
  }

  String _categoryToString(ReportCategory cat) {
    switch (cat) {
      case ReportCategory.notSafeForWork: return 'not_safe_for_work';
      case ReportCategory.falseContent: return 'false_content';
      case ReportCategory.illegalDrugs: return 'illegal_drugs';
      case ReportCategory.illegalWeapons: return 'illegal_weapons';
      case ReportCategory.illegalCSAM: return 'illegal_csam';
      case ReportCategory.illegalOther: return 'illegal_other';
    }
  }

  String _badgeLevelToString(int level) {
    switch (level) {
      case 1: return 'questionable';
      case 2: return 'repeatedly_misleading';
      case 3: return 'permanent';
      default: return 'none';
    }
  }

  Future<bool> submitBadgeCorrection(String channelIdHex, {String? newName, String? newDescription}) async {
    final channel = _ctx.channels[channelIdHex];
    if (channel == null) return false;
    if (channel.ownerNodeIdHex != _ctx.identity.userIdHex) return false;
    if (channel.badBadgeLevel <= 0 || channel.badBadgeLevel >= 3) return false; // no correction for permanent

    if (newName != null && newName.isNotEmpty) channel.name = newName;
    if (newDescription != null) channel.description = newDescription;
    channel.correctionSubmitted = true;
    _ctx.saveChannels();
    _ctx.mirrorChannelToOwnDevices(channel);

    // Update index
    if (channel.isPublic) {
      _ctx.channelIndex.upsert(ChannelIndexEntry(
        channelIdHex: channelIdHex,
        name: channel.name,
        language: channel.language,
        category: channel.category,
        isAdult: channel.isAdult,
        description: channel.description,
        subscriberCount: channel.members.length,
        badBadgeLevel: channel.badBadgeLevel,
        badBadgeSince: channel.badBadgeSince,
        correctionSubmitted: true,
        ownerNodeIdHex: channel.ownerNodeIdHex,
        createdAt: channel.createdAt,
      ));
      // S366: `upsert` writes its ONE row itself.
    }

    _log.info('Badge correction submitted for channel "${channel.name}"');
    return true;
  }

  // ── CSAM (§16.6) ───────────────────────────────────────────────

  /// The CSAM desk over the held objects of [d] (S444 B9): its inputs are
  /// the holdings; an own appeal is signed under the operator's publisher
  /// pseudonym and deposited.
  CsamProcedureDesk _buildCsamDesk(ModerationDesk d) {
    final s = d.store;
    return HeldCsamDesk(
      held: () => [
        for (final o in s.heldOf(ModerationKind.csam))
          if (s.attestedMinuteOf(o.hash) case final m?) Aged(o, m),
      ],
      votesOf: (Uint8List caseId) => [
        for (final o in s.heldOf(ModerationKind.vote))
          if (JuryVote.parse(o.body) case final v?
              when bytesToHex(v.caseId) == bytesToHex(caseId))
            if (s.attestedMinuteOf(o.hash) case final m?) HeldVote(v, m),
      ],
      reading: d.csamReading,
      authorized: (Uint8List channelId, Uint8List signer) {
        if (bytesToHex(directoryChannelIdOf(signer)) == bytesToHex(channelId)) {
          return true;
        }
        final e = _entryOf(bytesToHex(channelId));
        final k = bytesToHex(signer);
        return e != null &&
            (bytesToHex(e.owner) == k || e.admins.any((a) => bytesToHex(a) == k));
      },
      signerOf: (Uint8List channelId) {
        final p = rolePseudonym;
        final e = _entryOf(bytesToHex(channelId));
        if (p == null || e == null || !_operates(e)) return null;
        return (publicKey: p.publicKey, sign: p.sign);
      },
      deposit: (ModerationObject o) => d.deposit(o),
      log: _log.info,
      isChecked: s.isChecked,
      seen: s.quorumSeen,
      markSeen: s.markQuorumSeen,
      languageOf: d.channelLanguage,
    );
  }

  /// Files the operator's §16.6 appeal against the CSAM hiding of the
  /// channel (S444 B9). `true` when an appeal of the current stage is filed
  /// now or was filed before; the verdict of the plausibility jury it
  /// convenes shows later in [getChannelModerationInfo] (`csam.appeals`).
  /// Who may appeal (channel key, owner, admin of the directory entry) the
  /// desk decides, not the 3.x owner field.
  Future<bool> contestCsamHide(String channelIdHex) async {
    _liftExpiredPreD146CsamHide(_ctx.channels[channelIdHex]);
    final desk = csamDesk;
    if (desk == null) {
      _log.info('CSAM appeal for channel ${channelIdHex.length > 16 ? channelIdHex.substring(0, 16) : channelIdHex} '
          'not filed — the moderation channel is not attached');
      return false;
    }
    final outcome = desk.fileAppeal(
        hexToBytes(channelIdHex), csamEventMinute(DateTime.now()));
    return outcome == CsamAppealOutcome.filed ||
        outcome == CsamAppealOutcome.alreadyFiled;
  }

  // ── Storage (S366, §21.4.1) ────────────────────────────────────────
  //
  // ONE row per entry in the identity's encrypted store. S444 K5: the four
  // 3.x areas (`moderation`, `moderation_posts`, `moderation_csam` and the
  // 3.x rows of `moderation_jury`) held JSON reports kept on the device and
  // the 3.x cooldowns; a report is now an object of the moderation channel,
  // and its count is the ledger's (`channel_report_ledger.dart`). Left are
  // the own reports (to follow them and to count the own rate) and the
  // drawn requests with the own vote.
  static const String areaOwnReports = 'moderation_reports';
  static const String areaJury = 'moderation_jury';

  /// Writes ONE own report (with its consumption object) — or deletes it.
  void _persistOwnReport(String key) {
    try {
      final r = _ownReports[key];
      if (r == null) {
        _ctx.store.removeEntry(areaOwnReports, key);
        return;
      }
      final c = _ownConsumptions[key];
      _ctx.store.putEntry(areaOwnReports, key, {
        'r': base64Encode(r),
        if (c != null) 'c': base64Encode(c),
      });
    } catch (e) {
      _log.warn('Failed to persist own report: $e');
    }
  }

  /// Writes ONE drawn request — or deletes it.
  void persistJuryRequest(String key) {
    try {
      final r = pendingJuryRequests[key];
      if (r == null) {
        _ctx.store.removeEntry(areaJury, key);
        return;
      }
      _ctx.store.putEntry(areaJury, key, r.toJson());
    } catch (e) {
      _log.warn('Failed to persist jury request: $e');
    }
  }

  void loadModeration() {
    try {
      final store = _ctx.store;
      for (final e in store.loadArea(areaOwnReports).entries) {
        final r = e.value['r'], c = e.value['c'];
        if (r is String) _ownReports[e.key] = base64Decode(r);
        if (c is String) _ownConsumptions[e.key] = base64Decode(c);
      }
      for (final e in store.loadArea(areaJury).entries) {
        try {
          pendingJuryRequests[e.key] = JuryRequest.fromJson(e.value);
        } catch (err) {
          _log.warn('Skipping corrupt jury request: $err');
        }
      }
      _log.info('Loaded ${_ownReports.length} own reports, '
          '${pendingJuryRequests.length} jury requests');
    } catch (e) {
      _log.warn('Failed to load moderation state: $e');
    }
  }

  // ── THE CHANNEL INDEX GOSSIP IS GONE (2026-08-31, CUT) ─────────────
  //
  // `startChannelIndexGossip` sent the complete channel index every 5
  // minutes to three arbitrary peers of the Kademlia routing table — the
  // measured carrier of 3.17 GB/day of system-channel traffic with useful
  // share zero (S357). v4_2 §16.3 makes the directory a durable object per
  // channel of the moderation channel (§16.0); the receive side fell in
  // S398 P1.

  // ── Channel Join Request (owner side) ─────────────────────────

  /// Handle incoming join request for a public channel we own.
  ///
  /// V3-direct: [payload] is the already-decrypted+authenticated
  /// `ChannelJoinRequest` proto bytes (V3 inner User-Sig + outer
  /// Device-Sig + KEM-decap chain verified upstream). [senderUserId] is
  /// the requesting peer's user-id (`frame.senderUserId`).
  void handleChannelJoinRequest(Uint8List payload, Uint8List senderUserId) {
    try {
      final joinReq = proto.ChannelJoinRequest.fromBuffer(payload);
      final channelIdHex = bytesToHex(Uint8List.fromList(joinReq.channelId));
      final channel = _ctx.channels[channelIdHex];
      if (channel == null || !channel.isPublic) {
        _log.debug('Join request for unknown/private channel $channelIdHex');
        return;
      }

      // Only owner processes join requests
      if (channel.ownerNodeIdHex != _ctx.identity.userIdHex) return;

      final requesterNodeIdHex = bytesToHex(senderUserId);

      // Already a member?
      if (channel.members.containsKey(requesterNodeIdHex)) {
        _log.debug('$requesterNodeIdHex already member of channel $channelIdHex');
        return;
      }

      // Add as subscriber
      channel.members[requesterNodeIdHex] = ChannelMemberInfo(
        nodeIdHex: requesterNodeIdHex,
        displayName: joinReq.displayName,
        role: 'subscriber',
        ed25519Pk: Uint8List.fromList(joinReq.ed25519Pk),
        x25519Pk: Uint8List.fromList(joinReq.x25519Pk),
        mlKemPk: Uint8List.fromList(joinReq.mlKemPk),
      );
      _ctx.saveChannels();

      // Send CHANNEL_INVITE back with full member list
      sendChannelInviteToMember(channel, requesterNodeIdHex);

      // Update index subscriber count
      if (channel.isPublic) {
        _ctx.publishChannelToIndex(channelIdHex);
      }

      _log.debug('Auto-accepted join request — '
          'displayName="${joinReq.displayName}"');
      _log.info('Auto-accepted join request for channel "${channel.name}"');
      _ctx.notifyStateChanged();
    } catch (e) {
      _log.debug('Channel join request error: $e');
    }
  }

  /// Send a CHANNEL_INVITE to a specific member (used for join request responses).
  Future<void> sendChannelInviteToMember(ChannelInfo channel, String memberNodeIdHex) async {
    final memberInfo = channel.members[memberNodeIdHex];
    if (memberInfo == null) return;

    // Build invite protobuf
    final invite = proto.ChannelInvite()
      ..channelId = hexToBytes(channel.channelIdHex)
      ..channelName = channel.name
      ..role = memberInfo.role
      ..isPublic = channel.isPublic
      ..isAdult = channel.isAdult
      ..language = channel.language;
    if (channel.description != null) invite.channelDescription = channel.description!;

    // Include full member list
    for (final m in channel.members.values) {
      final gm = proto.GroupMember()
        ..nodeId = hexToBytes(m.nodeIdHex)
        ..displayName = m.displayName
        ..role = m.role;
      if (m.ed25519Pk != null) gm.ed25519PublicKey = m.ed25519Pk!;
      if (m.x25519Pk != null) gm.x25519PublicKey = m.x25519Pk!;
      if (m.mlKemPk != null) gm.mlKemPublicKey = m.mlKemPk!;
      invite.members.add(gm);
    }

    // Inline _resolveMemberKeys: prefer contact keys, fallback to member keys.
    Uint8List? x25519Pk;
    Uint8List? mlKemPk;
    final contact = _ctx.contacts[memberNodeIdHex];
    if (contact != null && contact.x25519Pk != null && contact.mlKemPk != null) {
      x25519Pk = contact.x25519Pk!;
      mlKemPk = contact.mlKemPk!;
    } else if (memberInfo.x25519Pk != null && memberInfo.x25519Pk!.isNotEmpty &&
               memberInfo.mlKemPk != null && memberInfo.mlKemPk!.isNotEmpty) {
      x25519Pk = memberInfo.x25519Pk;
      mlKemPk = memberInfo.mlKemPk;
    }
    if (x25519Pk == null || mlKemPk == null) return;

    // V3: sendToUser handles KEM/Sig + per-device fan-out.
    await _ctx.sendToUser(
      recipientUserId: hexToBytes(memberNodeIdHex),
      messageType: proto.MessageType.MT_CHANNEL_INVITE,
      payload: Uint8List.fromList(invite.writeToBuffer()),
      groupId: hexToBytes(channel.channelIdHex),
    );
  }

  Future<bool> joinPublicChannel(String channelIdHex) async {
    // §16.4 "Verdict": a tombstone ends collecting and creates no new
    // subscription.
    if (tombstonedNow(channelIdHex)) {
      _log.info('Public channel not joined — tombstoned (§16.4)');
      return false;
    }
    // S444 K6: a public channel is joined by its held directory entry
    // (§16.3). The entry names publisher pseudonyms, no identity: a reader
    // takes the reading material and collects through its own fixed
    // neighbour (§16.2.5 step 4, package K8); it sends no join request and
    // is known to no one in the channel.
    final entry = directory.entryOf(channelIdHex);
    if (entry == null) {
      _log.info('Public channel not joined — no held directory entry');
      return false;
    }

    // Create local channel + conversation
    if (!_ctx.channels.containsKey(channelIdHex)) {
      final channel = ChannelInfo(
        channelIdHex: channelIdHex,
        name: entry.name,
        description: entry.description.isEmpty ? null : entry.description,
        ownerNodeIdHex: '',
        isPublic: true,
        isAdult: entry.nsfw,
        language: entry.language,
      );
      channel.members[_ctx.identity.userIdHex] = ChannelMemberInfo(
        nodeIdHex: _ctx.identity.userIdHex,
        displayName: _ctx.displayName,
        role: 'subscriber',
        ed25519Pk: _ctx.identity.ed25519PublicKey,
        x25519Pk: _ctx.identity.x25519PublicKey,
        mlKemPk: _ctx.identity.mlKemPublicKey,
      );
      final add = channelAdd;
      if (add != null) {
        add(channel);
      } else {
        _ctx.channels[channelIdHex] = channel;
      }
      _ctx.saveChannels();
      _ctx.mirrorChannelToOwnDevices(channel);

      _ctx.conversations[channelIdHex] = Conversation(
        id: channelIdHex,
        displayName: entry.name,
        isChannel: true,
      );
      _ctx.saveConversations();
      _ctx.notifyStateChanged();
    }

    // S446 K8b: the reading material of the entry goes into the reader's
    // shared-key state, and the reader collects (joining is an edge of its
    // collection, as opening the channel is). A member — owner, admin, or a
    // subscriber served by 1:1 deliveries — keeps its own keys.
    final reads = readFrom?.call(channelIdHex, entry) ?? false;
    _log.info('Joined public channel ${channelIdHex.substring(0, 16)} from '
        'its directory entry (counter ${entry.counter}'
        '${reads ? ', reads from its reading material' : ''})');
    return true;
  }

  // ── THE 3.x PUSH JURY IS GONE (S443, moderation block B12) ──────────
  //
  // A periodic moderation timer, the jury trigger, the CSAM stages counted
  // against the member list and a named Ed25519 + ML-DSA vote sent as
  // `MT_CHANNEL_JURY_VOTE` / `MT_CHANNEL_MOD_DECISION` fell with v4_2 §16.4
  // after D-146 (S442 E-30): "Pull instead of push. No one addresses the
  // drawn candidates"; the vote is a ring-signed object
  // (`mycelium/berichte/S440-PRUEFUNG-JURY-CODE.md` A-1 … A-14). The blocks
  // in `lib/core/moderation/` replace it; this service files the own
  // objects over the desk.

  // ── Dispatch Handlers ─────────────────────────────────────────
  //
  // S443 B12: the handlers of MT_CHANNEL_BAD_BADGE_REPORT (65, empty),
  // MT_CHANNEL_JURY_VOTE (66), MT_CHANNEL_MOD_DECISION (67) and
  // MT_CHANNEL_SUBSCRIBE_PROBE (68, empty) fell with the push jury; the four
  // numbers are reserved in `proto/transport.proto`. A frame of one of them
  // from 4.2.8/4.2.9 is discarded as an unknown type
  // (`handleApplicationFrame`, S398 R-1) — no handler, no answer.

  /// V3-direct handler for MT_CHANNEL_JOIN_REQUEST (Wave 2B.3, §10.2).
  /// Owner-bound AppFrame; payload is the `ChannelJoinRequest` proto
  /// already decrypted+authenticated by the V3 receive pipeline.
  void handleChannelJoinRequestEvent(HarvestEvent event) {
    handleChannelJoinRequest(
      Uint8List.fromList(event.payload),
      Uint8List.fromList(event.senderUserId),
    );
  }

  /// MT_CHANNEL_REPORT (Wave 2B.3, §10.2): no 4.2 device sends one — a
  /// report is an object of the moderation channel, never a message
  /// (§16.0, §16.4 "Reports"; S444 K5). A frame of a 4.2.8/4.2.9 device is
  /// discarded here; until S444 it was kept as a 3.x report of a contact.
  void handleChannelReport(HarvestEvent event) {
    _log.debug('MT_CHANNEL_REPORT discarded — reports are objects of the '
        'moderation channel (§16.4)');
  }

  // ── Dispose ───────────────────────────────────────────────────

  /// Leaves the desk link (another identity may run on).
  void dispose() {
    final d = _desk;
    if (d != null) _links[d]?.services.remove(this);
  }
}
