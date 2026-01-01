#ifndef RUNNER_VIDEO_TEXTURE_H_
#define RUNNER_VIDEO_TEXTURE_H_

#include <flutter_linux/flutter_linux.h>

// The Flutter texture the remote picture of a call is drawn into, on Linux
// (S461 V-3). Answers `chat.cleona/video_texture` like the Apple Runners
// (`macos/Runner/MainFlutterWindow.swift`, class VideoTextureHandler):
//
//   register   -> {textureId, frameCallback, context}
//   unregister {textureId}
//
// `frameCallback` and `context` go to the video backend over FFI
// (`cleona_video_linux_attach_texture`, lib/core/calls/video_pipeline.dart);
// the backend hands every decoded picture to the callback as RGBA.
void cleona_video_texture_register(FlPluginRegistry* registry);

#endif  // RUNNER_VIDEO_TEXTURE_H_
