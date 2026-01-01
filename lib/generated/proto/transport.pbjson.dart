//
//  Generated code. Do not modify.
//  source: transport.proto
//
// @dart = 2.12

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_final_fields
// ignore_for_file: unnecessary_import, unnecessary_this, unused_import

import 'dart:convert' as $convert;
import 'dart:core' as $core;
import 'dart:typed_data' as $typed_data;

@$core.Deprecated('Use compressionTypeDescriptor instead')
const CompressionType$json = {
  '1': 'CompressionType',
  '2': [
    {'1': 'NONE', '2': 0},
    {'1': 'ZSTD', '2': 1},
  ],
};

/// Descriptor for `CompressionType`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List compressionTypeDescriptor = $convert.base64Decode(
    'Cg9Db21wcmVzc2lvblR5cGUSCAoETk9ORRAAEggKBFpTVEQQAQ==');

@$core.Deprecated('Use payloadTypeDescriptor instead')
const PayloadType$json = {
  '1': 'PayloadType',
  '2': [
    {'1': 'PAYLOAD_APPLICATION_FRAME', '2': 0},
    {'1': 'PAYLOAD_ONION_LAYER', '2': 1},
  ],
  '4': [
    {'1': 2, '2': 2},
    {'1': 3, '2': 3},
  ],
  '5': ['PAYLOAD_INFRASTRUCTURE_FRAME', 'PAYLOAD_BOOTSTRAP_INFRASTRUCTURE_FRAME'],
};

/// Descriptor for `PayloadType`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List payloadTypeDescriptor = $convert.base64Decode(
    'CgtQYXlsb2FkVHlwZRIdChlQQVlMT0FEX0FQUExJQ0FUSU9OX0ZSQU1FEAASFwoTUEFZTE9BRF'
    '9PTklPTl9MQVlFUhABIgQIAhACIgQIAxADKhxQQVlMT0FEX0lORlJBU1RSVUNUVVJFX0ZSQU1F'
    'KiZQQVlMT0FEX0JPT1RTVFJBUF9JTkZSQVNUUlVDVFVSRV9GUkFNRQ==');

