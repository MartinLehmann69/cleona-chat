import 'package:cleona/core/calls/video_pipeline.dart';
import 'package:flutter/services.dart';

/// The Flutter texture of a video session on iOS and macOS (S442 V-3, owner
/// E-13 V-3 a).
///
/// The Apple video backend decodes into `CVPixelBuffer`s, but only the app can
/// register a Flutter texture: `FlutterTextureRegistry` lives in the Runner,
/// below which `native/cleona_video/apple/cleona_video_apple.m` cannot reach.
/// For every session the native side (`ios/Runner/AppDelegate.swift`,
/// `macos/Runner/MainFlutterWindow.swift`, class `VideoTextureHandler`)
/// registers one texture object that serves the latest decoded picture and
/// announces each new one; [VideoPipeline.attachPlatformTexture] hands it to
/// the session over FFI.
///
/// Installed into [VideoPipeline.textureRegistrar] by the app (`main.dart`).
/// Android needs none: its backend creates the texture itself from the
/// engine's registry (`MainActivity.kt`, `FlutterVideoTextureProvider`).
class AppleVideoTextureRegistrar implements PlatformVideoTextureRegistrar {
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
