// §16.4 "The jury sees exactly: … the evidence posts of the case", §16.6
// "Content blindness" (S446 K8c) — what a juror's device collects of a
// public channel it does not read.
//
// The evidence-post reference: a report names a post by the SHA-256 of its
// sealed entry (32 B). Its first 16 bytes are the entry hash a keeper lists
// (`0x64`, `chain.entryHash`), so the juror fetches (`0x65`) exactly the
// evidence and nothing else. The reporter's device knows the reference of
// every post it took and of every own post it placed
// (`SharedKeyState.postRefs`, `_skTake`, `_skOwnRef`).
//
// The juror is no subscriber: it takes the reading material of the
// channel's directory entry — the held one with the highest counter, and
// the one the case carries when it names another generation — into a
// generation held in memory only, collects the evidence once when the user
// opens the request (an event, never a clock, §5.4), checks every post as a
// reader does (`_skPublicPostHolds`: author key, certificate under the
// generation public key, the channel as sender), and shows it. Nothing is
// joined, no conversation is formed, no channel is listed, nothing is
// stored as a message; the shared-key state of the channel is not touched.
// The image of an evidence post (D-151 (4), S447 V-5: "the post as posted")
// is the inline object the post names (below 256 KB): fetched each time the
// request opens, held in memory, handed out with the post and dropped —
// never a file, never the media store, never a disk cache.
//
// The posting frequency of the plausibility jury (§16.6) comes from the
// keepers' hash lists alone: per UTC day of the last 7 one question, every
// listed post entry counted, nothing fetched — no entry, so no reported
// content, reaches the device. Asking a day needs the collect key only,
// derived from `A_g` of the entry; no day or step key is used.

part of 'cleona_service.dart';

/// Days the posting frequency covers (§16.6 "posting frequency"; S446 K8c
/// reading: the last 7 UTC days, today included — the days a keeper holds).
const int kPostingFrequencyDays = 7;

/// §16.4 "Reports", D-151 (3)/(4): the kinds whose entry IS a post of a
/// public channel — what a report names and a juror reads as it was posted.
/// An edit, a deletion, reaction totals and a poll are posts of their own
/// (§16.2.5) that concern another post or are no evidence; their entries
/// carry no evidence-post reference.
const Set<proto.MessageType> kEvidencePostKinds = {
  proto.MessageType.MT_CHANNEL_POST,
  proto.MessageType.MT_MEDIA_INLINE,
};

extension CleonaServiceSharedKeyEvidence on CleonaService {
  /// A probe's stand-in for a drawn request (the juror pull of §16.4 forms
  /// it from a held case, `jurorTemplateFormed`).
  @visibleForTesting
  void debugJuryRequestAdd(JuryRequest r) =>
      _moderation.pendingJuryRequests['${r.juryId}/${r.juryRound}'] = r;

  /// §16.2.5 step 5 in a public channel: the post carries its author key
  /// and that key's certificate under the generation public key of [g], the
  /// signature over domain, head and frame is the author key's, and the
  /// frame names the channel [gid] as its sender and group (§16.3
  /// "Posting").
  bool _skPublicPostHolds(SharedGeneration g, String gid, centry.EntryHead head,
      proto.SharedKeyPost post, proto.ApplicationFrame frame) {
    final apk = Uint8List.fromList(post.authorPk);
    final signed = Uint8List.fromList(
        [..._kSkPostDomain, ...head.toBytes(), ...post.frame]);
    return chain.certificateHolds(g.generationPk, g.number, g.id, apk,
            Uint8List.fromList(post.certificate)) &&
        chain.verifies(signed, Uint8List.fromList(post.signature), apk) &&
        bytesToHex(Uint8List.fromList(frame.senderUserId)) == gid &&
        bytesToHex(Uint8List.fromList(frame.groupId)) == gid;
  }

  /// The evidence-post reference of the post [messageId] in the public
  /// channel [gid] (§16.4 "Reports"), or `null` when this device neither
  /// took it nor, as its author, placed it at the keepers within the last
  /// 7 days.
  Uint8List? _skEvidenceRef(String gid, String messageId) {
    final ref = _sk(gid)?.postRefs[messageId.toLowerCase()];
    return ref == null ? null : hexToBytes(ref);
  }

