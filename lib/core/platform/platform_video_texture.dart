import 'package:cleona/core/calls/video_pipeline.dart';
import 'package:flutter/services.dart';

/// The Flutter texture of a video session where only the app can register
/// one (S442 V-3 for iOS and macOS, owner E-13 V-3 a; S461 V-3/V-4 for Linux
/// and Windows).
///
/// The video backend decodes below the ABI, but the Flutter texture registry
/// lives in the Runner, below which `native/cleona_video/<platform>/` cannot
/// reach. For every session the Runner registers one texture object that
/// serves the latest decoded picture and announces each new one:
///
///  * iOS `ios/Runner/AppDelegate.swift`, macOS
///    `macos/Runner/MainFlutterWindow.swift` (class `VideoTextureHandler`) —
///    a `CVPixelBuffer` per picture;
///  * Linux `linux/runner/video_texture.cc` — an RGBA picture per decoded
///    frame (`FlPixelBufferTexture`);
///  * Windows `windows/runner/video_texture.cpp` — a DXGI shared handle
///    (`flutter::GpuSurfaceTexture`).
///
/// All four answer the same `chat.cleona/video_texture` methods with the
/// same three values; [VideoPipeline.attachPlatformTexture] hands the frame
/// callback and its context to the session over FFI, through the attach
/// symbol of the platform's backend.
///
/// Installed into [VideoPipeline.textureRegistrar] by the app (`main.dart`).
/// Android needs none: its backend creates the texture itself from the
/// engine's registry (`MainActivity.kt`, `FlutterVideoTextureProvider`).
class ChannelVideoTextureRegistrar implements PlatformVideoTextureRegistrar {
  static const MethodChannel _channel = MethodChannel('chat.cleona/video_texture');

  @override
  Future<PlatformVideoTexture?> register() async {
    final reply = await _channel.invokeMapMethod<String, Object?>('register');
    if (reply == null) return null;
    final id = reply['textureId'];
    final callback = reply['frameCallback'];
    final context = reply['context'];
    if (id is! int || callback is! int || context is! int) return null;
    if (callback == 0 || context == 0) return null;
    return PlatformVideoTexture(
        textureId: id, frameCallback: callback, context: context);
  }

  @override
  Future<void> unregister(int textureId) async {
    try {
      await _channel.invokeMethod<void>('unregister', {'textureId': textureId});
    } catch (_) {
      // The texture stays registered until the engine ends; nothing else to
      // do from here, and a stop must never fail on it.
    }
  }
}
