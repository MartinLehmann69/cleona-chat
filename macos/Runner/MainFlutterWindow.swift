import Cocoa
import CoreVideo
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // S442 V-3: the remote picture of a video call — one Flutter texture per
    // video session (`chat.cleona/video_texture`, VideoTextureHandler below).
    // Only a video session in THIS process uses it (in-process node); a
    // session in the daemon process cannot reach this window's textures.
    let videoTextureRegistrar = flutterViewController.registrar(forPlugin: "VideoTextureHandler")
    VideoTextureHandler.register(
      messenger: videoTextureRegistrar.messenger,
      textures: videoTextureRegistrar.textures)

    // Window-channel: Dart side (lib/core/platform/window_show.dart) calls
    // `chat.cleona.cleona/window` with method `show` to raise the main
    // window when the daemon or single-instance guard signals it.
    let windowChannel = FlutterMethodChannel(
      name: "chat.cleona.cleona/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    windowChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      switch call.method {
      case "show":
        NSApp.activate(ignoringOtherApps: true)
        self.deminiaturize(nil)
        self.makeKeyAndOrderFront(nil)
        result(nil)
      case "hide":
        self.orderOut(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // §23.10: exclude the main window from sharing — screenshots and
    // recorders of other programs do not get its content — on every build,
    // before the first frame. Only the test run lifts it (`allowCapture`,
    // beta builds only, decided on the Dart side: capture_exclusion.dart).
    self.sharingType = .none

    let captureChannel = FlutterMethodChannel(
      name: "chat.cleona/capture",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    captureChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "allowCapture" {
        self?.sharingType = .readOnly
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    // §23.10: the saving side of the application's own screenshot. The
    // picture goes to ~/Pictures/Cleona, unencrypted — the user asked for
    // it (§21.4.2). The app is not sandboxed (Release.entitlements).
    let screenshotChannel = FlutterMethodChannel(
      name: "chat.cleona/screenshot",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    screenshotChannel.setMethodCallHandler { call, result in
      guard call.method == "savePng" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let png = args["png"] as? FlutterStandardTypedData,
            !png.data.isEmpty else {
        result(FlutterError(code: "NO_PNG", message: "missing picture", details: nil))
        return
      }
      let fm = FileManager.default
      guard let pictures = fm.urls(for: .picturesDirectory, in: .userDomainMask).first else {
        result(FlutterError(code: "SAVE_FAILED", message: "no Pictures folder", details: nil))
        return
      }
      let dir = pictures.appendingPathComponent("Cleona", isDirectory: true)
      let stamp = DateFormatter()
      stamp.dateFormat = "yyyyMMdd_HHmmss"
      let file = dir.appendingPathComponent("cleona_\(stamp.string(from: Date())).png")
      do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.data.write(to: file)
        result(["uri": file.path])
      } catch {
        result(FlutterError(code: "SAVE_FAILED", message: error.localizedDescription, details: nil))
      }
    }

    super.awakeFromNib()
  }
}

// MARK: - Remote picture of a video call (S442 V-3, owner E-13 V-3 a)

/// One Flutter texture per video session — the same class as in
/// `ios/Runner/AppDelegate.swift` (see there); it lives in this file because a
/// new source file would need the Xcode project file edited by hand.
final class CleonaVideoTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private weak var registry: FlutterTextureRegistry?
  /// Set once, before the object is handed to the backend.
  fileprivate(set) var textureId: Int64 = 0

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
  }

  /// Flutter's raster thread: the latest picture at +1, or nil before the first.
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let buffer = latest else { return nil }
    return Unmanaged.passRetained(buffer)
  }

  /// VideoToolbox thread: keep the picture, announce it on the platform thread.
  fileprivate func push(_ buffer: CVPixelBuffer) {
    lock.lock()
    latest = buffer
    lock.unlock()
    let id = textureId
    DispatchQueue.main.async { [weak self] in
      self?.registry?.textureFrameAvailable(id)
    }
  }

  fileprivate func drop() {
    lock.lock()
    latest = nil
    lock.unlock()
  }

  /// `cleona_video_apple_frame_fn`: (context, CVPixelBufferRef at +0).
  static let frameCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { context, buffer in
    guard let context = context, let buffer = buffer else { return }
    let texture = Unmanaged<CleonaVideoTexture>.fromOpaque(context).takeUnretainedValue()
    texture.push(Unmanaged<CVPixelBuffer>.fromOpaque(buffer).takeUnretainedValue())
  }
}

/// `chat.cleona/video_texture` — see `ios/Runner/AppDelegate.swift`.
final class VideoTextureHandler {
  static let channelName = "chat.cleona/video_texture"
  private static var channel: FlutterMethodChannel?
  /// Keeps each texture alive between `register` and `unregister`.
  private static var live: [Int64: CleonaVideoTexture] = [:]

  static func register(messenger: FlutterBinaryMessenger, textures: FlutterTextureRegistry) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { (call, result) in
      switch call.method {
      case "register":
        let texture = CleonaVideoTexture(registry: textures)
        let id = textures.register(texture)
        texture.textureId = id
        live[id] = texture
        result([
          "textureId": id,
          "frameCallback": Int(bitPattern: unsafeBitCast(CleonaVideoTexture.frameCallback, to: UnsafeRawPointer.self)),
          "context": Int(bitPattern: Unmanaged.passUnretained(texture).toOpaque()),
        ])
      case "unregister":
        guard let args = call.arguments as? [String: Any],
              let id = (args["textureId"] as? NSNumber)?.int64Value else {
          result(FlutterError(code: "BAD_ARGS", message: "textureId missing", details: nil))
          return
        }
        if let texture = live.removeValue(forKey: id) {
          texture.drop()
          textures.unregisterTexture(id)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