  /// The evidence posts of the drawn request [juryId] in [round], in the
  /// order the request names them: collected now for those not collected
  /// before (the user opened the request). Empty for an unknown request.
  ///
  /// The image of an evidence post (D-151 (4), "the post as posted") is
  /// loaded each time the request opens: the inline object the post names
  /// (below 256 KB, §9.4 lane 1) is fetched from the keepers, held in memory
  /// and handed out with the post — never written to a file, the media
  /// store or a disk cache, and not kept here once handed out.
  ///
  /// A request of the plausibility jury or of the category CSAM gets
  /// nothing: no CSAM evidence reaches a jury (§16.6; such a request has no
  /// evidence by construction — this keeps it so for any request).
  Future<List<JuryEvidencePost>> _skJuryEvidence(String juryId, int round) async {
    final key = '$juryId/$round';
    final r = _moderation.pendingJuryRequests[key];
    if (r == null) return const [];
    if (r.plausibility || r.category == ReportCategory.illegalCSAM) {
      _log.warn('jury request ${_skShort(juryId)}: '
          '${r.plausibility ? 'plausibility jury' : 'category CSAM'} — '
          'no evidence is collected (§16.6)');
      return const [];
    }
    final gid = r.channelIdHex;
    final refs = [for (final e in r.evidencePostIds) e.toLowerCase()];
    final got = _skEvidence.putIfAbsent(key, () => {});
    final images = _skEvidenceImages.putIfAbsent(key, () => {});
    final byPrefix = <String, String>{
      for (final ref in refs)
        if (ref.length == 64 && !got.containsKey(ref)) ref.substring(0, 32): ref
    };
    if (byPrefix.isNotEmpty && !sharedKeyOff) {
      for (final m in _skEvidenceMaterials(gid, juryId)) {
        if (byPrefix.isEmpty) break;
        await _skEvidenceCollect(gid, m, byPrefix, got, images);
      }
      _log.info('jury request ${_skShort(juryId)}: ${got.length} of '
          '${refs.length} evidence post(s) collected');
    }
    final wantedImages = {
      for (final ref in refs)
        if ((got[ref]?.available ?? false) && images.containsKey(ref))
          ref: images[ref]!
    };
    final loaded = wantedImages.isEmpty || sharedKeyOff
        ? const <String, Uint8List>{}
        : await _skEvidenceImagesLoad(gid, wantedImages);
    if (wantedImages.isNotEmpty) {
      _log.info('jury request ${_skShort(juryId)}: ${loaded.length} of '
          '${wantedImages.length} evidence image(s) loaded, in memory only');
    }
    return [
      for (final ref in refs)
        switch (got[ref]) {
          null => JuryEvidencePost(reference: ref, available: false),
          final p => loaded[ref] == null ? p : p.withImage(loaded[ref]!),
        }
    ];
  }

  /// The reading material of [gid] a juror may use: that of the held
  /// directory entry with the highest counter, and that of the entry the
  /// case [juryId] carries when it names another generation.
  List<DirectoryReadingMaterial> _skEvidenceMaterials(String gid, String juryId) {
    final out = <DirectoryReadingMaterial>[];
    void add(DirectoryEntry? e) {
      if (e == null || e.channelIdHex != gid) return;
      final m = e.reading;
      if (out.any((x) =>
          x.generation == m.generation &&
          bytesToHex(x.generationId) == bytesToHex(m.generationId))) {
        return;
      }
      out.add(m);
    }

    add(_moderation.directory.entryOf(gid));
    try {
      final held = _moderation.desk?.heldCase(hexToBytes(juryId));
      if (held != null) add(_skEntryIn(held.file.channelEntry));
    } catch (_) {}
    return out;
  }

  /// The directory entry a case carries: a moderation frame of that kind or
  /// the bare entry.
  DirectoryEntry? _skEntryIn(Uint8List bytes) {
    final o = ModerationObject.parse(bytes);
    if (o != null) {
      return o.kind == ModerationKind.directoryEntry
          ? DirectoryEntry.parse(o.body)
          : null;
    }
    return DirectoryEntry.parse(bytes);
  }

  /// A generation held in memory only, from the reading material [m].
  SharedGeneration _skMaterialGeneration(DirectoryReadingMaterial m) =>
      SharedGeneration(
        number: m.generation,
        id: m.generationId,
        keeperKey: m.keeperKey,
        generationPk: m.generationPk,
        day: m.day,
        dayKeys: {m.day: Uint8List.fromList(m.dayKey)},
      );

  /// The values of the days a keeper holds that [g] has keys for.
  List<({Uint8List value, Uint8List collectPk, Uint8List collectSk})>
      _skEvidenceValues(SharedGeneration g) {
    final today = _skToday();
    return [
      for (var d = today - chain.kKeepDays; d <= today; d++)
        if (g.dayKey(d) != null)
          (
            value: g.value(d),
            collectPk: g.collect(d).publicKey,
            collectSk: g.collect(d).secretKey,
          )
    ];
  }