@$core.Deprecated('Use messageTypeDescriptor instead')
const MessageType$json = {
  '1': 'MessageType',
  '2': [
    {'1': 'MT_TEXT', '2': 0},
    {'1': 'MT_MEDIA_INLINE', '2': 1},
    {'1': 'MT_MEDIA_ANNOUNCE', '2': 2},
    {'1': 'MT_MEDIA_REQUEST', '2': 3},
    {'1': 'MT_MEDIA_CHUNK', '2': 4},
    {'1': 'MT_MEDIA_REJECT', '2': 6},
    {'1': 'MT_REACTION', '2': 7},
    {'1': 'MT_REPLY', '2': 8},
    {'1': 'MT_EDIT', '2': 9},
    {'1': 'MT_DELETE', '2': 10},
    {'1': 'MT_MEDIA_STREAM_REQUEST', '2': 11},
    {'1': 'MT_MEDIA_STREAM_OFFER', '2': 12},
    {'1': 'MT_MEDIA_HOLDERS', '2': 13},
    {'1': 'MT_MEDIA_ABORT', '2': 14},
    {'1': 'MT_TYPING_INDICATOR', '2': 15},
    {'1': 'MT_READ_RECEIPT', '2': 16},
    {'1': 'MT_DELIVERY_RECEIPT', '2': 17},
    {'1': 'MT_CATCH_UP', '2': 18},
    {'1': 'MT_VOICE_MESSAGE', '2': 22},
    {'1': 'MT_IDENTITY_DELETED', '2': 32},
    {'1': 'MT_PROFILE_UPDATE', '2': 33},
    {'1': 'MT_KEY_ROTATION_BROADCAST', '2': 34},
    {'1': 'MT_KEY_ROTATION_ACK', '2': 38},
    {'1': 'MT_CONTACT_REQUEST', '2': 40},
    {'1': 'MT_CONTACT_REQUEST_RESPONSE', '2': 41},
    {'1': 'MT_GROUP_CREATE', '2': 50},
    {'1': 'MT_GROUP_INVITE', '2': 51},
    {'1': 'MT_GROUP_LEAVE', '2': 52},
    {'1': 'MT_GROUP_KEY_UPDATE', '2': 53},
    {'1': 'MT_GROUP_MEMBERSHIP_RESYNC_REQUEST', '2': 54},
    {'1': 'MT_GROUP_JOIN', '2': 55},
    {'1': 'MT_CHANNEL_CREATE', '2': 60},
    {'1': 'MT_CHANNEL_POST', '2': 61},
    {'1': 'MT_CHANNEL_INVITE', '2': 62},
    {'1': 'MT_CHANNEL_LEAVE', '2': 63},
    {'1': 'MT_CHANNEL_ROLE_UPDATE', '2': 64},
    {'1': 'MT_CALL_MISSED', '2': 69},
    {'1': 'MT_CALL_INVITE', '2': 70},
    {'1': 'MT_CALL_ANSWER', '2': 71},
    {'1': 'MT_CALL_REJECT', '2': 72},
    {'1': 'MT_CALL_HANGUP', '2': 73},
    {'1': 'MT_ICE_CANDIDATE', '2': 74},
    {'1': 'MT_CALL_REJOIN', '2': 75},
    {'1': 'MT_CALL_AUDIO', '2': 76},
    {'1': 'MT_CALL_VIDEO', '2': 77},
    {'1': 'MT_CALL_GROUP_AUDIO', '2': 78},
    {'1': 'MT_CALL_GROUP_VIDEO', '2': 79},
    {'1': 'MT_CALL_GROUP_LEAVE', '2': 80},
    {'1': 'MT_CALL_RTT_PING', '2': 82},
    {'1': 'MT_CALL_RTT_PONG', '2': 83},
    {'1': 'MT_CALL_TREE_UPDATE', '2': 84},
    {'1': 'MT_CALL_KEYFRAME_REQUEST', '2': 85},
    {'1': 'MT_CALL_GROUP_SENDER_KEY', '2': 86},
    {'1': 'MT_CALL_MEDIA_STATE', '2': 87},
    {'1': 'MT_CALL_CANCEL_OTHERS', '2': 88},
    {'1': 'MT_CALL_RING_ACK', '2': 89},
    {'1': 'MT_CHANNEL_INDEX_EXCHANGE', '2': 90},
    {'1': 'MT_CHANNEL_JOIN_REQUEST', '2': 91},
    {'1': 'MT_CHANNEL_REPORT', '2': 92},
    {'1': 'MT_CHANNEL_REACTION_TOTALS', '2': 93},
    {'1': 'MT_CHANNEL_REACTION_HANDOVER', '2': 94},
    {'1': 'MT_CHANNEL_MEMBERS_CHANGE', '2': 95},
    {'1': 'MT_CAPABILITY_NOTICE', '2': 96},
    {'1': 'MT_SHARED_KEY', '2': 97},
    {'1': 'MT_SHARED_KEY_AUTHOR', '2': 98},
    {'1': 'MT_GROUP_MEMBERS_CHANGE', '2': 99},
    {'1': 'MT_CHAT_CONFIG_UPDATE', '2': 140},
    {'1': 'MT_CHAT_CONFIG_RESPONSE', '2': 141},
    {'1': 'MT_TWIN_SYNC', '2': 180},
    {'1': 'MT_DEVICE_REVOCATION', '2': 183},
    {'1': 'MT_ROTATION_REJECTION_ALERT', '2': 184},
    {'1': 'MT_DEVICE_SET_ANNOUNCE', '2': 185},
    {'1': 'MT_CALENDAR_INVITE', '2': 190},
    {'1': 'MT_CALENDAR_RSVP', '2': 191},
    {'1': 'MT_CALENDAR_UPDATE', '2': 192},
    {'1': 'MT_CALENDAR_DELETE', '2': 193},
    {'1': 'MT_CALENDAR_COPY_WRITE', '2': 196},
    {'1': 'MT_CALENDAR_COPY_DELETE', '2': 197},
    {'1': 'MT_POLL_CREATE', '2': 200},
    {'1': 'MT_POLL_VOTE', '2': 201},
    {'1': 'MT_POLL_VOTE_ANONYMOUS', '2': 202},
    {'1': 'MT_POLL_UPDATE', '2': 203},
    {'1': 'MT_POLL_SNAPSHOT', '2': 204},
    {'1': 'MT_POLL_REVOKE', '2': 205},
    {'1': 'MT_WHITEBOARD_STROKE', '2': 210},
    {'1': 'MT_WHITEBOARD_PAGE', '2': 211},
    {'1': 'MT_FILE_EXCHANGE', '2': 212},
    {'1': 'MT_CLIPBOARD_EXCHANGE', '2': 213},
    {'1': 'MT_SCREEN_SHARE_FRAME', '2': 214},
    {'1': 'MT_CALL_CHAT', '2': 215},
    {'1': 'MT_REMOTE_CONTROL_INPUT', '2': 216},
    {'1': 'MT_CHANNEL_ADMIN_PSEUDONYM', '2': 217},
    {'1': 'MT_PRIVATE_DOOR', '2': 218},
    {'1': 'MT_PRIVATE_WEBRTC_DOOR', '2': 219},
  ],
  '4': [
    {'1': 30, '2': 30},
    {'1': 31, '2': 31},
    {'1': 35, '2': 35},
    {'1': 36, '2': 36},
    {'1': 37, '2': 37},
    {'1': 65, '2': 65},
    {'1': 66, '2': 66},
    {'1': 67, '2': 67},
    {'1': 68, '2': 68},
    {'1': 81, '2': 81},
    {'1': 100, '2': 100},
    {'1': 101, '2': 101},
    {'1': 102, '2': 102},
    {'1': 103, '2': 103},
    {'1': 104, '2': 104},
    {'1': 110, '2': 110},
    {'1': 111, '2': 111},
    {'1': 112, '2': 112},
    {'1': 113, '2': 113},
    {'1': 114, '2': 114},
    {'1': 115, '2': 115},
    {'1': 116, '2': 116},
    {'1': 117, '2': 117},
    {'1': 120, '2': 120},
    {'1': 121, '2': 121},
    {'1': 122, '2': 122},
    {'1': 123, '2': 123},
    {'1': 124, '2': 124},
    {'1': 130, '2': 130},
    {'1': 131, '2': 131},
    {'1': 132, '2': 132},
    {'1': 133, '2': 133},
    {'1': 150, '2': 150},
    {'1': 151, '2': 151},
    {'1': 152, '2': 152},
    {'1': 153, '2': 153},
    {'1': 154, '2': 154},
    {'1': 160, '2': 160},
    {'1': 161, '2': 161},
    {'1': 162, '2': 162},
    {'1': 163, '2': 163},
    {'1': 170, '2': 170},
    {'1': 171, '2': 171},
    {'1': 172, '2': 172},
    {'1': 173, '2': 173},
    {'1': 174, '2': 174},
    {'1': 175, '2': 175},
    {'1': 176, '2': 176},
    {'1': 177, '2': 177},
    {'1': 178, '2': 178},
    {'1': 181, '2': 181},
    {'1': 182, '2': 182},
    {'1': 194, '2': 194},
    {'1': 195, '2': 195},
    {'1': 220, '2': 220},
    {'1': 221, '2': 221},
    {'1': 222, '2': 222},
    {'1': 223, '2': 223},
    {'1': 224, '2': 224},
    {'1': 225, '2': 225},
    {'1': 226, '2': 226},
    {'1': 230, '2': 230},
    {'1': 231, '2': 231},
    {'1': 232, '2': 232},
    {'1': 233, '2': 233},
    {'1': 5, '2': 5},
  ],
  '5': ['MT_RESTORE_BROADCAST', 'MT_RESTORE_RESPONSE', 'MT_GUARDIAN_SHARE_STORE', 'MT_GUARDIAN_RESTORE_REQUEST', 'MT_GUARDIAN_RESTORE_RESPONSE', 'MT_CHANNEL_BAD_BADGE_REPORT', 'MT_CHANNEL_JURY_VOTE', 'MT_CHANNEL_MOD_DECISION', 'MT_CHANNEL_SUBSCRIBE_PROBE', 'MT_PEER_LIST_PUSH', 'MT_PEER_LIST_SUMMARY', 'MT_PEER_LIST_WANT', 'MT_PEER_KEY_REQUEST', 'MT_PEER_KEY_RESPONSE', 'MT_DHT_PING', 'MT_DHT_PONG', 'MT_DHT_FIND_NODE', 'MT_DHT_FIND_NODE_RESPONSE', 'MT_DHT_STORE', 'MT_DHT_STORE_RESPONSE', 'MT_DHT_FIND_VALUE', 'MT_DHT_FIND_VALUE_RESPONSE', 'MT_FRAGMENT_STORE', 'MT_FRAGMENT_STORE_ACK', 'MT_FRAGMENT_RETRIEVE', 'MT_FRAGMENT_RETRIEVE_RESPONSE', 'MT_FRAGMENT_DELETE', 'MT_PEER_STORE', 'MT_PEER_STORE_ACK', 'MT_PEER_RETRIEVE', 'MT_PEER_RETRIEVE_RESPONSE', 'MT_ROUTE_UPDATE', 'MT_REACHABILITY_QUERY', 'MT_REACHABILITY_RESPONSE', 'MT_RELAY_FORWARD', 'MT_RELAY_ACK', 'MT_HOLE_PUNCH_REQUEST', 'MT_HOLE_PUNCH_NOTIFY', 'MT_HOLE_PUNCH_PING', 'MT_HOLE_PUNCH_PONG', 'MT_IDENTITY_AUTH_PUBLISH', 'MT_IDENTITY_AUTH_RETRIEVE', 'MT_IDENTITY_AUTH_RESPONSE', 'MT_IDENTITY_LIVE_PUBLISH', 'MT_IDENTITY_LIVE_RETRIEVE', 'MT_IDENTITY_LIVE_RESPONSE', 'MT_IDENTITY_KEM_PUBLISH', 'MT_IDENTITY_KEM_RETRIEVE', 'MT_IDENTITY_KEM_RESPONSE', 'MT_DEVICE_PAIR_REQUEST', 'MT_DEVICE_PAIR_APPROVE', 'MT_FREE_BUSY_REQUEST', 'MT_FREE_BUSY_RESPONSE', 'MT_DEVICE_KEM_REQUEST', 'MT_DEVICE_KEM_OFFER', 'MT_FIRST_CR_STORE', 'MT_FIRST_CR_STORE_ACK', 'MT_FIRST_CR_DELIVER', 'MT_POLL_ANON_SUBMIT', 'MT_POLL_ANON_SUBMIT_ACK', 'MT_SYSCHAN_DIGEST', 'MT_SYSCHAN_SUMMARY', 'MT_SYSCHAN_WANT', 'MT_SYSCHAN_PUSH', 'MT_MEDIA_COMPLETE'],
};

