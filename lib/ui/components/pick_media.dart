import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import 'package:cleona/core/media/transient_files.dart';

/// What the user may pick from the photo library.
enum PickMediaKind { image, imageOrVideo }

/// The iOS runner's export step (`ios/Runner/AppDelegate.swift`,
/// `MediaExportHandler`): `compatibleMedia` with `{'path': …}` answers the
/// path of a file every platform plays — a video as MP4 with H.264 video
/// and AAC audio, anything else (a picture) unchanged.
const MethodChannel mediaExportChannel =
    MethodChannel('chat.cleona/media_export');

/// A video picked on iOS could not be brought into the form every platform
/// plays (S462 E-3); nothing is sent. [code] is the runner's error code.
class MediaExportFailed implements Exception {
  MediaExportFailed(this.code, [this.message]);
  final String code;
  final String? message;
  @override
  String toString() => 'MediaExportFailed($code: $message)';
}

/// Lets the user pick ONE picture (or picture/video) from the library and
/// returns the path of the picked file, or null when nothing was picked —
/// the ONE way the app picks pictures and videos from the library.
///
/// On iOS this goes through `image_picker`, everywhere else through
/// `file_picker` as before. Reason (S461 E-12, S411 section 5 way (b)): the
/// iOS build compiles `file_picker` without its media part
/// (`Pod::PICKER_MEDIA = false` in `ios/Podfile`), because that part pulls
/// in DKImagePickerController/DKCamera and with it CoreLocation — Cleona
/// uses no location (v4_2 §23.5, §23.9 K23-2). Without the media part
/// `file_picker` answers `FileType.image`/`video`/`media` on iOS with
/// "Unsupported picker type".
///
/// `image_picker` hands a video over in the form it was recorded in (HEVC
/// on current iPhones) — a Windows receiver without the HEVC extension
/// cannot play that (S462 F10-Q, owner E-3). So on iOS a pick that may be a
/// video goes through the runner's export step ([mediaExportChannel])
/// before it is handed on; the copy `image_picker` made is then discarded
/// (it lies in the app's private temp directory, [TransientFiles]).
/// Pictures are not re-encoded: `image_picker` already turns HEIC into JPEG.
/// Throws [MediaExportFailed] when the export step fails.
Future<String?> pickMediaPath(
  PickMediaKind kind, {
  @visibleForTesting FilePicker? filePicker,
  @visibleForTesting ImagePicker? imagePicker,
  @visibleForTesting bool? isIOS,
  @visibleForTesting MethodChannel? exportChannel,
  @visibleForTesting void Function(String path)? discard,
}) async {
  if (isIOS ?? Platform.isIOS) {
    final picker = imagePicker ?? ImagePicker();
    final file = switch (kind) {
      PickMediaKind.image => await picker.pickImage(source: ImageSource.gallery),
      PickMediaKind.imageOrVideo => await picker.pickMedia(),
    };
    final picked = file?.path;
    if (picked == null || kind == PickMediaKind.image) return picked;
    return compatibleMediaPath(picked,
        channel: exportChannel, discard: discard);
  }
  final result = await (filePicker ?? FilePicker.platform).pickFiles(
    type: switch (kind) {
      PickMediaKind.image => FileType.image,
      PickMediaKind.imageOrVideo => FileType.media,
    },
    allowMultiple: false,
  );
  return result?.files.firstOrNull?.path;
}

/// Runs the iOS export step on [path] (see [pickMediaPath]). Returns the
/// path to send: [path] itself when the runner left it unchanged, else the
/// exported file — then [path] is discarded. On failure [path] is
/// discarded as well (nothing will be sent) and [MediaExportFailed] thrown.
@visibleForTesting
Future<String> compatibleMediaPath(
  String path, {
  MethodChannel? channel,
  void Function(String path)? discard,
}) async {
  final drop = discard ?? (String p) => TransientFiles.discardSurface(p);
  final String? out;
  try {
    out = await (channel ?? mediaExportChannel)
        .invokeMethod<String>('compatibleMedia', {'path': path});
  } on PlatformException catch (e) {
    drop(path);
    throw MediaExportFailed(e.code, e.message);
  } on MissingPluginException catch (e) {
    drop(path);
    throw MediaExportFailed('missing_channel', e.message);
  }
  if (out == null || out.isEmpty) {
    drop(path);
    throw MediaExportFailed('empty_answer');
  }
  if (out != path) drop(path);
  return out;
}
