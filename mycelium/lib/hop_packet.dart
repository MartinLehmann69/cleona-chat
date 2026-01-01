/// What a hop reads of the post-box packets it relays (V4.2 §8.2 "A holder
/// does not learn the sender", §11.5) — read, nothing else.
///
/// A hop needs of a packet only what brings the holder's answer back to the
/// device: the identifier that answer names, for a proof the random value of
/// its task (`0x36` carries no identifier) and the value it proves. Lengths
/// are those of the post box; anything else is no packet of it.
library;

import 'dart:typed_data';

import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/post_box_disk.dart' show kIdLength, kValueLength;
import 'package:mycelium/post_box_holder_answers.dart'
    show kDepositHeader, kHereItIsHeader, kNodeIdentifierLength;
import 'package:mycelium/post_box_proof.dart'
    show kCollectLength, kDeleteReceiptLength, kRandomLength, kRequestIdLength,
        collectRequestId, proofRead;
import 'package:mycelium/post_box_proof_of_work.dart' show depositProofOfWorkCarries;

const int _kReceiptLength = 1 + kIdLength + kNodeIdentifierLength + kRequestIdLength;
const int _kNothingLength = 1 + kValueLength + kRequestIdLength;
const int _kTaskLength = 1 + kRandomLength + kNodeIdentifierLength + kRequestIdLength;

/// The post-box packets a hop relays to a holder.
enum HopKind { deposit, question, proof, deletion }

/// A packet to a holder. [id]: the identifier the holder's answers name;
/// empty for a [HopKind.proof], whose answers belong to the question that
/// brought the task with [random], and for a [HopKind.deletion], which no
/// holder answers. [value]: what a proof proves.
typedef HopAsk = ({HopKind kind, Uint8List id, Uint8List? random, Uint8List? value});

/// An answer of a holder: the identifier it names, the task's [random], the
/// [value] it is about.
typedef HopAnswer = ({Uint8List id, Uint8List? random, Uint8List? value});

final Uint8List _none = Uint8List(0);

/// Reads a packet to a holder; `null` for anything else.
HopAsk? hopAskOf(Uint8List p) {
  if (p.isEmpty) return null;
  switch (p[0]) {
    case kinds.kDeposit when p.length > kDepositHeader:
      return (kind: HopKind.deposit, id: p.sublist(1, 1 + kIdLength),
          random: null, value: null);
    case kinds.kCollect when p.length == kCollectLength:
      return (kind: HopKind.question, id: collectRequestId(p), random: null, value: null);
    case kinds.kCollectProof:
      final b = proofRead(p);
      if (b == null) return null;
      return (kind: HopKind.proof, id: _none, random: b.random, value: b.value);
    case kinds.kDeposited when p.length == kDeleteReceiptLength:
      return (kind: HopKind.deletion, id: _none, random: null, value: null);
  }
  return null;
}

/// Reads an answer of a holder; `null` for anything else.
HopAnswer? hopAnswerOf(Uint8List p) {
  if (p.isEmpty) return null;
  Uint8List last() => p.sublist(p.length - kRequestIdLength);
  Uint8List value() => p.sublist(1, 1 + kValueLength);
  switch (p[0]) {
    case kinds.kDeposited when p.length == _kReceiptLength:
      return (id: p.sublist(1, 1 + kIdLength), random: null, value: null);
    case kinds.kRefused || kinds.kNothingThere when p.length == _kNothingLength:
      return (id: last(), random: null, value: value());
    case kinds.kCollectTask when p.length == _kTaskLength:
      return (id: last(), random: p.sublist(1, 1 + kRandomLength), value: null);
    case kinds.kHereItIs when p.length >= kHereItIsHeader:
      return (id: p.sublist(kHereItIsHeader - kRequestIdLength, kHereItIsHeader),
          random: null, value: value());
  }
  return null;
}

/// Whether the proof of work of the deposit [p] holds — what a device that
/// has no codes registered here must bring (§8.2, §11.6).
bool hopDepositCarries(Uint8List p) => depositProofOfWorkCarries(
    p.sublist(1, 1 + kIdLength),
    p.sublist(1 + kIdLength, 1 + kIdLength + kValueLength),
    p.sublist(kDepositHeader),
    p.sublist(1 + kIdLength + kValueLength, kDepositHeader));