/// Descriptor for `MessageType`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List messageTypeDescriptor = $convert.base64Decode(
    'CgtNZXNzYWdlVHlwZRILCgdNVF9URVhUEAASEwoPTVRfTUVESUFfSU5MSU5FEAESFQoRTVRfTU'
    'VESUFfQU5OT1VOQ0UQAhIUChBNVF9NRURJQV9SRVFVRVNUEAMSEgoOTVRfTUVESUFfQ0hVTksQ'
    'BBITCg9NVF9NRURJQV9SRUpFQ1QQBhIPCgtNVF9SRUFDVElPThAHEgwKCE1UX1JFUExZEAgSCw'
    'oHTVRfRURJVBAJEg0KCU1UX0RFTEVURRAKEhsKF01UX01FRElBX1NUUkVBTV9SRVFVRVNUEAsS'
    'GQoVTVRfTUVESUFfU1RSRUFNX09GRkVSEAwSFAoQTVRfTUVESUFfSE9MREVSUxANEhIKDk1UX0'
    '1FRElBX0FCT1JUEA4SFwoTTVRfVFlQSU5HX0lORElDQVRPUhAPEhMKD01UX1JFQURfUkVDRUlQ'
    'VBAQEhcKE01UX0RFTElWRVJZX1JFQ0VJUFQQERIPCgtNVF9DQVRDSF9VUBASEhQKEE1UX1ZPSU'
    'NFX01FU1NBR0UQFhIXChNNVF9JREVOVElUWV9ERUxFVEVEECASFQoRTVRfUFJPRklMRV9VUERB'
    'VEUQIRIdChlNVF9LRVlfUk9UQVRJT05fQlJPQURDQVNUECISFwoTTVRfS0VZX1JPVEFUSU9OX0'
    'FDSxAmEhYKEk1UX0NPTlRBQ1RfUkVRVUVTVBAoEh8KG01UX0NPTlRBQ1RfUkVRVUVTVF9SRVNQ'
    'T05TRRApEhMKD01UX0dST1VQX0NSRUFURRAyEhMKD01UX0dST1VQX0lOVklURRAzEhIKDk1UX0'
    'dST1VQX0xFQVZFEDQSFwoTTVRfR1JPVVBfS0VZX1VQREFURRA1EiYKIk1UX0dST1VQX01FTUJF'
    'UlNISVBfUkVTWU5DX1JFUVVFU1QQNhIRCg1NVF9HUk9VUF9KT0lOEDcSFQoRTVRfQ0hBTk5FTF'
    '9DUkVBVEUQPBITCg9NVF9DSEFOTkVMX1BPU1QQPRIVChFNVF9DSEFOTkVMX0lOVklURRA+EhQK'
    'EE1UX0NIQU5ORUxfTEVBVkUQPxIaChZNVF9DSEFOTkVMX1JPTEVfVVBEQVRFEEASEgoOTVRfQ0'
    'FMTF9NSVNTRUQQRRISCg5NVF9DQUxMX0lOVklURRBGEhIKDk1UX0NBTExfQU5TV0VSEEcSEgoO'
    'TVRfQ0FMTF9SRUpFQ1QQSBISCg5NVF9DQUxMX0hBTkdVUBBJEhQKEE1UX0lDRV9DQU5ESURBVE'
    'UQShISCg5NVF9DQUxMX1JFSk9JThBLEhEKDU1UX0NBTExfQVVESU8QTBIRCg1NVF9DQUxMX1ZJ'
    'REVPEE0SFwoTTVRfQ0FMTF9HUk9VUF9BVURJTxBOEhcKE01UX0NBTExfR1JPVVBfVklERU8QTx'
    'IXChNNVF9DQUxMX0dST1VQX0xFQVZFEFASFAoQTVRfQ0FMTF9SVFRfUElORxBSEhQKEE1UX0NB'
    'TExfUlRUX1BPTkcQUxIXChNNVF9DQUxMX1RSRUVfVVBEQVRFEFQSHAoYTVRfQ0FMTF9LRVlGUk'
    'FNRV9SRVFVRVNUEFUSHAoYTVRfQ0FMTF9HUk9VUF9TRU5ERVJfS0VZEFYSFwoTTVRfQ0FMTF9N'
    'RURJQV9TVEFURRBXEhkKFU1UX0NBTExfQ0FOQ0VMX09USEVSUxBYEhQKEE1UX0NBTExfUklOR1'
    '9BQ0sQWRIdChlNVF9DSEFOTkVMX0lOREVYX0VYQ0hBTkdFEFoSGwoXTVRfQ0hBTk5FTF9KT0lO'
    'X1JFUVVFU1QQWxIVChFNVF9DSEFOTkVMX1JFUE9SVBBcEh4KGk1UX0NIQU5ORUxfUkVBQ1RJT0'
    '5fVE9UQUxTEF0SIAocTVRfQ0hBTk5FTF9SRUFDVElPTl9IQU5ET1ZFUhBeEh0KGU1UX0NIQU5O'
    'RUxfTUVNQkVSU19DSEFOR0UQXxIYChRNVF9DQVBBQklMSVRZX05PVElDRRBgEhEKDU1UX1NIQV'
    'JFRF9LRVkQYRIYChRNVF9TSEFSRURfS0VZX0FVVEhPUhBiEhsKF01UX0dST1VQX01FTUJFUlNf'
    'Q0hBTkdFEGMSGgoVTVRfQ0hBVF9DT05GSUdfVVBEQVRFEIwBEhwKF01UX0NIQVRfQ09ORklHX1'
    'JFU1BPTlNFEI0BEhEKDE1UX1RXSU5fU1lOQxC0ARIZChRNVF9ERVZJQ0VfUkVWT0NBVElPThC3'
    'ARIgChtNVF9ST1RBVElPTl9SRUpFQ1RJT05fQUxFUlQQuAESGwoWTVRfREVWSUNFX1NFVF9BTk'
    '5PVU5DRRC5ARIXChJNVF9DQUxFTkRBUl9JTlZJVEUQvgESFQoQTVRfQ0FMRU5EQVJfUlNWUBC/'
    'ARIXChJNVF9DQUxFTkRBUl9VUERBVEUQwAESFwoSTVRfQ0FMRU5EQVJfREVMRVRFEMEBEhsKFk'
    '1UX0NBTEVOREFSX0NPUFlfV1JJVEUQxAESHAoXTVRfQ0FMRU5EQVJfQ09QWV9ERUxFVEUQxQES'
    'EwoOTVRfUE9MTF9DUkVBVEUQyAESEQoMTVRfUE9MTF9WT1RFEMkBEhsKFk1UX1BPTExfVk9URV'
    '9BTk9OWU1PVVMQygESEwoOTVRfUE9MTF9VUERBVEUQywESFQoQTVRfUE9MTF9TTkFQU0hPVBDM'
    'ARITCg5NVF9QT0xMX1JFVk9LRRDNARIZChRNVF9XSElURUJPQVJEX1NUUk9LRRDSARIXChJNVF'
    '9XSElURUJPQVJEX1BBR0UQ0wESFQoQTVRfRklMRV9FWENIQU5HRRDUARIaChVNVF9DTElQQk9B'
    'UkRfRVhDSEFOR0UQ1QESGgoVTVRfU0NSRUVOX1NIQVJFX0ZSQU1FENYBEhEKDE1UX0NBTExfQ0'
    'hBVBDXARIcChdNVF9SRU1PVEVfQ09OVFJPTF9JTlBVVBDYARIfChpNVF9DSEFOTkVMX0FETUlO'
    'X1BTRVVET05ZTRDZARIUCg9NVF9QUklWQVRFX0RPT1IQ2gESGwoWTVRfUFJJVkFURV9XRUJSVE'
    'NfRE9PUhDbASIECB4QHiIECB8QHyIECCMQIyIECCQQJCIECCUQJSIECEEQQSIECEIQQiIECEMQ'
    'QyIECEQQRCIECFEQUSIECGQQZCIECGUQZSIECGYQZiIECGcQZyIECGgQaCIECG4QbiIECG8Qby'
    'IECHAQcCIECHEQcSIECHIQciIECHMQcyIECHQQdCIECHUQdSIECHgQeCIECHkQeSIECHoQeiIE'
    'CHsQeyIECHwQfCIGCIIBEIIBIgYIgwEQgwEiBgiEARCEASIGCIUBEIUBIgYIlgEQlgEiBgiXAR'
    'CXASIGCJgBEJgBIgYImQEQmQEiBgiaARCaASIGCKABEKABIgYIoQEQoQEiBgiiARCiASIGCKMB'
    'EKMBIgYIqgEQqgEiBgirARCrASIGCKwBEKwBIgYIrQEQrQEiBgiuARCuASIGCK8BEK8BIgYIsA'
    'EQsAEiBgixARCxASIGCLIBELIBIgYItQEQtQEiBgi2ARC2ASIGCMIBEMIBIgYIwwEQwwEiBgjc'
    'ARDcASIGCN0BEN0BIgYI3gEQ3gEiBgjfARDfASIGCOABEOABIgYI4QEQ4QEiBgjiARDiASIGCO'
    'YBEOYBIgYI5wEQ5wEiBgjoARDoASIGCOkBEOkBIgQIBRAFKhRNVF9SRVNUT1JFX0JST0FEQ0FT'
    'VCoTTVRfUkVTVE9SRV9SRVNQT05TRSoXTVRfR1VBUkRJQU5fU0hBUkVfU1RPUkUqG01UX0dVQV'
    'JESUFOX1JFU1RPUkVfUkVRVUVTVCocTVRfR1VBUkRJQU5fUkVTVE9SRV9SRVNQT05TRSobTVRf'
    'Q0hBTk5FTF9CQURfQkFER0VfUkVQT1JUKhRNVF9DSEFOTkVMX0pVUllfVk9URSoXTVRfQ0hBTk'
    '5FTF9NT0RfREVDSVNJT04qGk1UX0NIQU5ORUxfU1VCU0NSSUJFX1BST0JFKhFNVF9QRUVSX0xJ'
    'U1RfUFVTSCoUTVRfUEVFUl9MSVNUX1NVTU1BUlkqEU1UX1BFRVJfTElTVF9XQU5UKhNNVF9QRU'
    'VSX0tFWV9SRVFVRVNUKhRNVF9QRUVSX0tFWV9SRVNQT05TRSoLTVRfREhUX1BJTkcqC01UX0RI'
    'VF9QT05HKhBNVF9ESFRfRklORF9OT0RFKhlNVF9ESFRfRklORF9OT0RFX1JFU1BPTlNFKgxNVF'
    '9ESFRfU1RPUkUqFU1UX0RIVF9TVE9SRV9SRVNQT05TRSoRTVRfREhUX0ZJTkRfVkFMVUUqGk1U'
    'X0RIVF9GSU5EX1ZBTFVFX1JFU1BPTlNFKhFNVF9GUkFHTUVOVF9TVE9SRSoVTVRfRlJBR01FTl'
    'RfU1RPUkVfQUNLKhRNVF9GUkFHTUVOVF9SRVRSSUVWRSodTVRfRlJBR01FTlRfUkVUUklFVkVf'
    'UkVTUE9OU0UqEk1UX0ZSQUdNRU5UX0RFTEVURSoNTVRfUEVFUl9TVE9SRSoRTVRfUEVFUl9TVE'
    '9SRV9BQ0sqEE1UX1BFRVJfUkVUUklFVkUqGU1UX1BFRVJfUkVUUklFVkVfUkVTUE9OU0UqD01U'
    'X1JPVVRFX1VQREFURSoVTVRfUkVBQ0hBQklMSVRZX1FVRVJZKhhNVF9SRUFDSEFCSUxJVFlfUk'
    'VTUE9OU0UqEE1UX1JFTEFZX0ZPUldBUkQqDE1UX1JFTEFZX0FDSyoVTVRfSE9MRV9QVU5DSF9S'
    'RVFVRVNUKhRNVF9IT0xFX1BVTkNIX05PVElGWSoSTVRfSE9MRV9QVU5DSF9QSU5HKhJNVF9IT0'
    'xFX1BVTkNIX1BPTkcqGE1UX0lERU5USVRZX0FVVEhfUFVCTElTSCoZTVRfSURFTlRJVFlfQVVU'
    'SF9SRVRSSUVWRSoZTVRfSURFTlRJVFlfQVVUSF9SRVNQT05TRSoYTVRfSURFTlRJVFlfTElWRV'
    '9QVUJMSVNIKhlNVF9JREVOVElUWV9MSVZFX1JFVFJJRVZFKhlNVF9JREVOVElUWV9MSVZFX1JF'
    'U1BPTlNFKhdNVF9JREVOVElUWV9LRU1fUFVCTElTSCoYTVRfSURFTlRJVFlfS0VNX1JFVFJJRV'
    'ZFKhhNVF9JREVOVElUWV9LRU1fUkVTUE9OU0UqFk1UX0RFVklDRV9QQUlSX1JFUVVFU1QqFk1U'
    'X0RFVklDRV9QQUlSX0FQUFJPVkUqFE1UX0ZSRUVfQlVTWV9SRVFVRVNUKhVNVF9GUkVFX0JVU1'
    'lfUkVTUE9OU0UqFU1UX0RFVklDRV9LRU1fUkVRVUVTVCoTTVRfREVWSUNFX0tFTV9PRkZFUioR'
    'TVRfRklSU1RfQ1JfU1RPUkUqFU1UX0ZJUlNUX0NSX1NUT1JFX0FDSyoTTVRfRklSU1RfQ1JfRE'
    'VMSVZFUioTTVRfUE9MTF9BTk9OX1NVQk1JVCoXTVRfUE9MTF9BTk9OX1NVQk1JVF9BQ0sqEU1U'
    'X1NZU0NIQU5fRElHRVNUKhJNVF9TWVNDSEFOX1NVTU1BUlkqD01UX1NZU0NIQU5fV0FOVCoPTV'
    'RfU1lTQ0hBTl9QVVNIKhFNVF9NRURJQV9DT01QTEVURQ==');

