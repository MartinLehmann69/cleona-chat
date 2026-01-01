//
//  Generated code. Do not modify.
//  source: transport.proto
//
// @dart = 2.12

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_final_fields
// ignore_for_file: unnecessary_import, unnecessary_this, unused_import

import 'dart:core' as $core;

import 'package:fixnum/fixnum.dart' as $fixnum;
import 'package:protobuf/protobuf.dart' as $pb;

import 'app_payloads.pb.dart' as $0;
import 'transport.pbenum.dart';

export 'transport.pbenum.dart';

class ErasureCodingMetadata extends $pb.GeneratedMessage {
  factory ErasureCodingMetadata({
    $core.List<$core.int>? mailboxId,
    $core.List<$core.int>? originalMessageId,
    $core.int? fragmentIndex,
    $core.int? totalFragments,
    $core.int? requiredFragments,
    $core.int? originalSize,
  }) {
    final $result = create();
    if (mailboxId != null) {
      $result.mailboxId = mailboxId;
    }
    if (originalMessageId != null) {
      $result.originalMessageId = originalMessageId;
    }
    if (fragmentIndex != null) {
      $result.fragmentIndex = fragmentIndex;
    }
    if (totalFragments != null) {
      $result.totalFragments = totalFragments;
    }
    if (requiredFragments != null) {
      $result.requiredFragments = requiredFragments;
    }
    if (originalSize != null) {
      $result.originalSize = originalSize;
    }
    return $result;
  }
  ErasureCodingMetadata._() : super();
  factory ErasureCodingMetadata.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory ErasureCodingMetadata.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'ErasureCodingMetadata', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$core.List<$core.int>>(1, _omitFieldNames ? '' : 'mailboxId', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(2, _omitFieldNames ? '' : 'originalMessageId', $pb.PbFieldType.OY)
    ..a<$core.int>(3, _omitFieldNames ? '' : 'fragmentIndex', $pb.PbFieldType.OU3)
    ..a<$core.int>(4, _omitFieldNames ? '' : 'totalFragments', $pb.PbFieldType.OU3)
    ..a<$core.int>(5, _omitFieldNames ? '' : 'requiredFragments', $pb.PbFieldType.OU3)
    ..a<$core.int>(6, _omitFieldNames ? '' : 'originalSize', $pb.PbFieldType.OU3)
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  ErasureCodingMetadata clone() => ErasureCodingMetadata()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  ErasureCodingMetadata copyWith(void Function(ErasureCodingMetadata) updates) => super.copyWith((message) => updates(message as ErasureCodingMetadata)) as ErasureCodingMetadata;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static ErasureCodingMetadata create() => ErasureCodingMetadata._();
  ErasureCodingMetadata createEmptyInstance() => create();
  static $pb.PbList<ErasureCodingMetadata> createRepeated() => $pb.PbList<ErasureCodingMetadata>();
  @$core.pragma('dart2js:noInline')
  static ErasureCodingMetadata getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<ErasureCodingMetadata>(create);
  static ErasureCodingMetadata? _defaultInstance;

  @$pb.TagNumber(1)
  $core.List<$core.int> get mailboxId => $_getN(0);
  @$pb.TagNumber(1)
  set mailboxId($core.List<$core.int> v) { $_setBytes(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasMailboxId() => $_has(0);
  @$pb.TagNumber(1)
  void clearMailboxId() => clearField(1);

  @$pb.TagNumber(2)
  $core.List<$core.int> get originalMessageId => $_getN(1);
  @$pb.TagNumber(2)
  set originalMessageId($core.List<$core.int> v) { $_setBytes(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasOriginalMessageId() => $_has(1);
  @$pb.TagNumber(2)
  void clearOriginalMessageId() => clearField(2);

  @$pb.TagNumber(3)
  $core.int get fragmentIndex => $_getIZ(2);
  @$pb.TagNumber(3)
  set fragmentIndex($core.int v) { $_setUnsignedInt32(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasFragmentIndex() => $_has(2);
  @$pb.TagNumber(3)
  void clearFragmentIndex() => clearField(3);

  @$pb.TagNumber(4)
  $core.int get totalFragments => $_getIZ(3);
  @$pb.TagNumber(4)
  set totalFragments($core.int v) { $_setUnsignedInt32(3, v); }
  @$pb.TagNumber(4)
  $core.bool hasTotalFragments() => $_has(3);
  @$pb.TagNumber(4)
  void clearTotalFragments() => clearField(4);

  @$pb.TagNumber(5)
  $core.int get requiredFragments => $_getIZ(4);
  @$pb.TagNumber(5)
  set requiredFragments($core.int v) { $_setUnsignedInt32(4, v); }
  @$pb.TagNumber(5)
  $core.bool hasRequiredFragments() => $_has(4);
  @$pb.TagNumber(5)
  void clearRequiredFragments() => clearField(5);

  @$pb.TagNumber(6)
  $core.int get originalSize => $_getIZ(5);
  @$pb.TagNumber(6)
  set originalSize($core.int v) { $_setUnsignedInt32(5, v); }
  @$pb.TagNumber(6)
  $core.bool hasOriginalSize() => $_has(5);
  @$pb.TagNumber(6)
  void clearOriginalSize() => clearField(6);
}

class ProofOfWork extends $pb.GeneratedMessage {
  factory ProofOfWork({
    $fixnum.Int64? nonce,
    $core.int? difficulty,
    $core.List<$core.int>? hash,
  }) {
    final $result = create();
    if (nonce != null) {
      $result.nonce = nonce;
    }
    if (difficulty != null) {
      $result.difficulty = difficulty;
    }
    if (hash != null) {
      $result.hash = hash;
    }
    return $result;
  }
  ProofOfWork._() : super();
  factory ProofOfWork.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory ProofOfWork.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'ProofOfWork', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$fixnum.Int64>(1, _omitFieldNames ? '' : 'nonce', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..a<$core.int>(2, _omitFieldNames ? '' : 'difficulty', $pb.PbFieldType.OU3)
    ..a<$core.List<$core.int>>(3, _omitFieldNames ? '' : 'hash', $pb.PbFieldType.OY)
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  ProofOfWork clone() => ProofOfWork()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  ProofOfWork copyWith(void Function(ProofOfWork) updates) => super.copyWith((message) => updates(message as ProofOfWork)) as ProofOfWork;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static ProofOfWork create() => ProofOfWork._();
  ProofOfWork createEmptyInstance() => create();
  static $pb.PbList<ProofOfWork> createRepeated() => $pb.PbList<ProofOfWork>();
  @$core.pragma('dart2js:noInline')
  static ProofOfWork getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<ProofOfWork>(create);
  static ProofOfWork? _defaultInstance;

  @$pb.TagNumber(1)
  $fixnum.Int64 get nonce => $_getI64(0);
  @$pb.TagNumber(1)
  set nonce($fixnum.Int64 v) { $_setInt64(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasNonce() => $_has(0);
  @$pb.TagNumber(1)
  void clearNonce() => clearField(1);

  @$pb.TagNumber(2)
  $core.int get difficulty => $_getIZ(1);
  @$pb.TagNumber(2)
  set difficulty($core.int v) { $_setUnsignedInt32(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasDifficulty() => $_has(1);
  @$pb.TagNumber(2)
  void clearDifficulty() => clearField(2);

  @$pb.TagNumber(3)
  $core.List<$core.int> get hash => $_getN(2);
  @$pb.TagNumber(3)
  set hash($core.List<$core.int> v) { $_setBytes(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasHash() => $_has(2);
  @$pb.TagNumber(3)
  void clearHash() => clearField(3);
}

class DeliveryReceipt extends $pb.GeneratedMessage {
  factory DeliveryReceipt({
    $core.List<$core.int>? messageId,
    $fixnum.Int64? deliveredAt,
    $core.bool? withholdDeliveryStatus,
  }) {
    final $result = create();
    if (messageId != null) {
      $result.messageId = messageId;
    }
    if (deliveredAt != null) {
      $result.deliveredAt = deliveredAt;
    }
    if (withholdDeliveryStatus != null) {
      $result.withholdDeliveryStatus = withholdDeliveryStatus;
    }
    return $result;
  }
  DeliveryReceipt._() : super();
  factory DeliveryReceipt.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory DeliveryReceipt.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'DeliveryReceipt', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$core.List<$core.int>>(1, _omitFieldNames ? '' : 'messageId', $pb.PbFieldType.OY)
    ..a<$fixnum.Int64>(2, _omitFieldNames ? '' : 'deliveredAt', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..aOB(3, _omitFieldNames ? '' : 'withholdDeliveryStatus')
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  DeliveryReceipt clone() => DeliveryReceipt()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  DeliveryReceipt copyWith(void Function(DeliveryReceipt) updates) => super.copyWith((message) => updates(message as DeliveryReceipt)) as DeliveryReceipt;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static DeliveryReceipt create() => DeliveryReceipt._();
  DeliveryReceipt createEmptyInstance() => create();
  static $pb.PbList<DeliveryReceipt> createRepeated() => $pb.PbList<DeliveryReceipt>();
  @$core.pragma('dart2js:noInline')
  static DeliveryReceipt getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<DeliveryReceipt>(create);
  static DeliveryReceipt? _defaultInstance;

  @$pb.TagNumber(1)
  $core.List<$core.int> get messageId => $_getN(0);
  @$pb.TagNumber(1)
  set messageId($core.List<$core.int> v) { $_setBytes(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasMessageId() => $_has(0);
  @$pb.TagNumber(1)
  void clearMessageId() => clearField(1);

  @$pb.TagNumber(2)
  $fixnum.Int64 get deliveredAt => $_getI64(1);
  @$pb.TagNumber(2)
  set deliveredAt($fixnum.Int64 v) { $_setInt64(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasDeliveredAt() => $_has(1);
  @$pb.TagNumber(2)
  void clearDeliveredAt() => clearField(2);

  /// §14.7.4: receiver withholds its delivery status from the sender's UI.
  /// Encoded as "withhold", not "disclose", on purpose: proto3 scalars default
  /// to false when absent, so a receipt from a node that predates this field
  /// (or any future encoder that omits it) means "disclose" — the behaviour
  /// that was in place before the flag existed. The inverse naming would turn
  /// every legacy receipt into a suppressed status.
  @$pb.TagNumber(3)
  $core.bool get withholdDeliveryStatus => $_getBF(2);
  @$pb.TagNumber(3)
  set withholdDeliveryStatus($core.bool v) { $_setBool(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasWithholdDeliveryStatus() => $_has(2);
  @$pb.TagNumber(3)
  void clearWithholdDeliveryStatus() => clearField(3);
}

///  ── Outer Layer (NetworkPacket) — what relays see ───────────────────────
///
///  Subject of the sigs = device keypair (NOT user keypair). Application frames
///  hybrid (Ed25519+ML-DSA), infrastructure frames (DHT pings, RTT, hole punch)
///  only Ed25519 to save bandwidth — deviceMlDsaSig then empty.
class NetworkPacket extends $pb.GeneratedMessage {
  factory NetworkPacket({
    $core.int? version,
    $core.int? flags,
    $core.List<$core.int>? nextHopDeviceId,
    $core.List<$core.int>? senderDeviceId,
    $fixnum.Int64? timestampMs,
    $core.int? ttl,
    $core.int? hopCount,
    $core.List<$core.int>? networkTag,
    ProofOfWork? pow,
    $core.List<$core.int>? deviceEd25519Sig,
    $core.List<$core.int>? deviceMlDsaSig,
    PayloadType? payloadType,
    $core.List<$core.int>? payload,
  }) {
    final $result = create();
    if (version != null) {
      $result.version = version;
    }
    if (flags != null) {
      $result.flags = flags;
    }
    if (nextHopDeviceId != null) {
      $result.nextHopDeviceId = nextHopDeviceId;
    }
    if (senderDeviceId != null) {
      $result.senderDeviceId = senderDeviceId;
    }
    if (timestampMs != null) {
      $result.timestampMs = timestampMs;
    }
    if (ttl != null) {
      $result.ttl = ttl;
    }
    if (hopCount != null) {
      $result.hopCount = hopCount;
    }
    if (networkTag != null) {
      $result.networkTag = networkTag;
    }
    if (pow != null) {
      $result.pow = pow;
    }
    if (deviceEd25519Sig != null) {
      $result.deviceEd25519Sig = deviceEd25519Sig;
    }
    if (deviceMlDsaSig != null) {
      $result.deviceMlDsaSig = deviceMlDsaSig;
    }
    if (payloadType != null) {
      $result.payloadType = payloadType;
    }
    if (payload != null) {
      $result.payload = payload;
    }
    return $result;
  }
  NetworkPacket._() : super();
  factory NetworkPacket.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory NetworkPacket.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'NetworkPacket', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$core.int>(1, _omitFieldNames ? '' : 'version', $pb.PbFieldType.OU3)
    ..a<$core.int>(2, _omitFieldNames ? '' : 'flags', $pb.PbFieldType.OU3)
    ..a<$core.List<$core.int>>(3, _omitFieldNames ? '' : 'nextHopDeviceId', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(4, _omitFieldNames ? '' : 'senderDeviceId', $pb.PbFieldType.OY)
    ..a<$fixnum.Int64>(5, _omitFieldNames ? '' : 'timestampMs', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..a<$core.int>(6, _omitFieldNames ? '' : 'ttl', $pb.PbFieldType.OU3)
    ..a<$core.int>(7, _omitFieldNames ? '' : 'hopCount', $pb.PbFieldType.OU3)
    ..a<$core.List<$core.int>>(8, _omitFieldNames ? '' : 'networkTag', $pb.PbFieldType.OY)
    ..aOM<ProofOfWork>(9, _omitFieldNames ? '' : 'pow', subBuilder: ProofOfWork.create)
    ..a<$core.List<$core.int>>(10, _omitFieldNames ? '' : 'deviceEd25519Sig', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(11, _omitFieldNames ? '' : 'deviceMlDsaSig', $pb.PbFieldType.OY)
    ..e<PayloadType>(12, _omitFieldNames ? '' : 'payloadType', $pb.PbFieldType.OE, defaultOrMaker: PayloadType.PAYLOAD_APPLICATION_FRAME, valueOf: PayloadType.valueOf, enumValues: PayloadType.values)
    ..a<$core.List<$core.int>>(13, _omitFieldNames ? '' : 'payload', $pb.PbFieldType.OY)
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  NetworkPacket clone() => NetworkPacket()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  NetworkPacket copyWith(void Function(NetworkPacket) updates) => super.copyWith((message) => updates(message as NetworkPacket)) as NetworkPacket;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static NetworkPacket create() => NetworkPacket._();
  NetworkPacket createEmptyInstance() => create();
  static $pb.PbList<NetworkPacket> createRepeated() => $pb.PbList<NetworkPacket>();
  @$core.pragma('dart2js:noInline')
  static NetworkPacket getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<NetworkPacket>(create);
  static NetworkPacket? _defaultInstance;

  @$pb.TagNumber(1)
  $core.int get version => $_getIZ(0);
  @$pb.TagNumber(1)
  set version($core.int v) { $_setUnsignedInt32(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasVersion() => $_has(0);
  @$pb.TagNumber(1)
  void clearVersion() => clearField(1);

  @$pb.TagNumber(2)
  $core.int get flags => $_getIZ(1);
  @$pb.TagNumber(2)
  set flags($core.int v) { $_setUnsignedInt32(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasFlags() => $_has(1);
  @$pb.TagNumber(2)
  void clearFlags() => clearField(2);

  @$pb.TagNumber(3)
  $core.List<$core.int> get nextHopDeviceId => $_getN(2);
  @$pb.TagNumber(3)
  set nextHopDeviceId($core.List<$core.int> v) { $_setBytes(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasNextHopDeviceId() => $_has(2);
  @$pb.TagNumber(3)
  void clearNextHopDeviceId() => clearField(3);

  @$pb.TagNumber(4)
  $core.List<$core.int> get senderDeviceId => $_getN(3);
  @$pb.TagNumber(4)
  set senderDeviceId($core.List<$core.int> v) { $_setBytes(3, v); }
  @$pb.TagNumber(4)
  $core.bool hasSenderDeviceId() => $_has(3);
  @$pb.TagNumber(4)
  void clearSenderDeviceId() => clearField(4);

  @$pb.TagNumber(5)
  $fixnum.Int64 get timestampMs => $_getI64(4);
  @$pb.TagNumber(5)
  set timestampMs($fixnum.Int64 v) { $_setInt64(4, v); }
  @$pb.TagNumber(5)
  $core.bool hasTimestampMs() => $_has(4);
  @$pb.TagNumber(5)
  void clearTimestampMs() => clearField(5);

  @$pb.TagNumber(6)
  $core.int get ttl => $_getIZ(5);
  @$pb.TagNumber(6)
  set ttl($core.int v) { $_setUnsignedInt32(5, v); }
  @$pb.TagNumber(6)
  $core.bool hasTtl() => $_has(5);
  @$pb.TagNumber(6)
  void clearTtl() => clearField(6);

  @$pb.TagNumber(7)
  $core.int get hopCount => $_getIZ(6);
  @$pb.TagNumber(7)
  set hopCount($core.int v) { $_setUnsignedInt32(6, v); }
  @$pb.TagNumber(7)
  $core.bool hasHopCount() => $_has(6);
  @$pb.TagNumber(7)
  void clearHopCount() => clearField(7);

  @$pb.TagNumber(8)
  $core.List<$core.int> get networkTag => $_getN(7);
  @$pb.TagNumber(8)
  set networkTag($core.List<$core.int> v) { $_setBytes(7, v); }
  @$pb.TagNumber(8)
  $core.bool hasNetworkTag() => $_has(7);
  @$pb.TagNumber(8)
  void clearNetworkTag() => clearField(8);

  @$pb.TagNumber(9)
  ProofOfWork get pow => $_getN(8);
  @$pb.TagNumber(9)
  set pow(ProofOfWork v) { setField(9, v); }
  @$pb.TagNumber(9)
  $core.bool hasPow() => $_has(8);
  @$pb.TagNumber(9)
  void clearPow() => clearField(9);
  @$pb.TagNumber(9)
  ProofOfWork ensurePow() => $_ensure(8);

  /// Sigs (Subjekt = Device-Keypair)
  @$pb.TagNumber(10)
  $core.List<$core.int> get deviceEd25519Sig => $_getN(9);
  @$pb.TagNumber(10)
  set deviceEd25519Sig($core.List<$core.int> v) { $_setBytes(9, v); }
  @$pb.TagNumber(10)
  $core.bool hasDeviceEd25519Sig() => $_has(9);
  @$pb.TagNumber(10)
  void clearDeviceEd25519Sig() => clearField(10);

  @$pb.TagNumber(11)
  $core.List<$core.int> get deviceMlDsaSig => $_getN(10);
  @$pb.TagNumber(11)
  set deviceMlDsaSig($core.List<$core.int> v) { $_setBytes(10, v); }
  @$pb.TagNumber(11)
  $core.bool hasDeviceMlDsaSig() => $_has(10);
  @$pb.TagNumber(11)
  void clearDeviceMlDsaSig() => clearField(11);

  /// Payload-Discriminator
  @$pb.TagNumber(12)
  PayloadType get payloadType => $_getN(11);
  @$pb.TagNumber(12)
  set payloadType(PayloadType v) { setField(12, v); }
  @$pb.TagNumber(12)
  $core.bool hasPayloadType() => $_has(11);
  @$pb.TagNumber(12)
  void clearPayloadType() => clearField(12);

  @$pb.TagNumber(13)
  $core.List<$core.int> get payload => $_getN(12);
  @$pb.TagNumber(13)
  set payload($core.List<$core.int> v) { $_setBytes(12, v); }
  @$pb.TagNumber(13)
  $core.bool hasPayload() => $_has(12);
  @$pb.TagNumber(13)
  void clearPayload() => clearField(13);
}

///  ── Inner Layer (ApplicationFrame) — KEM-encrypted under recipient user PK ─
///
///  Transported in NetworkPacket.payload as KEM ciphertext via PerMessageKemEnvelope.
///  Subject of the sigs = user keypair (for end-to-end identity authentication).
class ApplicationFrame extends $pb.GeneratedMessage {
  factory ApplicationFrame({
    $core.List<$core.int>? recipientUserId,
    $core.List<$core.int>? senderUserId,
    $fixnum.Int64? timestampMs,
    $core.List<$core.int>? messageId,
    MessageType? messageType,
    $core.List<$core.int>? payload,
    $core.List<$core.int>? userEd25519Sig,
    $core.List<$core.int>? userMlDsaSig,
    $0.ContentMetadata? contentMetadata,
    $0.EditMetadata? editMetadata,
    $0.ExpiryMetadata? expiryMetadata,
    ErasureCodingMetadata? erasureMetadata,
    CompressionType? compression,
    $core.List<$core.int>? groupId,
    $fixnum.Int64? groupMembershipEpoch,
    $core.List<$core.int>? groupMembershipHash,
    $core.List<$core.int>? afterFile,
    $core.List<$core.int>? postId,
  }) {
    final $result = create();
    if (recipientUserId != null) {
      $result.recipientUserId = recipientUserId;
    }
    if (senderUserId != null) {
      $result.senderUserId = senderUserId;
    }
    if (timestampMs != null) {
      $result.timestampMs = timestampMs;
    }
    if (messageId != null) {
      $result.messageId = messageId;
    }
    if (messageType != null) {
      $result.messageType = messageType;
    }
    if (payload != null) {
      $result.payload = payload;
    }
    if (userEd25519Sig != null) {
      $result.userEd25519Sig = userEd25519Sig;
    }
    if (userMlDsaSig != null) {
      $result.userMlDsaSig = userMlDsaSig;
    }
    if (contentMetadata != null) {
      $result.contentMetadata = contentMetadata;
    }
    if (editMetadata != null) {
      $result.editMetadata = editMetadata;
    }
    if (expiryMetadata != null) {
      $result.expiryMetadata = expiryMetadata;
    }
    if (erasureMetadata != null) {
      $result.erasureMetadata = erasureMetadata;
    }
    if (compression != null) {
      $result.compression = compression;
    }
    if (groupId != null) {
      $result.groupId = groupId;
    }
    if (groupMembershipEpoch != null) {
      $result.groupMembershipEpoch = groupMembershipEpoch;
    }
    if (groupMembershipHash != null) {
      $result.groupMembershipHash = groupMembershipHash;
    }
    if (afterFile != null) {
      $result.afterFile = afterFile;
    }
    if (postId != null) {
      $result.postId = postId;
    }
    return $result;
  }
  ApplicationFrame._() : super();
  factory ApplicationFrame.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory ApplicationFrame.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'ApplicationFrame', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$core.List<$core.int>>(2, _omitFieldNames ? '' : 'recipientUserId', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(3, _omitFieldNames ? '' : 'senderUserId', $pb.PbFieldType.OY)
    ..a<$fixnum.Int64>(4, _omitFieldNames ? '' : 'timestampMs', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..a<$core.List<$core.int>>(5, _omitFieldNames ? '' : 'messageId', $pb.PbFieldType.OY)
    ..e<MessageType>(6, _omitFieldNames ? '' : 'messageType', $pb.PbFieldType.OE, defaultOrMaker: MessageType.MT_TEXT, valueOf: MessageType.valueOf, enumValues: MessageType.values)
    ..a<$core.List<$core.int>>(7, _omitFieldNames ? '' : 'payload', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(10, _omitFieldNames ? '' : 'userEd25519Sig', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(11, _omitFieldNames ? '' : 'userMlDsaSig', $pb.PbFieldType.OY)
    ..aOM<$0.ContentMetadata>(12, _omitFieldNames ? '' : 'contentMetadata', subBuilder: $0.ContentMetadata.create)
    ..aOM<$0.EditMetadata>(13, _omitFieldNames ? '' : 'editMetadata', subBuilder: $0.EditMetadata.create)
    ..aOM<$0.ExpiryMetadata>(14, _omitFieldNames ? '' : 'expiryMetadata', subBuilder: $0.ExpiryMetadata.create)
    ..aOM<ErasureCodingMetadata>(15, _omitFieldNames ? '' : 'erasureMetadata', subBuilder: ErasureCodingMetadata.create)
    ..e<CompressionType>(16, _omitFieldNames ? '' : 'compression', $pb.PbFieldType.OE, defaultOrMaker: CompressionType.NONE, valueOf: CompressionType.valueOf, enumValues: CompressionType.values)
    ..a<$core.List<$core.int>>(17, _omitFieldNames ? '' : 'groupId', $pb.PbFieldType.OY)
    ..a<$fixnum.Int64>(18, _omitFieldNames ? '' : 'groupMembershipEpoch', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..a<$core.List<$core.int>>(19, _omitFieldNames ? '' : 'groupMembershipHash', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(20, _omitFieldNames ? '' : 'afterFile', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(21, _omitFieldNames ? '' : 'postId', $pb.PbFieldType.OY)
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  ApplicationFrame clone() => ApplicationFrame()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  ApplicationFrame copyWith(void Function(ApplicationFrame) updates) => super.copyWith((message) => updates(message as ApplicationFrame)) as ApplicationFrame;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static ApplicationFrame create() => ApplicationFrame._();
  ApplicationFrame createEmptyInstance() => create();
  static $pb.PbList<ApplicationFrame> createRepeated() => $pb.PbList<ApplicationFrame>();
  @$core.pragma('dart2js:noInline')
  static ApplicationFrame getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<ApplicationFrame>(create);
  static ApplicationFrame? _defaultInstance;

  @$pb.TagNumber(2)
  $core.List<$core.int> get recipientUserId => $_getN(0);
  @$pb.TagNumber(2)
  set recipientUserId($core.List<$core.int> v) { $_setBytes(0, v); }
  @$pb.TagNumber(2)
  $core.bool hasRecipientUserId() => $_has(0);
  @$pb.TagNumber(2)
  void clearRecipientUserId() => clearField(2);

  @$pb.TagNumber(3)
  $core.List<$core.int> get senderUserId => $_getN(1);
  @$pb.TagNumber(3)
  set senderUserId($core.List<$core.int> v) { $_setBytes(1, v); }
  @$pb.TagNumber(3)
  $core.bool hasSenderUserId() => $_has(1);
  @$pb.TagNumber(3)
  void clearSenderUserId() => clearField(3);

  @$pb.TagNumber(4)
  $fixnum.Int64 get timestampMs => $_getI64(2);
  @$pb.TagNumber(4)
  set timestampMs($fixnum.Int64 v) { $_setInt64(2, v); }
  @$pb.TagNumber(4)
  $core.bool hasTimestampMs() => $_has(2);
  @$pb.TagNumber(4)
  void clearTimestampMs() => clearField(4);

  @$pb.TagNumber(5)
  $core.List<$core.int> get messageId => $_getN(3);
  @$pb.TagNumber(5)
  set messageId($core.List<$core.int> v) { $_setBytes(3, v); }
  @$pb.TagNumber(5)
  $core.bool hasMessageId() => $_has(3);
  @$pb.TagNumber(5)
  void clearMessageId() => clearField(5);

  @$pb.TagNumber(6)
  MessageType get messageType => $_getN(4);
  @$pb.TagNumber(6)
  set messageType(MessageType v) { setField(6, v); }
  @$pb.TagNumber(6)
  $core.bool hasMessageType() => $_has(4);
  @$pb.TagNumber(6)
  void clearMessageType() => clearField(6);

  @$pb.TagNumber(7)
  $core.List<$core.int> get payload => $_getN(5);
  @$pb.TagNumber(7)
  set payload($core.List<$core.int> v) { $_setBytes(5, v); }
  @$pb.TagNumber(7)
  $core.bool hasPayload() => $_has(5);
  @$pb.TagNumber(7)
  void clearPayload() => clearField(7);

  /// Sigs (Subjekt = User-Keypair) — End-to-End-Identity-Authenticity
  @$pb.TagNumber(10)
  $core.List<$core.int> get userEd25519Sig => $_getN(6);
  @$pb.TagNumber(10)
  set userEd25519Sig($core.List<$core.int> v) { $_setBytes(6, v); }
  @$pb.TagNumber(10)
  $core.bool hasUserEd25519Sig() => $_has(6);
  @$pb.TagNumber(10)
  void clearUserEd25519Sig() => clearField(10);

  @$pb.TagNumber(11)
  $core.List<$core.int> get userMlDsaSig => $_getN(7);
  @$pb.TagNumber(11)
  set userMlDsaSig($core.List<$core.int> v) { $_setBytes(7, v); }
  @$pb.TagNumber(11)
  $core.bool hasUserMlDsaSig() => $_has(7);
  @$pb.TagNumber(11)
  void clearUserMlDsaSig() => clearField(11);

  /// Optional metadata (reuse of existing sub-messages)
  @$pb.TagNumber(12)
  $0.ContentMetadata get contentMetadata => $_getN(8);
  @$pb.TagNumber(12)
  set contentMetadata($0.ContentMetadata v) { setField(12, v); }
  @$pb.TagNumber(12)
  $core.bool hasContentMetadata() => $_has(8);
  @$pb.TagNumber(12)
  void clearContentMetadata() => clearField(12);
  @$pb.TagNumber(12)
  $0.ContentMetadata ensureContentMetadata() => $_ensure(8);

  @$pb.TagNumber(13)
  $0.EditMetadata get editMetadata => $_getN(9);
  @$pb.TagNumber(13)
  set editMetadata($0.EditMetadata v) { setField(13, v); }
  @$pb.TagNumber(13)
  $core.bool hasEditMetadata() => $_has(9);
  @$pb.TagNumber(13)
  void clearEditMetadata() => clearField(13);
  @$pb.TagNumber(13)
  $0.EditMetadata ensureEditMetadata() => $_ensure(9);

  @$pb.TagNumber(14)
  $0.ExpiryMetadata get expiryMetadata => $_getN(10);
  @$pb.TagNumber(14)
  set expiryMetadata($0.ExpiryMetadata v) { setField(14, v); }
  @$pb.TagNumber(14)
  $core.bool hasExpiryMetadata() => $_has(10);
  @$pb.TagNumber(14)
  void clearExpiryMetadata() => clearField(14);
  @$pb.TagNumber(14)
  $0.ExpiryMetadata ensureExpiryMetadata() => $_ensure(10);

  @$pb.TagNumber(15)
  ErasureCodingMetadata get erasureMetadata => $_getN(11);
  @$pb.TagNumber(15)
  set erasureMetadata(ErasureCodingMetadata v) { setField(15, v); }
  @$pb.TagNumber(15)
  $core.bool hasErasureMetadata() => $_has(11);
  @$pb.TagNumber(15)
  void clearErasureMetadata() => clearField(15);
  @$pb.TagNumber(15)
  ErasureCodingMetadata ensureErasureMetadata() => $_ensure(11);

  @$pb.TagNumber(16)
  CompressionType get compression => $_getN(12);
  @$pb.TagNumber(16)
  set compression(CompressionType v) { setField(16, v); }
  @$pb.TagNumber(16)
  $core.bool hasCompression() => $_has(12);
  @$pb.TagNumber(16)
  void clearCompression() => clearField(16);

  /// Conversation routing — empty for DM; set for group/channel pairwise fan-out.
  /// Receiver dispatches to the matching group/channel conversation. Calendar/Polls
  /// payload-internal group_ids are semantically distinct (linked-event association).
  @$pb.TagNumber(17)
  $core.List<$core.int> get groupId => $_getN(13);
  @$pb.TagNumber(17)
  set groupId($core.List<$core.int> v) { $_setBytes(13, v); }
  @$pb.TagNumber(17)
  $core.bool hasGroupId() => $_has(13);
  @$pb.TagNumber(17)
  void clearGroupId() => clearField(17);

  /// GM-1 (§9.1.4): sender's local group membership state for split-view detection
  @$pb.TagNumber(18)
  $fixnum.Int64 get groupMembershipEpoch => $_getI64(14);
  @$pb.TagNumber(18)
  set groupMembershipEpoch($fixnum.Int64 v) { $_setInt64(14, v); }
  @$pb.TagNumber(18)
  $core.bool hasGroupMembershipEpoch() => $_has(14);
  @$pb.TagNumber(18)
  void clearGroupMembershipEpoch() => clearField(18);

  @$pb.TagNumber(19)
  $core.List<$core.int> get groupMembershipHash => $_getN(15);
  @$pb.TagNumber(19)
  set groupMembershipHash($core.List<$core.int> v) { $_setBytes(15, v); }
  @$pb.TagNumber(19)
  $core.bool hasGroupMembershipHash() => $_has(15);
  @$pb.TagNumber(19)
  void clearGroupMembershipHash() => clearField(19);

  /// §9.4 "Nothing overtakes a file", D-34 (S398-W5): a message that waited at
  /// the sender behind a file carries that file's identifier — the first 8
  /// bytes of the file's message identifier on this leg. Empty otherwise.
  @$pb.TagNumber(20)
  $core.List<$core.int> get afterFile => $_getN(16);
  @$pb.TagNumber(20)
  set afterFile($core.List<$core.int> v) { $_setBytes(16, v); }
  @$pb.TagNumber(20)
  $core.bool hasAfterFile() => $_has(16);
  @$pb.TagNumber(20)
  void clearAfterFile() => clearField(20);

  /// §16.2 "A group post carries one post identifier": 16 random bytes the
  /// author draws per post and carries in every leg. A reaction, a quote and
  /// a read mark name it; acknowledgement, delivery state and re-sending stay
  /// with message_id, the identifier of the leg (§9.2). Empty for everything
  /// that is not a group post.
  @$pb.TagNumber(21)
  $core.List<$core.int> get postId => $_getN(17);
  @$pb.TagNumber(21)
  set postId($core.List<$core.int> v) { $_setBytes(17, v); }
  @$pb.TagNumber(21)
  $core.bool hasPostId() => $_has(17);
  @$pb.TagNumber(21)
  void clearPostId() => clearField(21);
}

///  ── KEM header v3 (Sec H-5 v2) ──────────────────────────────────────────
///
///  Carries the ApplicationFrame ciphertext + KEM material. Sits in
///  NetworkPacket.payload (with payload_type = PAYLOAD_APPLICATION_FRAME).
class PerMessageKemEnvelope extends $pb.GeneratedMessage {
  factory PerMessageKemEnvelope({
    $core.List<$core.int>? x25519Ciphertext,
    $core.List<$core.int>? mlKemCiphertext,
    $core.List<$core.int>? aeadCiphertext,
    $core.List<$core.int>? aeadNonce,
    $core.int? version,
  }) {
    final $result = create();
    if (x25519Ciphertext != null) {
      $result.x25519Ciphertext = x25519Ciphertext;
    }
    if (mlKemCiphertext != null) {
      $result.mlKemCiphertext = mlKemCiphertext;
    }
    if (aeadCiphertext != null) {
      $result.aeadCiphertext = aeadCiphertext;
    }
    if (aeadNonce != null) {
      $result.aeadNonce = aeadNonce;
    }
    if (version != null) {
      $result.version = version;
    }
    return $result;
  }
  PerMessageKemEnvelope._() : super();
  factory PerMessageKemEnvelope.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory PerMessageKemEnvelope.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'PerMessageKemEnvelope', package: const $pb.PackageName(_omitMessageNames ? '' : 'cleona'), createEmptyInstance: create)
    ..a<$core.List<$core.int>>(1, _omitFieldNames ? '' : 'x25519Ciphertext', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(2, _omitFieldNames ? '' : 'mlKemCiphertext', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(3, _omitFieldNames ? '' : 'aeadCiphertext', $pb.PbFieldType.OY)
    ..a<$core.List<$core.int>>(4, _omitFieldNames ? '' : 'aeadNonce', $pb.PbFieldType.OY)
    ..a<$core.int>(5, _omitFieldNames ? '' : 'version', $pb.PbFieldType.OU3)
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  PerMessageKemEnvelope clone() => PerMessageKemEnvelope()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  PerMessageKemEnvelope copyWith(void Function(PerMessageKemEnvelope) updates) => super.copyWith((message) => updates(message as PerMessageKemEnvelope)) as PerMessageKemEnvelope;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static PerMessageKemEnvelope create() => PerMessageKemEnvelope._();
  PerMessageKemEnvelope createEmptyInstance() => create();
  static $pb.PbList<PerMessageKemEnvelope> createRepeated() => $pb.PbList<PerMessageKemEnvelope>();
  @$core.pragma('dart2js:noInline')
  static PerMessageKemEnvelope getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<PerMessageKemEnvelope>(create);
  static PerMessageKemEnvelope? _defaultInstance;

  @$pb.TagNumber(1)
  $core.List<$core.int> get x25519Ciphertext => $_getN(0);
  @$pb.TagNumber(1)
  set x25519Ciphertext($core.List<$core.int> v) { $_setBytes(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasX25519Ciphertext() => $_has(0);
  @$pb.TagNumber(1)
  void clearX25519Ciphertext() => clearField(1);

  @$pb.TagNumber(2)
  $core.List<$core.int> get mlKemCiphertext => $_getN(1);
  @$pb.TagNumber(2)
  set mlKemCiphertext($core.List<$core.int> v) { $_setBytes(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasMlKemCiphertext() => $_has(1);
  @$pb.TagNumber(2)
  void clearMlKemCiphertext() => clearField(2);

  @$pb.TagNumber(3)
  $core.List<$core.int> get aeadCiphertext => $_getN(2);
  @$pb.TagNumber(3)
  set aeadCiphertext($core.List<$core.int> v) { $_setBytes(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasAeadCiphertext() => $_has(2);
  @$pb.TagNumber(3)
  void clearAeadCiphertext() => clearField(3);

  /// [S368: the addition -- OR InfrastructureFrameV3 -- is dropped, the type no longer exists]
  @$pb.TagNumber(4)
  $core.List<$core.int> get aeadNonce => $_getN(3);
  @$pb.TagNumber(4)
  set aeadNonce($core.List<$core.int> v) { $_setBytes(3, v); }
  @$pb.TagNumber(4)
  $core.bool hasAeadNonce() => $_has(3);
  @$pb.TagNumber(4)
  void clearAeadNonce() => clearField(4);

  @$pb.TagNumber(5)
  $core.int get version => $_getIZ(4);
  @$pb.TagNumber(5)
  set version($core.int v) { $_setUnsignedInt32(4, v); }
  @$pb.TagNumber(5)
  $core.bool hasVersion() => $_has(4);
  @$pb.TagNumber(5)
  void clearVersion() => clearField(5);
}


const _omitFieldNames = $core.bool.fromEnvironment('protobuf.omit_field_names');
const _omitMessageNames = $core.bool.fromEnvironment('protobuf.omit_message_names');
