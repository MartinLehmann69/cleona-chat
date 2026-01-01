#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "video_texture.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // section 23.10: capture exclusion switch (`chat.cleona/capture`) and the
  // saving side of the application's own screenshot (`chat.cleona/screenshot`).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      capture_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      screenshot_channel_;

  // The remote picture of a call (`chat.cleona/video_texture`, S461 V-4).
  std::unique_ptr<VideoTextureHost> video_texture_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