@$core.Deprecated('Use erasureCodingMetadataDescriptor instead')
const ErasureCodingMetadata$json = {
  '1': 'ErasureCodingMetadata',
  '2': [
    {'1': 'mailbox_id', '3': 1, '4': 1, '5': 12, '10': 'mailboxId'},
    {'1': 'original_message_id', '3': 2, '4': 1, '5': 12, '10': 'originalMessageId'},
    {'1': 'fragment_index', '3': 3, '4': 1, '5': 13, '10': 'fragmentIndex'},
    {'1': 'total_fragments', '3': 4, '4': 1, '5': 13, '10': 'totalFragments'},
    {'1': 'required_fragments', '3': 5, '4': 1, '5': 13, '10': 'requiredFragments'},
    {'1': 'original_size', '3': 6, '4': 1, '5': 13, '10': 'originalSize'},
  ],
};

/// Descriptor for `ErasureCodingMetadata`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List erasureCodingMetadataDescriptor = $convert.base64Decode(
    'ChVFcmFzdXJlQ29kaW5nTWV0YWRhdGESHQoKbWFpbGJveF9pZBgBIAEoDFIJbWFpbGJveElkEi'
    '4KE29yaWdpbmFsX21lc3NhZ2VfaWQYAiABKAxSEW9yaWdpbmFsTWVzc2FnZUlkEiUKDmZyYWdt'
    'ZW50X2luZGV4GAMgASgNUg1mcmFnbWVudEluZGV4EicKD3RvdGFsX2ZyYWdtZW50cxgEIAEoDV'
    'IOdG90YWxGcmFnbWVudHMSLQoScmVxdWlyZWRfZnJhZ21lbnRzGAUgASgNUhFyZXF1aXJlZEZy'
    'YWdtZW50cxIjCg1vcmlnaW5hbF9zaXplGAYgASgNUgxvcmlnaW5hbFNpemU=');

