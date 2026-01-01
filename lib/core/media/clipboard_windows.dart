import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// The Windows clipboard beyond text, through `dart:ffi` on the system
/// libraries `user32.dll`, `kernel32.dll` and `shell32.dll` — no plug-in, no
/// external program (§22.6: clipboard, tray and notifications are
/// platform-native integrations; same pattern as `window_show.dart` and
/// `native_tray_windows.dart`). S436, S414-12 2a/2b.
///
/// Reading: files copied in the Explorer (`CF_HDROP`), a PNG (the registered
/// format `PNG`, written by the snipping tool and browsers), a
/// device-independent bitmap (`CF_DIB`, `CF_DIBV5`; the key "Print" puts
/// only these). Converting a DIB lives in `clipboard_dib.dart`.
///
/// Writing: an image as `CF_DIB`, plus the original PNG under the format
/// `PNG` when there is one (keeps transparency for programs that read it).
/// The bytes go from memory to the clipboard; no file is written (§21.4.2,
/// §23.10 "plaintext in transit").
///
/// The libraries are opened on first use, so importing this file on another
/// platform costs nothing.
class WindowsClipboard {
  WindowsClipboard._();

  static const int _cfDib = 8;
  static const int _cfHdrop = 15;
  static const int _cfDibV5 = 17;
  static const int _gmemMoveable = 0x0002;

  /// Another program may hold the clipboard open for a moment; `OpenClipboard`
  /// then fails. A few short attempts, synchronous, so that the window that
  /// owns the clipboard is created, used and destroyed on one thread.
  static const int _openAttempts = 5;
  static const Duration _openRetryDelay = Duration(milliseconds: 20);

  static final _user32 = DynamicLibrary.open('user32.dll');
  static final _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _shell32 = DynamicLibrary.open('shell32.dll');

