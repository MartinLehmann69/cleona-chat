#include "video_texture.h"

#include <cstdint>
#include <cstdlib>
#include <cstring>

// The remote picture of a call as a Flutter texture on Linux (S461 V-3).
//
// WHY A PIXEL BUFFER. Flutter's Linux embedding draws through GDK's GL
// context; on X11 that is GLX, where an EGL image of the VA surface cannot be
// bound. The backend therefore hands each decoded picture as RGBA
// (native/cleona_video/linux/cleona_video_linux.c, cvl_publish_frame_locked),
// and this texture serves it from memory — on X11 and Wayland alike. No
// pixel crosses into Dart (I10).
//
// THREADS. The backend calls `frame_cb` on the thread that submits the
// frame (the Dart isolate's thread, inside cleona_video_submit_encoded); the
// engine calls `copy_pixels` on its raster thread. Two buffers under one
// mutex: the callback writes `latest`, copy_pixels swaps it with `shown` and
// hands `shown` out — Flutter reads `shown` after copy_pixels returns, and
// nothing writes it until the next copy_pixels. The engine is told about a
// new picture from the main loop (g_idle_add is thread-safe), at most once
// until it was told.
//
// LIFETIME. Dart unregisters only after the session's stop()
// (VideoPipeline._releasePlatformTexture), after which the backend no longer
// calls; `dropped` guards an idle callback still queued.

G_DECLARE_FINAL_TYPE(CleonaVideoTexture, cleona_video_texture, CLEONA,
                     VIDEO_TEXTURE, FlPixelBufferTexture)

struct _CleonaVideoTexture {
  FlPixelBufferTexture parent_instance;
  GMutex lock;
  FlTextureRegistrar* registrar;  // not owned; outlives every texture
  uint8_t* latest;
  size_t latest_cap;
  uint32_t latest_w, latest_h;
  gboolean has_new;
  uint8_t* shown;
  size_t shown_cap;
  uint32_t shown_w, shown_h;
  gboolean notify_pending;
  gboolean dropped;
};

G_DEFINE_TYPE(CleonaVideoTexture, cleona_video_texture,
              fl_pixel_buffer_texture_get_type())

static gboolean cleona_video_texture_copy_pixels(FlPixelBufferTexture* texture,
                                                 const uint8_t** out_buffer,
                                                 uint32_t* width,
                                                 uint32_t* height,
                                                 GError** error) {
  CleonaVideoTexture* self = CLEONA_VIDEO_TEXTURE(texture);
  g_mutex_lock(&self->lock);
  if (self->has_new) {
    uint8_t* b = self->shown;
    size_t bc = self->shown_cap;
    self->shown = self->latest;
    self->shown_cap = self->latest_cap;
    self->shown_w = self->latest_w;
    self->shown_h = self->latest_h;
    self->latest = b;
    self->latest_cap = bc;
    self->has_new = FALSE;
  }
  const gboolean ok = self->shown != nullptr && self->shown_w > 0;
  if (ok) {
    *out_buffer = self->shown;
    *width = self->shown_w;
    *height = self->shown_h;
  }
  g_mutex_unlock(&self->lock);
  if (!ok) {
    g_set_error_literal(error, g_quark_from_static_string("cleona-video"), 1,
                        "no picture yet");
  }
  return ok;
}

static void cleona_video_texture_finalize(GObject* object) {
  CleonaVideoTexture* self = CLEONA_VIDEO_TEXTURE(object);
  free(self->latest);
  free(self->shown);
  g_mutex_clear(&self->lock);
  G_OBJECT_CLASS(cleona_video_texture_parent_class)->finalize(object);
}

static void cleona_video_texture_class_init(CleonaVideoTextureClass* klass) {
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      cleona_video_texture_copy_pixels;
  G_OBJECT_CLASS(klass)->finalize = cleona_video_texture_finalize;
}

static void cleona_video_texture_init(CleonaVideoTexture* self) {
  g_mutex_init(&self->lock);
}

static gboolean notify_frame_idle(gpointer data) {
  CleonaVideoTexture* self = CLEONA_VIDEO_TEXTURE(data);
  g_mutex_lock(&self->lock);
  self->notify_pending = FALSE;
  const gboolean dropped = self->dropped;
  g_mutex_unlock(&self->lock);
  if (!dropped && self->registrar != nullptr) {
    fl_texture_registrar_mark_texture_frame_available(self->registrar,
                                                      FL_TEXTURE(self));
  }
  g_object_unref(self);
  return G_SOURCE_REMOVE;
}