@$core.Deprecated('Use proofOfWorkDescriptor instead')
const ProofOfWork$json = {
  '1': 'ProofOfWork',
  '2': [
    {'1': 'nonce', '3': 1, '4': 1, '5': 4, '10': 'nonce'},
    {'1': 'difficulty', '3': 2, '4': 1, '5': 13, '10': 'difficulty'},
    {'1': 'hash', '3': 3, '4': 1, '5': 12, '10': 'hash'},
  ],
};

/// Descriptor for `ProofOfWork`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List proofOfWorkDescriptor = $convert.base64Decode(
    'CgtQcm9vZk9mV29yaxIUCgVub25jZRgBIAEoBFIFbm9uY2USHgoKZGlmZmljdWx0eRgCIAEoDV'
    'IKZGlmZmljdWx0eRISCgRoYXNoGAMgASgMUgRoYXNo');

@$core.Deprecated('Use deliveryReceiptDescriptor instead')
const DeliveryReceipt$json = {
  '1': 'DeliveryReceipt',
  '2': [
    {'1': 'message_id', '3': 1, '4': 1, '5': 12, '10': 'messageId'},
    {'1': 'delivered_at', '3': 2, '4': 1, '5': 4, '10': 'deliveredAt'},
    {'1': 'withhold_delivery_status', '3': 3, '4': 1, '5': 8, '10': 'withholdDeliveryStatus'},
  ],
};