  /// One collection of the evidence still missing under [m]: only the
  /// listed post entries whose hash a reference of [byPrefix] starts with
  /// are fetched. A post naming an image enters [images].
  Future<void> _skEvidenceCollect(
      String gid,
      DirectoryReadingMaterial m,
      Map<String, String> byPrefix,
      Map<String, JuryEvidencePost> got,
      Map<String, ({String object, DirectoryReadingMaterial material})>
          images) async {
    final p = myceliumMailbox;
    if (p == null) return;
    final keepers = [for (final k in m.keepers) ?_skUnpack(k)];
    if (keepers.isEmpty) return;
    final g = _skMaterialGeneration(m);
    final values = _skEvidenceValues(g);
    if (values.isEmpty) return;
    final wanted = Set<String>.of(byPrefix.keys);
    final end = await HostChannel.of(p.host.node).collector.collect((
      generationPk: g.generationPk,
      values: values,
      heldOrRefused: <String>{},
      wanted: (hash, kind) => kind == centry.kEntryPost && wanted.contains(hash),
    ), keepers, (value, entry) {
      evidenceEntriesFetched++;
      final full = bytesToHex(SodiumFFI().sha256(entry));
      if (byPrefix[full.substring(0, 32)] != full) {
        _log.warn('jury evidence of ${_skShort(gid)}: an entry handed out is '
            'not a named post — refused');
        return;
      }
      // The named post itself: shown when its check holds; refused for
      // good otherwise — it is not fetched again.
      final opened = _skEvidenceOpen(gid, g, entry, full);
      got[full] =
          opened?.post ?? JuryEvidencePost(reference: full, available: false);
      final object = opened?.object;
      if (object != null) images[full] = (object: object, material: m);
      byPrefix.remove(full.substring(0, 32));
    });
    if (end.keeper == null) {
      _log.info('jury evidence of ${_skShort(gid)}: no keeper answered');
    }
  }

  /// The named post [entry] (its SHA-256 is [ref]): the evidence when it
  /// opens under [g] and its check holds, with the entry hash of the inline
  /// object of an image post; `null` (refused) else.
  ({JuryEvidencePost post, String? object})? _skEvidenceOpen(
      String gid, SharedGeneration g, Uint8List entry, String ref) {
    final head = centry.EntryHead.of(entry);
    final step = head == null ? null : g.stepKey(head.day, head.step);
    final body = step == null ? null : centry.entryOpen(entry, step);
    if (head == null ||
        head.kind != centry.kEntryPost ||
        head.generation != g.number ||
        bytesToHex(head.generationId) != bytesToHex(g.id) ||
        body == null) {
      _log.warn('jury evidence of ${_skShort(gid)}: post ${_skShort(ref)} '
          'does not open under this generation — refused');
      return null;
    }
    final proto.SharedKeyPost post;
    final proto.ApplicationFrame frame;
    try {
      post = proto.SharedKeyPost.fromBuffer(body);
      frame = proto.ApplicationFrame.fromBuffer(post.frame);
    } catch (_) {
      return null;
    }
    if (!_skPublicPostHolds(g, gid, head, post, frame)) {
      _log.warn('jury evidence of ${_skShort(gid)}: post ${_skShort(ref)} — '
          'author key, certificate or sender does not hold, refused');
      return null;
    }
    String? text;
    if (frame.messageType == proto.MessageType.MT_CHANNEL_POST &&
        frame.payload.isNotEmpty) {
      try {
        text = proto.TextMessage.fromBuffer(frame.payload).text;
      } catch (_) {}
    }
    final meta = frame.hasContentMetadata() ? frame.contentMetadata : null;
    final image = meta?.mimeType.startsWith('image/') ?? false;
    return (
      post: JuryEvidencePost(
        reference: ref,
        available: true,
        text: text,
        filename: meta == null || meta.filename.isEmpty ? null : meta.filename,
        mimeType: meta == null || meta.mimeType.isEmpty ? null : meta.mimeType,
      ),
      object: image && post.objects.isNotEmpty
          ? chain.hexOf(Uint8List.fromList(post.objects.first))
          : null,
    );
  }