// The backend's frame callback (cleona_video_linux_frame_fn). `rgba` is valid
// only during the call — it is copied.
extern "C" void cleona_video_texture_frame_cb(void* ctx, const uint8_t* rgba,
                                              int32_t width, int32_t height,
                                              int32_t stride) {
  if (ctx == nullptr || rgba == nullptr || width <= 0 || height <= 0 ||
      stride < width * 4) {
    return;
  }
  CleonaVideoTexture* self = CLEONA_VIDEO_TEXTURE(ctx);
  const size_t row = static_cast<size_t>(width) * 4u;
  const size_t need = row * static_cast<size_t>(height);
  g_mutex_lock(&self->lock);
  if (self->dropped) {
    g_mutex_unlock(&self->lock);
    return;
  }
  if (need > self->latest_cap) {
    uint8_t* grown = static_cast<uint8_t*>(realloc(self->latest, need));
    if (grown == nullptr) {
      g_mutex_unlock(&self->lock);
      return;
    }
    self->latest = grown;
    self->latest_cap = need;
  }
  for (int32_t y = 0; y < height; y++) {
    memcpy(self->latest + row * static_cast<size_t>(y),
           rgba + static_cast<size_t>(stride) * static_cast<size_t>(y), row);
  }
  self->latest_w = static_cast<uint32_t>(width);
  self->latest_h = static_cast<uint32_t>(height);
  self->has_new = TRUE;
  const gboolean schedule = !self->notify_pending;
  self->notify_pending = TRUE;
  g_mutex_unlock(&self->lock);
  if (schedule) g_idle_add(notify_frame_idle, g_object_ref(self));
}

// textureId -> texture, keeping each alive between register and unregister.
static GHashTable* live_textures = nullptr;
static FlTextureRegistrar* texture_registrar = nullptr;

static FlMethodResponse* handle_register() {
  CleonaVideoTexture* texture = CLEONA_VIDEO_TEXTURE(
      g_object_new(cleona_video_texture_get_type(), nullptr));
  texture->registrar = texture_registrar;
  if (!fl_texture_registrar_register_texture(texture_registrar,
                                             FL_TEXTURE(texture))) {
    g_object_unref(texture);
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "REGISTER_FAILED", "texture registration refused", nullptr));
  }
  const int64_t id = fl_texture_get_id(FL_TEXTURE(texture));
  int64_t* key = g_new(int64_t, 1);
  *key = id;
  g_hash_table_insert(live_textures, key, texture);

  g_autoptr(FlValue) result = fl_value_new_map();
  fl_value_set_string_take(result, "textureId", fl_value_new_int(id));
  fl_value_set_string_take(
      result, "frameCallback",
      fl_value_new_int(static_cast<int64_t>(
          reinterpret_cast<intptr_t>(&cleona_video_texture_frame_cb))));
  fl_value_set_string_take(
      result, "context",
      fl_value_new_int(
          static_cast<int64_t>(reinterpret_cast<intptr_t>(texture))));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

static FlMethodResponse* handle_unregister(FlValue* args) {
  FlValue* id_value = (args != nullptr &&
                       fl_value_get_type(args) == FL_VALUE_TYPE_MAP)
                          ? fl_value_lookup_string(args, "textureId")
                          : nullptr;
  if (id_value == nullptr || fl_value_get_type(id_value) != FL_VALUE_TYPE_INT) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "BAD_ARGS", "textureId missing", nullptr));
  }
  const int64_t id = fl_value_get_int(id_value);
  gpointer found = g_hash_table_lookup(live_textures, &id);
  if (found != nullptr) {
    CleonaVideoTexture* texture = CLEONA_VIDEO_TEXTURE(found);
    g_mutex_lock(&texture->lock);
    texture->dropped = TRUE;
    g_mutex_unlock(&texture->lock);
    fl_texture_registrar_unregister_texture(texture_registrar,
                                            FL_TEXTURE(texture));
    g_hash_table_remove(live_textures, &id);  // drops the map's reference
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

static void method_call_cb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  const gchar* method = fl_method_call_get_name(call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "register") == 0) {
    response = handle_register();
  } else if (g_strcmp0(method, "unregister") == 0) {
    response = handle_unregister(fl_method_call_get_args(call));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

static gboolean int64_equal(gconstpointer a, gconstpointer b) {
  return *static_cast<const int64_t*>(a) == *static_cast<const int64_t*>(b);
}

static guint int64_hash(gconstpointer v) {
  const int64_t x = *static_cast<const int64_t*>(v);
  return static_cast<guint>(x ^ (x >> 32));
}

void cleona_video_texture_register(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry,
                                                  "CleonaVideoTexture");
  texture_registrar = fl_plugin_registrar_get_texture_registrar(registrar);
  if (live_textures == nullptr) {
    live_textures =
        g_hash_table_new_full(int64_hash, int64_equal, g_free, g_object_unref);
  }
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  // The channel lives as long as the application: one reference is kept.
  FlMethodChannel* channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "chat.cleona/video_texture",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, method_call_cb, nullptr,
                                            nullptr);
}
