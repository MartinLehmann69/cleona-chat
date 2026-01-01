// S456 E-2 measurement (00w.05: on Windows a word field of the restore
// screen has the focus, the engine answers "no client is set" and the typed
// word is lost). Logs every message on `flutter/textinput` in both
// directions with its time, so the order of `clearClient`, `setClient` and
// `setEditingState` and of the engine's replies around the focus change can
// be read from the log. NEVER a text, a character or the field's
// configuration: only the method, the client number, text LENGTHS,
// selection and composing positions, error codes and milliseconds.
//
// WHY THE BINARY MESSENGER
//
// In a release build the framework offers no other place to observe this
// channel (Flutter 3.44.6, packages/flutter/lib/src/services/):
//   * `TextInput.setChannel` works only with asserts enabled;
//   * the platform channel profiling is a `const false` / debug-only switch
//     and reports sums, not an order;
//   * `TextInput.setInputControl` and an own message handler on the channel
//     change what the framework does.
// `ServicesBinding.createBinaryMessenger` is the framework's own point for
// another messenger. [TextInputChannelTrace] hands every message of every
// channel on unchanged and in the same order; it only reads the messages of
// `flutter/textinput`. Installed for beta desktop builds only
// ([TextInputTraceBinding.installIfWanted]); everywhere else the app keeps
// the default binding.

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'focus_trace.dart' show LineBudget;

/// The binding of the beta desktop window: the default
/// [WidgetsFlutterBinding] with [TextInputChannelTrace] as its messenger.
class TextInputTraceBinding extends WidgetsFlutterBinding {
  TextInputTraceBinding._();

  /// Creates this binding when [wanted] and no binding exists yet, and
  /// returns its trace; null otherwise (then the caller's
  /// `WidgetsFlutterBinding.ensureInitialized()` creates the default one).
  static TextInputChannelTrace? installIfWanted(bool wanted) {
    if (!wanted) return null;
    final binding = TextInputTraceBinding._();
    final messenger = binding.defaultBinaryMessenger;
    return messenger is TextInputChannelTrace ? messenger : null;
  }

  @override
  BinaryMessenger createBinaryMessenger() =>
      TextInputChannelTrace(super.createBinaryMessenger());
}

/// Hands every platform message to [_inner] unchanged; writes one line per
/// message of [channelName] to [sink] once a sink is set.
class TextInputChannelTrace extends BinaryMessenger {
  TextInputChannelTrace(this._inner, {LineBudget? budget})
      : _budget = budget ?? LineBudget(maxLines: 1200);

  static const String channelName = 'flutter/textinput';

  /// Replies worth a line besides every error reply: the calls that set or
  /// clear the engine's client, or its editing state.
  static const Set<String> _repliedMethods = {
    'TextInput.setClient',
    'TextInput.clearClient',
    'TextInput.setEditingState',
    'TextInput.show',
    'TextInput.hide',
  };

  static const JSONMethodCodec _codec = JSONMethodCodec();

  final BinaryMessenger _inner;
  final LineBudget _budget;
  int _seq = 0;

  /// Where the lines go; null writes nothing (before the log exists).
  void Function(String line)? sink;

  @override
  // ignore: deprecated_member_use
  Future<void> handlePlatformMessage(String channel, ByteData? data,
          ui.PlatformMessageResponseCallback? callback) =>
      // ignore: deprecated_member_use
      _inner.handlePlatformMessage(channel, data, callback);

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    if (channel != channelName || sink == null) {
      return _inner.send(channel, message);
    }
    final seq = ++_seq;
    final call = _describe(message);
    _note('out #$seq ${call.line}');
    final watch = Stopwatch()..start();
    final reply = _inner.send(channel, message);
    if (reply != null) {
      unawaited(reply.then(
        (data) => _noteReply(seq, call.method, watch.elapsedMilliseconds, data),
        onError: (Object _) {},
      ));
    }
    return reply;
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {
    if (channel != channelName || handler == null) {
      _inner.setMessageHandler(channel, handler);
      return;
    }
    _inner.setMessageHandler(channel, (ByteData? data) {
      if (sink != null) _note('in ${_describe(data).line}');
      return handler(data);
    });
  }

  void _note(String line) {
    final write = sink;
    if (write == null) return;
    final prefix = _budget.admit();
    if (prefix == null) return;
    write('${prefix}textinput $line');
  }

  void _noteReply(int seq, String method, int ms, ByteData? data) {
    try {
      var outcome = 'no handler';
      if (data != null) {
        try {
          _codec.decodeEnvelope(data);
          outcome = 'ok';
        } on PlatformException catch (e) {
          outcome = 'error "${e.code}"';
        }
      }
      if (outcome == 'ok' && !_repliedMethods.contains(method)) return;
      _note('reply #$seq $method after $ms ms: $outcome');
    } catch (_) {
      // A reply that cannot be read is not worth a line; never throw here.
    }
  }

  /// Method and its content-free summary.
  static ({String method, String line}) _describe(ByteData? data) {
    try {
      final call = _codec.decodeMethodCall(data);
      return (method: call.method, line: '${call.method}${_args(call.arguments)}');
    } catch (_) {
      final n = data?.lengthInBytes ?? 0;
      return (method: '?', line: 'undecodable ($n bytes)');
    }
  }

  static String _args(Object? args) {
    if (args is Map) return _editingState(args);
    if (args is! List || args.isEmpty) return '';
    final out = StringBuffer();
    if (args.first is int) out.write(' client ${args.first}');
    if (args.length > 1) {
      final second = args[1];
      if (second is Map) {
        final deltas = second['deltas'];
        if (deltas is List) {
          out.write(' deltas ${deltas.length}');
        } else if (second.containsKey('text')) {
          out.write(_editingState(second));
        }
      } else if (second is String && second.startsWith('TextInputAction.')) {
        out.write(' $second');
      }
    }
    return out.toString();
  }

  static String _editingState(Map<Object?, Object?> m) {
    if (!m.containsKey('text')) return '';
    final text = m['text'];
    final length = text is String ? text.length : -1;
    return ' text length $length, selection '
        '${m['selectionBase']}..${m['selectionExtent']}, composing '
        '${m['composingBase']}..${m['composingExtent']}';
  }
}
