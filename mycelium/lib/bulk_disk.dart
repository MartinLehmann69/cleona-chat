/// The disk under lane 3 (§9.4): what a holder keeps for others, and the
/// opened blocks of an object ONE identity is collecting — across a restart.
///
/// TWO PLACES, TWO KEYS (§4.5.3 "Keys — two, and the distinction is
/// normative"; S401). The holder's side lies in the HOST's folder under the
/// device-wide key: sealed pieces of third parties, held by the node. The
/// recipient's opened blocks are content of one identity: they lie in THAT
/// identity's folder under its key (`<profile>/mycelium/bulk`), so the key
/// of another identity does not open them and they go with the identity's
/// folder (§21.4.1). WHICH collections are open is not on this disk at all:
/// the layer above keeps them in the identity's store and hands them over
/// again after a restart (`bulk_collect.dart`).
///
/// The holder's side is NOT one file like `post_box_disk.dart`: the bulk
/// cache is up to 1 GB (§21.3.3). It is one small index and, per
/// identifier, segments in the order of arrival. Each rest of an intake
/// writes what is new: into the last segment while that holds fewer than
/// [kSegmentPieces] pieces, else into a new one — never the whole transfer
/// again. Eviction deletes whole segments and rewrites at most one.
///
/// Encrypted and atomic ([FileEncryption], `.enc.tmp` + rename). The pieces
/// are already sealed by their sender; the encryption at rest hides the
/// identifiers, and a file name carries only a hash of the identifier.
///
/// ── FILE LAYOUTS (all integers big-endian unless named) ─────────────────
/// ```
/// bulk_index:  version 1 | n u32 | per identifier: tag 16 | inserted u64 ms
///              | allowed u16 | held u32
/// h_<hash>:    version 1 | n u32 | per piece: stripe u16 | no u8 | sealed 1040
/// h_<hash>_<i>: the same, segment i from 1 on; `h_<hash>` is segment 0
/// o_<hash>_<i>: version 1 | n u32 | per stripe: stripe u32 | k u8
///              | per piece: no u8 | block 1024
/// ```
/// `allowed` is kept modulo 65,536; a restart needs a new open anyway.
/// The `o_` chunks (S398-W1) are the recipient's OPENED blocks — plaintext
/// of the object, hence encrypted like everything here. A restart reads
/// them back and asks only for what is still open (`bulk_collect.dart`); a
/// fallen-back stream leaves its pieces here before its collection exists.
/// A file that does not read is dropped, not repaired: the holder's pieces
/// are third-party data of the lowest priority (§21.3.3), and an opened
/// block that is lost is asked from its holder again.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/memory_invitation.dart' show Reader;

typedef StoredPiece = ({int stripe, int no, Uint8List sealed});
typedef HeldIndex = ({Uint8List tag, DateTime inserted, int allowed, int held});

const int _version = 1;
const String _index = 'bulk_index';

/// A segment with fewer pieces is continued by the next rest, any other is
/// closed: bounds the files of a transfer and what one rest rewrites.
const int kSegmentPieces = 512;
const int _storedPiece = 2 + 1 + kSealedLength; // stripe, no, sealed
const int _sealedOverhead = 24 + 16 + 1 + 4; // nonce, MAC, version, count
final _segmentName = RegExp(r'^(h_[0-9a-f]{32})(?:_(\d{1,9}))?\.enc$');

class BulkDisk {
  final FileEncryption _enc;
  final Directory directory;
  final void Function(String)? report;

  BulkDisk._(this._enc, this.directory, this.report);

  /// The folder `bulk` under [base] — the host's folder with the device-wide
  /// key for the holder's side, an identity's folder with its key for its
  /// opened blocks; created, nothing read yet.
  static BulkDisk open(Directory base, Uint8List key,
      {void Function(String)? report}) {
    final d = Directory('${base.path}/bulk')..createSync(recursive: true);
    return BulkDisk._(FileEncryption(baseDir: d.path, key: key), d, report);
  }

  String _path(String name) => '${directory.path}/$name';

  String _pieceFile(Uint8List tag) =>
      _path('h_${tagHex(SodiumFFI().sha256(tag)).substring(0, 32)}');

  Uint8List? _read(String path) {
    final there = ['.enc', '.enc.tmp', '.enc.old']
        .any((e) => File('$path$e').existsSync());
    if (!there) return null;
    final b = _enc.readBinaryFile(path);
    if (b == null) _drop(path, 'does not decrypt');
    return b;
  }

  void _drop(String path, String why) {
    report?.call('Bulk: $path dropped — $why');
    _enc.deleteFile(path);
  }

  // ── Holder ────────────────────────────────────────────────────────────

  List<HeldIndex> indexLoad() {
    final path = _path(_index);
    final b = _read(path);
    if (b == null) return [];
    try {
      final r = Reader(b);
      if (r.byte() != _version) throw const FormatException('version');
      final out = <HeldIndex>[
        for (var i = r.u32(); i > 0; i--)
          (
            tag: r.bytes(kTagLength),
            inserted: DateTime.fromMillisecondsSinceEpoch(r.u64()),
            allowed: r.u16(),
            held: r.u32(),
          )
      ];
      r.done();
      return out;
    } on Object catch (e) {
      _drop(path, '$e');
      return [];
    }
  }