  static final _openClipboard = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'OpenClipboard');
  static final _closeClipboard = _user32
      .lookupFunction<Int32 Function(), int Function()>('CloseClipboard');
  static final _emptyClipboard = _user32
      .lookupFunction<Int32 Function(), int Function()>('EmptyClipboard');
  static final _isFormatAvailable = _user32
      .lookupFunction<Int32 Function(Uint32), int Function(int)>(
          'IsClipboardFormatAvailable');
  static final _getClipboardData = _user32
      .lookupFunction<IntPtr Function(Uint32), int Function(int)>(
          'GetClipboardData');
  static final _setClipboardData = _user32.lookupFunction<
      IntPtr Function(Uint32, IntPtr), int Function(int, int)>(
      'SetClipboardData');
  static final _registerFormat = _user32.lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)>('RegisterClipboardFormatW');
  static final _createWindowEx = _user32.lookupFunction<
      IntPtr Function(Uint32, Pointer<Utf16>, Pointer<Utf16>, Uint32, Int32,
          Int32, Int32, Int32, IntPtr, IntPtr, IntPtr, Pointer<Void>),
      int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, int, int, int,
          int, int, int, int, Pointer<Void>)>('CreateWindowExW');
  static final _destroyWindow = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'DestroyWindow');

  static final _globalAlloc = _kernel32.lookupFunction<
      IntPtr Function(Uint32, IntPtr), int Function(int, int)>('GlobalAlloc');
  static final _globalFree = _kernel32
      .lookupFunction<IntPtr Function(IntPtr), int Function(int)>(
          'GlobalFree');
  static final _globalLock = _kernel32.lookupFunction<
      Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>(
      'GlobalLock');
  static final _globalUnlock = _kernel32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'GlobalUnlock');
  static final _globalSize = _kernel32
      .lookupFunction<IntPtr Function(IntPtr), int Function(int)>(
          'GlobalSize');

  static final _dragQueryFile = _shell32.lookupFunction<
      Uint32 Function(IntPtr, Uint32, Pointer<Utf16>, Uint32),
      int Function(int, int, Pointer<Utf16>, int)>('DragQueryFileW');

  static bool _open(int owner) {
    for (var i = 0; i < _openAttempts; i++) {
      if (_openClipboard(owner) != 0) return true;
      sleep(_openRetryDelay);
    }
    return false;
  }

  static int _pngFormat() {
    final name = 'PNG'.toNativeUtf16();
    try {
      return _registerFormat(name);
    } finally {
      calloc.free(name);
    }
  }

  /// What the clipboard holds besides text. Empty fields when the clipboard
  /// cannot be opened or holds none of these formats.
  static ({List<String> files, Uint8List? png, Uint8List? dib}) read() {
    final files = <String>[];
    Uint8List? png;
    Uint8List? dib;
    if (!_open(0)) return (files: files, png: null, dib: null);
    try {
      if (_isFormatAvailable(_cfHdrop) != 0) {
        final drop = _getClipboardData(_cfHdrop);
        if (drop != 0) {
          final count = _dragQueryFile(drop, 0xFFFFFFFF, nullptr, 0);
          for (var i = 0; i < count; i++) {
            final len = _dragQueryFile(drop, i, nullptr, 0) + 1;
            final buf = calloc<Uint16>(len).cast<Utf16>();
            try {
              if (_dragQueryFile(drop, i, buf, len) > 0) {
                files.add(buf.toDartString());
              }
            } finally {
              calloc.free(buf);
            }
          }
        }
      }
      png = _copyGlobal(_pngFormat());
      if (png == null) {
        dib = _copyGlobal(_cfDib) ?? _copyGlobal(_cfDibV5);
      }
    } finally {
      _closeClipboard();
    }
    return (files: files, png: png, dib: dib);
  }

  static Uint8List? _copyGlobal(int format) {
    if (format == 0 || _isFormatAvailable(format) == 0) return null;
    final handle = _getClipboardData(format);
    if (handle == 0) return null;
    final size = _globalSize(handle);
    if (size <= 0) return null;
    final p = _globalLock(handle);
    if (p == nullptr) return null;
    try {
      return Uint8List.fromList(p.asTypedList(size));
    } finally {
      _globalUnlock(handle);
    }
  }

  /// Puts an image on the clipboard: [dib] as `CF_DIB`, and [png] (the
  /// original file, if it is a PNG) under `PNG`. Returns whether the clipboard
  /// took the DIB.
  ///
  /// A clipboard opened without an owner window cannot be written after
  /// `EmptyClipboard` (Win32 documentation of `OpenClipboard`). The owner is
  /// therefore a hidden window of the predefined class `STATIC`, created for
  /// this call and destroyed afterwards; the data stays on the clipboard,
  /// because it is not rendered on request.
  static bool writeImage({required Uint8List dib, Uint8List? png}) {
    final className = 'STATIC'.toNativeUtf16();
    final owner = _createWindowEx(
        0, className, nullptr, 0, 0, 0, 0, 0, 0, 0, 0, nullptr);
    calloc.free(className);
    if (owner == 0) return false;
    try {
      if (!_open(owner)) return false;
      try {
        if (_emptyClipboard() == 0) return false;
        final ok = _setGlobal(_cfDib, dib);
        if (ok && png != null) {
          final cfPng = _pngFormat();
          if (cfPng != 0) _setGlobal(cfPng, png);
        }
        return ok;
      } finally {
        _closeClipboard();
      }
    } finally {
      _destroyWindow(owner);
    }
  }

  /// Copies [bytes] into movable global memory and hands it to the
  /// clipboard. On success the clipboard owns the memory; on failure it is
  /// freed here.
  static bool _setGlobal(int format, Uint8List bytes) {
    final handle = _globalAlloc(_gmemMoveable, bytes.length);
    if (handle == 0) return false;
    final p = _globalLock(handle);
    if (p == nullptr) {
      _globalFree(handle);
      return false;
    }
    p.asTypedList(bytes.length).setAll(0, bytes);
    _globalUnlock(handle);
    if (_setClipboardData(format, handle) == 0) {
      _globalFree(handle);
      return false;
    }
    return true;
  }
}
