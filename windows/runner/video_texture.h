#ifndef RUNNER_VIDEO_TEXTURE_H_
#define RUNNER_VIDEO_TEXTURE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/texture_registrar.h>

#include <cstdint>
#include <map>
#include <memory>
#include <mutex>

// The Flutter texture the remote picture of a call is drawn into, on Windows
// (S461 V-4). Answers `chat.cleona/video_texture` like the Apple and Linux
// Runners:
//
//   register   -> {textureId, frameCallback, context}
//   unregister {textureId}
//
// `frameCallback` and `context` go to the video backend over FFI
// (`cleona_video_windows_attach_texture`, lib/core/calls/video_pipeline.dart);
// after every decoded picture the backend hands over the legacy DXGI shared
// handle of its BGRA texture, which the engine opens on its own device
// (flutter::GpuSurfaceTexture, kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle).
class VideoTextureHost {
 public:
  VideoTextureHost(flutter::BinaryMessenger* messenger,
                   flutter::TextureRegistrar* registrar);
  ~VideoTextureHost();

  VideoTextureHost(const VideoTextureHost&) = delete;
  VideoTextureHost& operator=(const VideoTextureHost&) = delete;

  // One registered texture; its address is the `context` the backend gets.
  struct Entry {
    flutter::TextureRegistrar* registrar = nullptr;
    int64_t id = -1;
    std::unique_ptr<flutter::TextureVariant> variant;
    std::mutex lock;
    void* handle = nullptr;
    size_t width = 0;
    size_t height = 0;
    bool dropped = false;
    FlutterDesktopGpuSurfaceDescriptor descriptor{};
  };

 private:
  flutter::TextureRegistrar* registrar_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::map<int64_t, std::unique_ptr<Entry>> live_;
};

#endif  // RUNNER_VIDEO_TEXTURE_H_
