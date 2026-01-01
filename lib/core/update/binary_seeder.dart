import 'dart:io';

import 'package:cleona/core/crypto/file_sha256.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

/// Outcome of [hashBinaryFile]: the SHA-256 of the file and its size — the
/// hash computed by streaming the file, never by holding it in memory.
class SeedFileResult {
  final String binaryHash;
  final int bytes;

  const SeedFileResult({required this.binaryHash, required this.bytes});
}

/// Step 1 of seeding a binary FROM DISK into the store layout of a profile
/// as the complete object: measure it. READ-ONLY — this is the body the
/// seeding isolate runs (`_selfSeedInIsolate`), and it writes nothing.
///
/// Returns null when [binaryPath] does not exist or when [expectedHash] is
/// given and does not match; otherwise the streamed hash (`sha256OfFile`)
/// and the size.
///
/// WHY THE TWO STEPS (S449 P-UPD-NACH-LOESCHUNG): until S449 one isolate
/// body hashed and then wrote, with `createSync(recursive: true)`. The start
/// of every desktop service runs it without `await`; an identity wiped while
/// the isolate hashed (Type 17, lock-out, Type 23) got its deleted profile
/// directory created anew, holding a copy of the running binary. Nothing in
/// an isolate can ask the service whether its store was retired — so the
/// isolate only measures, and [storeSeededBinary] writes on the service's
/// side, after that question.
Future<SeedFileResult?> hashBinaryFile(String binaryPath,
    {String? expectedHash}) async {
  final file = File(binaryPath);
  if (!file.existsSync()) return null;

  final hash = bytesToHex(await sha256OfFile(binaryPath));
  if (expectedHash != null && hash != expectedHash.toLowerCase()) return null;
  return SeedFileResult(binaryHash: hash, bytes: file.lengthSync());
}

/// Step 2: store the measured binary as the complete object, with bounded
/// memory (`File.copy` streams — the file is never held in memory).
///
/// v4_2 §26.6.1 step 2: "Every node that holds an object encodes fountain
/// blocks from it, one block per packet and fresh for each request … nothing
/// is placed in advance"; step 3: desktops "hold the complete objects".
/// Until S407 seeding ALSO wrote Reed-Solomon fragments (`fragment-NNN.bin`,
/// §19.6.2 of the 3.x line) next to `complete.bin` — on the bootstrap
/// ≈ 655 MB for 4.2.3 that nothing in 4.2 reads (S407-UPDATEFRAGMENTE).
///
/// Writes `complete.bin` and `meta.json` (`storedAt`, `binaryHash` =
/// [measured]) under `$profileDir/binary-updates/$platform/$version` and
/// returns true. Writes nothing and returns false when
///  * [retired] holds — the identity was wiped or its service stopped
///    (`stop()` saves nothing for a retired store, S427-NT-2; neither does
///    this), asked before the first byte and again after the copy;
///  * [profileDir] does not exist: a missing profile is a deleted identity,
///    and this never creates it — only the directories BELOW it.
/// A copy interrupted by [retired] leaves no staging file behind.
Future<bool> storeSeededBinary({
  required String binaryPath,
  required String profileDir,
  required String platform,
  required String version,
  required SeedFileResult measured,
  bool Function()? retired,
}) async {
  bool gone() =>
      (retired?.call() ?? false) || !Directory(profileDir).existsSync();
  if (gone()) return false;

  final storageDir = '$profileDir/binary-updates/$platform/$version';
  final tmp = File('$storageDir/complete.bin.tmp');
  try {
    // One level at a time below the profile, never the profile itself.
    for (final dir in [
      '$profileDir/binary-updates',
      '$profileDir/binary-updates/$platform',
      storageDir,
    ]) {
      final d = Directory(dir);
      if (!d.existsSync()) d.createSync();
    }
    await File(binaryPath).copy(tmp.path);
    if (gone()) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      return false;
    }
    tmp.renameSync('$storageDir/complete.bin');
    File('$storageDir/meta.json').writeAsStringSync(
        '{"storedAt":${DateTime.now().millisecondsSinceEpoch},'
        '"binaryHash":"${measured.binaryHash}"}');
    return true;
  } on FileSystemException {
    // The profile fell while this wrote: nothing to store, nothing to report.
    if (gone()) return false;
    rethrow;
  }
}