  /// The images of the evidence posts [wanted] (reference → object hash and
  /// material): per material one collection that fetches only the named
  /// inline objects (§16.2.5 step 4 `0x65`, D-151 (4)). The bytes are only
  /// returned — nothing here stores them.
  Future<Map<String, Uint8List>> _skEvidenceImagesLoad(
      String gid,
      Map<String, ({String object, DirectoryReadingMaterial material})>
          wanted) async {
    final out = <String, Uint8List>{};
    final p = myceliumMailbox;
    if (p == null) return out;
    final byMaterial = <String,
        ({DirectoryReadingMaterial m, Map<String, String> refOf})>{};
    for (final e in wanted.entries) {
      final m = e.value.material;
      final k = '${m.generation}/${bytesToHex(m.generationId)}';
      byMaterial.putIfAbsent(k, () => (m: m, refOf: {})).refOf[e.value.object] =
          e.key;
    }
    for (final b in byMaterial.values) {
      final keepers = [for (final k in b.m.keepers) ?_skUnpack(k)];
      if (keepers.isEmpty) continue;
      final g = _skMaterialGeneration(b.m);
      final values = _skEvidenceValues(g);
      if (values.isEmpty) continue;
      final refOf = Map<String, String>.of(b.refOf);
      final end = await HostChannel.of(p.host.node).collector.collect((
        generationPk: g.generationPk,
        values: values,
        heldOrRefused: <String>{},
        wanted: (hash, kind) =>
            kind == centry.kEntryObject && refOf.containsKey(hash),
      ), keepers, (value, entry) {
        evidenceEntriesFetched++;
        final ref = refOf.remove(chain.hexOf(chain.entryHash(entry)));
        if (ref == null) {
          _log.warn('jury evidence of ${_skShort(gid)}: an entry handed out '
              'is not a named image — refused');
          return;
        }
        final bytes = _skEvidenceImageOpen(g, entry);
        if (bytes == null) {
          _log.warn('jury evidence of ${_skShort(gid)}: the image of post '
              '${_skShort(ref)} does not open — not shown');
          return;
        }
        out[ref] = bytes;
      });
      if (end.keeper == null) {
        _log.info('jury evidence of ${_skShort(gid)}: no keeper answered '
            'for the images');
      }
    }
    return out;
  }

  /// The image inside the inline object [entry] under [g]: opened and
  /// assembled (`inlineObject` checks its length below 256 KB and its
  /// checksum); `null` when it does not open or is broken.
  Uint8List? _skEvidenceImageOpen(SharedGeneration g, Uint8List entry) {
    final head = centry.EntryHead.of(entry);
    if (head == null ||
        head.kind != centry.kEntryObject ||
        head.generation != g.number ||
        bytesToHex(head.generationId) != bytesToHex(g.id)) {
      return null;
    }
    final step = g.stepKey(head.day, head.step);
    final body = step == null ? null : centry.entryOpen(entry, step);
    if (body == null) return null;
    try {
      return mycelium.inlineObject(body);
    } catch (_) {
      return null;
    }
  }

  /// The posting frequency of the public channel [gid] (§16.6 "It sees
  /// exclusively: channel name, description, posting frequency, and the
  /// reporters' text descriptions"): the post entries the first answering
  /// keeper lists per UTC day of the last [kPostingFrequencyDays], oldest
  /// first. Nothing is fetched. `null` without a held directory entry or
  /// when no keeper answered.
  Future<List<int>?> _skPostingFrequency(String gid) async {
    final e = _moderation.directory.entryOf(gid);
    final p = myceliumMailbox;
    if (e == null || p == null || sharedKeyOff) return null;
    final keepers = [for (final k in e.reading.keepers) ?_skUnpack(k)];
    if (keepers.isEmpty) return null;
    final g = _skMaterialGeneration(e.reading);
    final c = HostChannel.of(p.host.node).collector;
    final today = _skToday();
    final counts = <int>[];
    var answered = false;
    for (var d = today - kPostingFrequencyDays + 1; d <= today; d++) {
      final pair = g.collect(d);
      final listed = <String>{};
      final end = await c.collect((
        generationPk: g.generationPk,
        values: [
          (value: g.value(d), collectPk: pair.publicKey, collectSk: pair.secretKey)
        ],
        heldOrRefused: <String>{},
        wanted: (hash, kind) {
          if (kind == centry.kEntryPost) listed.add(hash);
          return false;
        },
      ), keepers, (value, entry) => frequencyEntriesFetched++);
      if (end.keeper != null) answered = true;
      counts.add(listed.length);
    }
    _log.info('posting frequency of ${_skShort(gid)}: '
        '${answered ? counts.join('/') : 'no keeper answered'}');
    return answered ? counts : null;
  }
}
