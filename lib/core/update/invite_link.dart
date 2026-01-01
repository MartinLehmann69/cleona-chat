import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/util/hex.dart' show hexToBytes;
import 'package:cleona/core/update/update_manifest.dart' show BinarySignature;

/// The carrier an invitation link leaves the device on (S437; owner S437
/// E-4: "n2 b, aber nicht bei NFC/QR"). Only [text] carries the
/// post-quantum signatures (`mq=`): a tag holds a few kilobytes (§26.6.6),
/// and a QR code would grow far past what a camera reads at a glance —
/// `mq=` alone is ≈ 6 KB per platform.
///
/// Today the link leaves the device as text only — the share dialog shows,
/// copies and shares it (`share_cleona_dialog.dart`); NFC and QR carry the
/// invitation card, not this link (`nfc_android.dart`,
/// `invitation_card_view.dart`). The choice stands at the producer so that
/// a future NFC or QR path cannot pick up `mq=` by accident.
enum InviteLinkCarrier { text, nfc, qr }

/// Invite link for initial installation (v4_2 §26.6.3): bootstraps a fresh device
/// with both the P2P ContactSeed and maintainer-signed per-platform binary
/// hashes, so the recipient can verify a binary obtained via any distribution
/// channel (in-network download, physical transfer, fallback URL) without
/// trusting the channel itself.
///
/// Uses the same per-platform signatures as the UpdateManifest: `m=` the
/// Ed25519 ones (`binarySignatures`), `mq=` the ML-DSA-65 ones
/// (`binarySignaturesPq`, S437); each covers the raw 32-byte SHA-256 hash
/// of that platform's binary. No separate signing step required — the
/// signatures are produced once at release time and travel through the
/// manifest to every node.
///
/// `mq=` is optional and new: the readers of 4.2.8/4.2.9 ([fromUrl] and the
/// browser page's `parseHashParams`) collect every `key=value` of the
/// fragment into a map and read only the keys they know, so they pass it
/// by. The browser assembler checks `m=` only (it has no ML-DSA-65).
///
/// All parameters live in the URL hash fragment (`#...`), never the query
/// string — the fragment is not sent to any server, preserving the same
/// privacy property as OAuth implicit-flow tokens.
class InviteLink {
  static const String _path = '/cleona';

  final String nodeIp;
  final int nodePort;
  final String contactSeed;
  final Map<String, String> binaryHashes;
  final Map<String, String> binarySignatures;

  /// Per-platform ML-DSA-65 signatures (`mq=`, base64 values) over the same
  /// hashes as [binarySignatures]. Null if the manifest carries none or the
  /// link came without `mq=`.
  final Map<String, String>? binarySignaturesPq;
  final String version;
  final String? fallbackUrl;

  /// Per-platform binary sizes in bytes (`z=`), from the maintainer-signed
  /// UpdateManifest (v4_2 §26.6.3): "assemblers of earlier 4.2 versions trim
  /// block padding with it". The current assembler downloads the complete
  /// binary and does not read it; it stays in the link because the page a
  /// v4.2.3 node serves still reads it (compatibility within 4.2). A
  /// tampered size yields a SHA-256 mismatch, so no separate signature is
  /// required.
  final Map<String, int>? binarySizes;

  const InviteLink({
    required this.nodeIp,
    required this.nodePort,
    required this.contactSeed,
    required this.binaryHashes,
    required this.binarySignatures,
    required this.version,
    this.binarySignaturesPq,
    this.fallbackUrl,
    this.binarySizes,
  });

  /// Generate the full invite link URL for [carrier]. `mq=` is written for
  /// [InviteLinkCarrier.text] only, and only if there are post-quantum
  /// signatures.
  String toUrl({required InviteLinkCarrier carrier}) {
    final host = nodeIp.contains(':') ? '[$nodeIp]' : nodeIp;
    final hParam = base64.encode(utf8.encode(jsonEncode(binaryHashes)));
    final mParam = base64.encode(utf8.encode(jsonEncode(binarySignatures)));

    final frag = StringBuffer();
    frag.write('s=${Uri.encodeComponent(contactSeed)}');
    frag.write('&h=${Uri.encodeComponent(hParam)}');
    frag.write('&m=${Uri.encodeComponent(mParam)}');
    frag.write('&v=${Uri.encodeComponent(version)}');
    if (fallbackUrl != null && fallbackUrl!.isNotEmpty) {
      frag.write('&f=${Uri.encodeComponent(fallbackUrl!)}');
    }
    if (binarySizes != null && binarySizes!.isNotEmpty) {
      final zParam = base64.encode(utf8.encode(jsonEncode(binarySizes)));
      frag.write('&z=${Uri.encodeComponent(zParam)}');
    }
    final pq = binarySignaturesPq;
    if (carrier == InviteLinkCarrier.text && pq != null && pq.isNotEmpty) {
      final mqParam = base64.encode(utf8.encode(jsonEncode(pq)));
      frag.write('&mq=${Uri.encodeComponent(mqParam)}');
    }

    return 'http://$host:$nodePort$_path#$frag';
  }