/// Descriptor for `DeliveryReceipt`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List deliveryReceiptDescriptor = $convert.base64Decode(
    'Cg9EZWxpdmVyeVJlY2VpcHQSHQoKbWVzc2FnZV9pZBgBIAEoDFIJbWVzc2FnZUlkEiEKDGRlbG'
    'l2ZXJlZF9hdBgCIAEoBFILZGVsaXZlcmVkQXQSOAoYd2l0aGhvbGRfZGVsaXZlcnlfc3RhdHVz'
    'GAMgASgIUhZ3aXRoaG9sZERlbGl2ZXJ5U3RhdHVz');

@$core.Deprecated('Use networkPacketDescriptor instead')
const NetworkPacket$json = {
  '1': 'NetworkPacket',
  '2': [
    {'1': 'version', '3': 1, '4': 1, '5': 13, '10': 'version'},
    {'1': 'flags', '3': 2, '4': 1, '5': 13, '10': 'flags'},
    {'1': 'next_hop_device_id', '3': 3, '4': 1, '5': 12, '10': 'nextHopDeviceId'},
    {'1': 'sender_device_id', '3': 4, '4': 1, '5': 12, '10': 'senderDeviceId'},
    {'1': 'timestamp_ms', '3': 5, '4': 1, '5': 4, '10': 'timestampMs'},
    {'1': 'ttl', '3': 6, '4': 1, '5': 13, '10': 'ttl'},
    {'1': 'hop_count', '3': 7, '4': 1, '5': 13, '10': 'hopCount'},
    {'1': 'network_tag', '3': 8, '4': 1, '5': 12, '10': 'networkTag'},
    {'1': 'pow', '3': 9, '4': 1, '5': 11, '6': '.cleona.ProofOfWork', '10': 'pow'},
    {'1': 'device_ed25519_sig', '3': 10, '4': 1, '5': 12, '10': 'deviceEd25519Sig'},
    {'1': 'device_ml_dsa_sig', '3': 11, '4': 1, '5': 12, '10': 'deviceMlDsaSig'},
    {'1': 'payload_type', '3': 12, '4': 1, '5': 14, '6': '.cleona.PayloadType', '10': 'payloadType'},
    {'1': 'payload', '3': 13, '4': 1, '5': 12, '10': 'payload'},
  ],
  '9': [
    {'1': 14, '2': 15},
    {'1': 15, '2': 16},
  ],
  '10': ['visited_device_ids', 'sender_data_port'],
};

