#include "video_texture.h"

#include <flutter/standard_method_codec.h>

// The remote picture of a call as a Flutter texture on Windows (S461 V-4).
//
// THREADS. The backend calls `FrameCallback` on the thread that submits the
// frame (the Dart isolate's thread, inside cleona_video_submit_encoded); the
// engine calls the descriptor callback on its raster thread. Both take the
// entry's mutex. MarkTextureFrameAvailable may be called from any thread
// (the engine posts it to its own task runner).
//
// LIFETIME. Dart unregisters only after the session's stop()
// (VideoPipeline._releasePlatformTexture), after which the backend no longer
// calls. The entry is released in the unregister callback, when the engine
// no longer reads the texture.

// The backend's frame callback (cleona_video_windows_attach_texture).
extern "C" void VideoTextureFrameCallback(void* ctx, void* shared_handle,
                                          int32_t width, int32_t height) {
  auto* entry = static_cast<VideoTextureHost::Entry*>(ctx);
  if (entry == nullptr || shared_handle == nullptr || width <= 0 ||
      height <= 0) {
    return;
  }
  {
    std::lock_guard<std::mutex> guard(entry->lock);
    if (entry->dropped) return;
    entry->handle = shared_handle;
    entry->width = static_cast<size_t>(width);
    entry->height = static_cast<size_t>(height);
  }
  entry->registrar->MarkTextureFrameAvailable(entry->id);
}

namespace {

int64_t AsInt64(const flutter::EncodableValue& v) {
  if (const auto* i32 = std::get_if<int32_t>(&v)) return *i32;
  if (const auto* i64 = std::get_if<int64_t>(&v)) return *i64;
  return -1;
}

}  // namespace

VideoTextureHost::VideoTextureHost(flutter::BinaryMessenger* messenger,
                                   flutter::TextureRegistrar* registrar)
    : registrar_(registrar) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "chat.cleona/video_texture",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "register") {
          auto entry = std::make_unique<Entry>();
          Entry* raw = entry.get();
          raw->registrar = registrar_;
          raw->variant = std::make_unique<flutter::TextureVariant>(
              flutter::GpuSurfaceTexture(
                  kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
                  [raw](size_t, size_t)
                      -> const FlutterDesktopGpuSurfaceDescriptor* {
                    std::lock_guard<std::mutex> guard(raw->lock);
                    if (raw->dropped || raw->handle == nullptr) return nullptr;
                    raw->descriptor = {};
                    raw->descriptor.struct_size =
                        sizeof(FlutterDesktopGpuSurfaceDescriptor);
                    raw->descriptor.handle = raw->handle;
                    raw->descriptor.width = raw->width;
                    raw->descriptor.height = raw->height;
                    raw->descriptor.visible_width = raw->width;
                    raw->descriptor.visible_height = raw->height;
                    raw->descriptor.format = kFlutterDesktopPixelFormatBGRA8888;
                    // release_callback stays null (value-initialised above):
                    // the handle belongs to the backend's texture.
                    return &raw->descriptor;
                  }));
          const int64_t id = registrar_->RegisterTexture(raw->variant.get());
          if (id < 0) {
            result->Error("REGISTER_FAILED", "texture registration refused");
            return;
          }
          raw->id = id;
          live_[id] = std::move(entry);
          flutter::EncodableMap reply;
          reply[flutter::EncodableValue("textureId")] =
              flutter::EncodableValue(id);
          reply[flutter::EncodableValue("frameCallback")] =
              flutter::EncodableValue(static_cast<int64_t>(
                  reinterpret_cast<intptr_t>(&VideoTextureFrameCallback)));
          reply[flutter::EncodableValue("context")] = flutter::EncodableValue(
              static_cast<int64_t>(reinterpret_cast<intptr_t>(raw)));
          result->Success(flutter::EncodableValue(reply));
          return;
        }
        if (call.method_name() == "unregister") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          int64_t id = -1;
          if (args != nullptr) {
            auto it = args->find(flutter::EncodableValue("textureId"));
            if (it != args->end()) id = AsInt64(it->second);
          }
          if (id < 0) {
            result->Error("BAD_ARGS", "textureId missing");
            return;
          }
          auto found = live_.find(id);
          if (found != live_.end()) {
            {
              std::lock_guard<std::mutex> guard(found->second->lock);
              found->second->dropped = true;
            }
            // The entry is freed once the engine no longer reads it.
            Entry* raw = found->second.release();
            live_.erase(found);
            registrar_->UnregisterTexture(id, [raw]() { delete raw; });
          }
          result->Success();
          return;
        }
        result->NotImplemented();
      });
}

VideoTextureHost::~VideoTextureHost() {
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  for (auto& [id, entry] : live_) {
    std::lock_guard<std::mutex> guard(entry->lock);
    entry->dropped = true;
  }
  // The engine is going away with the window; its textures go with it.
}