  /// Parse an invite link URL. Returns null if invalid — also if `mq=` is
  /// present but not a base64 JSON map of strings (a broken entry is never
  /// read as "no entry").
  static InviteLink? fromUrl(String url) {
    try {
      final hashIdx = url.indexOf('#');
      if (hashIdx < 0) return null;
      final beforeHash = url.substring(0, hashIdx);
      final fragment = url.substring(hashIdx + 1);

      final uri = Uri.parse(beforeHash);
      final host = uri.host;
      if (host.isEmpty) return null;
      final port = uri.hasPort ? uri.port : 80;

      final params = <String, String>{};
      for (final part in fragment.split('&')) {
        final eqIdx = part.indexOf('=');
        if (eqIdx < 0) continue;
        final key = part.substring(0, eqIdx);
        final rawValue = part.substring(eqIdx + 1);
        try {
          params[key] = Uri.decodeComponent(rawValue);
        } catch (_) {
          params[key] = rawValue;
        }
      }

      final seed = params['s'];
      final hParam = params['h'];
      final mParam = params['m'];
      final version = params['v'];
      if (seed == null || hParam == null || mParam == null ||
          version == null) {
        return null;
      }

      final hJson = utf8.decode(base64.decode(hParam));
      final hashMap = jsonDecode(hJson) as Map<String, dynamic>;
      final hashes = hashMap.map((k, v) => MapEntry(k, v as String));

      final mJson = utf8.decode(base64.decode(mParam));
      final sigMap = jsonDecode(mJson) as Map<String, dynamic>;
      final sigs = sigMap.map((k, v) => MapEntry(k, v as String));

      // `mq=` (S437) is optional; when present it must be readable — the
      // outer `catch` turns a broken one into `null`.
      Map<String, String>? sigsPq;
      final mqParam = params['mq'];
      if (mqParam != null) {
        final mqJson = utf8.decode(base64.decode(mqParam));
        final mqMap = jsonDecode(mqJson) as Map<String, dynamic>;
        sigsPq = mqMap.map((k, v) => MapEntry(k, v as String));
      }

      // `z=` is optional (v4_2 §26.6.3): links without it still work.
      Map<String, int>? sizes;
      final zParam = params['z'];
      if (zParam != null && zParam.isNotEmpty) {
        try {
          final zJson = utf8.decode(base64.decode(zParam));
          final zMap = jsonDecode(zJson) as Map<String, dynamic>;
          sizes = zMap.map((k, v) => MapEntry(k, (v as num).toInt()));
        } catch (_) {
          sizes = null;
        }
      }

      return InviteLink(
        nodeIp: host,
        nodePort: port,
        contactSeed: seed,
        binaryHashes: hashes,
        binarySignatures: sigs,
        binarySignaturesPq: sigsPq,
        version: version,
        fallbackUrl: params['f'],
        binarySizes: sizes,
      );
    } catch (_) {
      return null;
    }
  }

  /// Verify the maintainer signature for a specific platform: Ed25519
  /// always, ML-DSA-65 in addition where `mq=` carries an entry for it
  /// ([BinarySignature.verify]). Keys default to the built-in maintainer
  /// pair; a smoke passes its own.
  bool verifySignatureForPlatform(String platform,
      {Uint8List? ed25519Key, Uint8List? mlDsaKey}) {
    try {
      final hashHex = binaryHashes[platform];
      if (hashHex == null) return false;
      final signature = BinarySignature.fromMaps(
          platform, binarySignatures, binarySignaturesPq);
      if (signature == null) return false;
      return signature.verify(hexToBytes(hashHex),
          ed25519Key: ed25519Key, mlDsaKey: mlDsaKey);
    } catch (_) {
      return false;
    }
  }

  /// Get the expected hash for a specific platform.
  String? hashForPlatform(String platform) => binaryHashes[platform];

  /// Get the signature for a specific platform.
  String? signatureForPlatform(String platform) => binarySignatures[platform];
}