/// Descriptor for `NetworkPacket`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List networkPacketDescriptor = $convert.base64Decode(
    'Cg1OZXR3b3JrUGFja2V0EhgKB3ZlcnNpb24YASABKA1SB3ZlcnNpb24SFAoFZmxhZ3MYAiABKA'
    '1SBWZsYWdzEisKEm5leHRfaG9wX2RldmljZV9pZBgDIAEoDFIPbmV4dEhvcERldmljZUlkEigK'
    'EHNlbmRlcl9kZXZpY2VfaWQYBCABKAxSDnNlbmRlckRldmljZUlkEiEKDHRpbWVzdGFtcF9tcx'
    'gFIAEoBFILdGltZXN0YW1wTXMSEAoDdHRsGAYgASgNUgN0dGwSGwoJaG9wX2NvdW50GAcgASgN'
    'Ughob3BDb3VudBIfCgtuZXR3b3JrX3RhZxgIIAEoDFIKbmV0d29ya1RhZxIlCgNwb3cYCSABKA'
    'syEy5jbGVvbmEuUHJvb2ZPZldvcmtSA3BvdxIsChJkZXZpY2VfZWQyNTUxOV9zaWcYCiABKAxS'
    'EGRldmljZUVkMjU1MTlTaWcSKQoRZGV2aWNlX21sX2RzYV9zaWcYCyABKAxSDmRldmljZU1sRH'
    'NhU2lnEjYKDHBheWxvYWRfdHlwZRgMIAEoDjITLmNsZW9uYS5QYXlsb2FkVHlwZVILcGF5bG9h'
    'ZFR5cGUSGAoHcGF5bG9hZBgNIAEoDFIHcGF5bG9hZEoECA4QD0oECA8QEFISdmlzaXRlZF9kZX'
    'ZpY2VfaWRzUhBzZW5kZXJfZGF0YV9wb3J0');

@$core.Deprecated('Use applicationFrameDescriptor instead')
const ApplicationFrame$json = {
  '1': 'ApplicationFrame',
  '2': [
    {'1': 'recipient_user_id', '3': 2, '4': 1, '5': 12, '10': 'recipientUserId'},
    {'1': 'sender_user_id', '3': 3, '4': 1, '5': 12, '10': 'senderUserId'},
    {'1': 'timestamp_ms', '3': 4, '4': 1, '5': 4, '10': 'timestampMs'},
    {'1': 'message_id', '3': 5, '4': 1, '5': 12, '10': 'messageId'},
    {'1': 'message_type', '3': 6, '4': 1, '5': 14, '6': '.cleona.MessageType', '10': 'messageType'},
    {'1': 'payload', '3': 7, '4': 1, '5': 12, '10': 'payload'},
    {'1': 'user_ed25519_sig', '3': 10, '4': 1, '5': 12, '10': 'userEd25519Sig'},
    {'1': 'user_ml_dsa_sig', '3': 11, '4': 1, '5': 12, '10': 'userMlDsaSig'},
    {'1': 'content_metadata', '3': 12, '4': 1, '5': 11, '6': '.cleona.ContentMetadata', '10': 'contentMetadata'},
    {'1': 'edit_metadata', '3': 13, '4': 1, '5': 11, '6': '.cleona.EditMetadata', '10': 'editMetadata'},
    {'1': 'expiry_metadata', '3': 14, '4': 1, '5': 11, '6': '.cleona.ExpiryMetadata', '10': 'expiryMetadata'},
    {'1': 'erasure_metadata', '3': 15, '4': 1, '5': 11, '6': '.cleona.ErasureCodingMetadata', '10': 'erasureMetadata'},
    {'1': 'compression', '3': 16, '4': 1, '5': 14, '6': '.cleona.CompressionType', '10': 'compression'},
    {'1': 'group_id', '3': 17, '4': 1, '5': 12, '10': 'groupId'},
    {'1': 'group_membership_epoch', '3': 18, '4': 1, '5': 4, '10': 'groupMembershipEpoch'},
    {'1': 'group_membership_hash', '3': 19, '4': 1, '5': 12, '10': 'groupMembershipHash'},
    {'1': 'after_file', '3': 20, '4': 1, '5': 12, '10': 'afterFile'},
    {'1': 'post_id', '3': 21, '4': 1, '5': 12, '10': 'postId'},
  ],
  '9': [
    {'1': 1, '2': 2},
  ],
  '10': ['version'],
};