  void indexSave(Iterable<HeldIndex> all) {
    final list = all.toList();
    final b = BytesBuilder()
      ..addByte(_version)
      ..add(_u(list.length, 4));
    for (final x in list) {
      b
        ..add(x.tag)
        ..add(_u(x.inserted.millisecondsSinceEpoch, 8))
        ..add(_u(x.allowed, 2))
        ..add(_u(x.held, 4));
    }
    _enc.writeBinaryFile(_path(_index), b.toBytes());
  }

  /// Segment numbers per transfer (`h_` + 32 hex), from ONE listing of a
  /// folder of thousands of files; each write and removal keeps them in step.
  Map<String, List<int>>? _segmentsOf;

  String _pieceStem(Uint8List tag) =>
      'h_${tagHex(SodiumFFI().sha256(tag)).substring(0, 32)}_';

  String _segmentPath(Uint8List tag, int i) =>
      i == 0 ? _pieceFile(tag) : _path('${_pieceStem(tag)}$i');

  /// The segments of [tag], oldest first; 0 is `h_<hash>`, the only file up
  /// to 4.2.10.
  List<int> _segments(Uint8List tag) {
    var all = _segmentsOf;
    if (all == null) {
      all = _segmentsOf = {};
      for (final f in directory.listSync().whereType<File>()) {
        final m = _segmentName.firstMatch(f.uri.pathSegments.last);
        if (m != null) (all[m[1]!] ??= []).add(int.parse(m[2] ?? '0'));
      }
    }
    return (all[_pieceStem(tag).substring(0, 34)] ??= [])..sort();
  }

  int _segmentCount(Uint8List tag, int i) =>
      (File('${_segmentPath(tag, i)}.enc').lengthSync() - _sealedOverhead) ~/
      _storedPiece;

  List<StoredPiece> _segmentLoad(Uint8List tag, int i) {
    final path = _segmentPath(tag, i);
    final b = _read(path);
    try {
      if (b != null) {
        final r = Reader(b);
        if (r.byte() != _version) throw const FormatException('version');
        final out = <StoredPiece>[
          for (var n = r.u32(); n > 0; n--)
            (stripe: r.u16(), no: r.byte(), sealed: r.bytes(kSealedLength))
        ];
        r.done();
        return out;
      }
    } on Object catch (e) {
      _drop(path, '$e');
    }
    _segments(tag).remove(i); // dropped: no segment any more
    return [];
  }

  void _segmentSave(Uint8List tag, int i, List<StoredPiece> pieces) {
    final b = BytesBuilder(copy: false)
      ..addByte(_version)
      ..add(_u(pieces.length, 4));
    for (final p in pieces) {
      b
        ..add(_u(p.stripe, 2))
        ..addByte(p.no)
        ..add(p.sealed);
    }
    // ONE call: the register of sealed files counts the writers of a name
    // (`smoke_key_rotation_list`), and `rest` is a runtime part to it.
    final hash = tagHex(SodiumFFI().sha256(tag)).substring(0, 32);
    final rest = i == 0 ? hash : '${hash}_$i';
    _enc.writeBinaryFile(_path('h_$rest'), b.toBytes());
    final at = _segments(tag);
    if (!at.contains(i)) at.add(i);
  }

  void _segmentDrop(Uint8List tag, int i) {
    _enc.deleteFile(_segmentPath(tag, i));
    _segments(tag).remove(i);
  }

  List<StoredPiece> piecesLoad(Uint8List tag) =>
      [for (final i in [..._segments(tag)]) ..._segmentLoad(tag, i)];

  /// Adds [pieces], none of them stored yet — on disk when it returns.
  void piecesAppend(Uint8List tag, List<StoredPiece> pieces) {
    final at = _segments(tag);
    if (at.isEmpty) return _segmentSave(tag, 0, pieces);
    final last = at.last;
    if (_segmentCount(tag, last) >= kSegmentPieces) {
      return _segmentSave(tag, last + 1, pieces);
    }
    _segmentSave(tag, last, [..._segmentLoad(tag, last), ...pieces]);
  }

  /// Drops the [n] oldest pieces; the number left.
  int piecesShorten(Uint8List tag, int n) {
    var left = 0;
    for (final i in [..._segments(tag)]) {
      final has = _segmentCount(tag, i);
      if (n >= has) {
        _segmentDrop(tag, i);
      } else if (n > 0) {
        final rest = _segmentLoad(tag, i).skip(n).toList();
        if (rest.isNotEmpty) _segmentSave(tag, i, rest);
        left += rest.length;
      } else {
        left += has;
      }
      n = n > has ? n - has : 0;
    }
    return left;
  }

  void piecesDrop(Uint8List tag) {
    piecesShorten(tag, 1 << 40);
    _segmentsOf?.remove(_pieceStem(tag).substring(0, 34));
  }