/// Descriptor for `ApplicationFrame`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List applicationFrameDescriptor = $convert.base64Decode(
    'ChBBcHBsaWNhdGlvbkZyYW1lEioKEXJlY2lwaWVudF91c2VyX2lkGAIgASgMUg9yZWNpcGllbn'
    'RVc2VySWQSJAoOc2VuZGVyX3VzZXJfaWQYAyABKAxSDHNlbmRlclVzZXJJZBIhCgx0aW1lc3Rh'
    'bXBfbXMYBCABKARSC3RpbWVzdGFtcE1zEh0KCm1lc3NhZ2VfaWQYBSABKAxSCW1lc3NhZ2VJZB'
    'I2CgxtZXNzYWdlX3R5cGUYBiABKA4yEy5jbGVvbmEuTWVzc2FnZVR5cGVSC21lc3NhZ2VUeXBl'
    'EhgKB3BheWxvYWQYByABKAxSB3BheWxvYWQSKAoQdXNlcl9lZDI1NTE5X3NpZxgKIAEoDFIOdX'
    'NlckVkMjU1MTlTaWcSJQoPdXNlcl9tbF9kc2Ffc2lnGAsgASgMUgx1c2VyTWxEc2FTaWcSQgoQ'
    'Y29udGVudF9tZXRhZGF0YRgMIAEoCzIXLmNsZW9uYS5Db250ZW50TWV0YWRhdGFSD2NvbnRlbn'
    'RNZXRhZGF0YRI5Cg1lZGl0X21ldGFkYXRhGA0gASgLMhQuY2xlb25hLkVkaXRNZXRhZGF0YVIM'
    'ZWRpdE1ldGFkYXRhEj8KD2V4cGlyeV9tZXRhZGF0YRgOIAEoCzIWLmNsZW9uYS5FeHBpcnlNZX'
    'RhZGF0YVIOZXhwaXJ5TWV0YWRhdGESSAoQZXJhc3VyZV9tZXRhZGF0YRgPIAEoCzIdLmNsZW9u'
    'YS5FcmFzdXJlQ29kaW5nTWV0YWRhdGFSD2VyYXN1cmVNZXRhZGF0YRI5Cgtjb21wcmVzc2lvbh'
    'gQIAEoDjIXLmNsZW9uYS5Db21wcmVzc2lvblR5cGVSC2NvbXByZXNzaW9uEhkKCGdyb3VwX2lk'
    'GBEgASgMUgdncm91cElkEjQKFmdyb3VwX21lbWJlcnNoaXBfZXBvY2gYEiABKARSFGdyb3VwTW'
    'VtYmVyc2hpcEVwb2NoEjIKFWdyb3VwX21lbWJlcnNoaXBfaGFzaBgTIAEoDFITZ3JvdXBNZW1i'
    'ZXJzaGlwSGFzaBIdCgphZnRlcl9maWxlGBQgASgMUglhZnRlckZpbGUSFwoHcG9zdF9pZBgVIA'
    'EoDFIGcG9zdElkSgQIARACUgd2ZXJzaW9u');

@$core.Deprecated('Use perMessageKemEnvelopeDescriptor instead')
const PerMessageKemEnvelope$json = {
  '1': 'PerMessageKemEnvelope',
  '2': [
    {'1': 'x25519_ciphertext', '3': 1, '4': 1, '5': 12, '10': 'x25519Ciphertext'},
    {'1': 'ml_kem_ciphertext', '3': 2, '4': 1, '5': 12, '10': 'mlKemCiphertext'},
    {'1': 'aead_ciphertext', '3': 3, '4': 1, '5': 12, '10': 'aeadCiphertext'},
    {'1': 'aead_nonce', '3': 4, '4': 1, '5': 12, '10': 'aeadNonce'},
    {'1': 'version', '3': 5, '4': 1, '5': 13, '10': 'version'},
  ],
};

/// Descriptor for `PerMessageKemEnvelope`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List perMessageKemEnvelopeDescriptor = $convert.base64Decode(
    'ChVQZXJNZXNzYWdlS2VtRW52ZWxvcGUSKwoReDI1NTE5X2NpcGhlcnRleHQYASABKAxSEHgyNT'
    'UxOUNpcGhlcnRleHQSKgoRbWxfa2VtX2NpcGhlcnRleHQYAiABKAxSD21sS2VtQ2lwaGVydGV4'
    'dBInCg9hZWFkX2NpcGhlcnRleHQYAyABKAxSDmFlYWRDaXBoZXJ0ZXh0Eh0KCmFlYWRfbm9uY2'
    'UYBCABKAxSCWFlYWROb25jZRIYCgd2ZXJzaW9uGAUgASgNUgd2ZXJzaW9u');