  /// Piece files no index entry names — left by a crash between writing a
  /// piece file and the index — and what an interrupted write left. At start.
  void orphansDrop(Iterable<Uint8List> known) {
    final keep = {for (final t in known) _pieceStem(t).substring(0, 34)};
    for (final f in directory.listSync().whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('h_')) continue;
      if (keep.contains(_segmentName.firstMatch(name)?[1])) continue;
      _remove(f);
    }
    _segmentsOf = null; // listed anew at the next use
  }

  /// The enforcer for what an earlier build left in the HOST's folder
  /// (S401): the list of open collections (`collect.enc`) and the opened
  /// blocks (`o_*.enc`) — data of ONE identity under the device-wide key
  /// (§4.5.3), left behind when that identity was deleted (§21.4.1). Removed
  /// with their sidecars and reported. Nothing is converted: every open
  /// collection stands in the store of its identity, which hands it over
  /// again, and a block removed here is asked from its holder again.
  void identityStockDrop() {
    var n = 0;
    for (final f in directory.listSync().whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('o_') && !name.startsWith('collect.enc')) continue;
      try {
        f.deleteSync();
        n++;
      } on Object catch (_) {
        // vanished in between — nothing to do
      }
    }
    if (n > 0) {
      report?.call('Bulk: $n file(s) of an earlier build removed from the '
          'host folder — open collections and opened blocks belong to their '
          'identity (§4.5.3)');
    }
  }

  // ── Recipient: opened blocks (S398-W1) ─────────────────────────────

  String _openedStem(Uint8List tag) =>
      'o_${tagHex(SodiumFFI().sha256(tag)).substring(0, 32)}_';

  /// The chunks under [stem]; with [sidecars] also what an interrupted
  /// write left (`.enc.tmp`) — for removing, never for reading.
  List<File> _openedFiles([String stem = 'o_', bool sidecars = false]) => [
        for (final f in directory.listSync().whereType<File>())
          if (f.uri.pathSegments.last.startsWith(stem) &&
              (sidecars || f.path.endsWith('.enc')))
            f
      ];

  void _remove(File f) {
    try {
      f.deleteSync();
    } on Object catch (_) {
      // vanished in between — nothing to do
    }
  }

  /// Appends [stripes] (stripe -> number -> 1024 B block) as one chunk;
  /// returns the bytes written.
  int openedAppend(Uint8List tag, Map<int, Map<int, Uint8List>> stripes) {
    if (stripes.isEmpty) return 0;
    final stem = _openedStem(tag);
    final b = BytesBuilder(copy: false)
      ..addByte(_version)
      ..add(_u(stripes.length, 4));
    for (final e in stripes.entries) {
      b
        ..add(_u(e.key, 4))
        ..addByte(e.value.length);
      for (final x in e.value.entries) {
        b
          ..addByte(x.key)
          ..add(x.value);
      }
    }
    final bytes = b.toBytes();
    var i = _openedFiles(stem).length;
    while (File('${_path('$stem$i')}.enc').existsSync()) {
      i++;
    }
    _enc.writeBinaryFile(_path('$stem$i'), bytes);
    return bytes.length;
  }

  /// Every block kept for [tag]; a chunk that does not read is dropped.
  Map<int, Map<int, Uint8List>> openedLoad(Uint8List tag) {
    final out = <int, Map<int, Uint8List>>{};
    for (final f in _openedFiles(_openedStem(tag))) {
      final path = f.path.substring(0, f.path.length - 4);
      final b = _read(path);
      if (b == null) continue;
      try {
        final r = Reader(b);
        if (r.byte() != _version) throw const FormatException('version');
        for (var i = r.u32(); i > 0; i--) {
          final m = out[r.u32()] ??= {};
          for (var k = r.byte(); k > 0; k--) {
            final no = r.byte();
            m[no] = r.bytes(1024);
          }
        }
        r.done();
      } on Object catch (e) {
        _drop(path, '$e');
      }
    }
    return out;
  }

  /// Every chunk of [tag], sidecars of an interrupted write included.
  void openedDrop(Uint8List tag) =>
      _openedFiles(_openedStem(tag), true).forEach(_remove);

  /// Bytes of opened blocks on disk, all tags together.
  int openedBytes() => _openedFiles().fold(0, (n, f) => n + f.lengthSync());

  /// Chunks (and sidecars) of tags not in [keep] and older than [age]: a
  /// stash no announcement came for, blocks of a transfer the layer above
  /// no longer knows.
  void openedOrphansDrop(Iterable<Uint8List> keep, Duration age) {
    final stems = [for (final t in keep) _openedStem(t)];
    final limit = DateTime.now().subtract(age);
    for (final f in _openedFiles('o_', true)) {
      final name = f.uri.pathSegments.last;
      if (stems.any(name.startsWith)) continue;
      try {
        if (!f.lastModifiedSync().isAfter(limit)) f.deleteSync();
      } on Object catch (_) {
        // vanished in between — nothing to do
      }
    }
  }
}

Uint8List _u(int v, int n) {
  final b = Uint8List(n);
  for (var i = n - 1; i >= 0; i--) {
    b[i] = v & 0xFF;
    v >>= 8;
  }
  return b;
}
