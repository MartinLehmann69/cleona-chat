/// Where "copy to clipboard" on a medium of the chat has an effect (S436,
/// S414-12 2b). Pure Dart, so that `smoke_clipboard_dib` proves the rule
/// without Flutter; `ClipboardHelper.canCopyMedia` applies it to the running
/// platform.
class MediaCopyPolicy {
  MediaCopyPolicy._();

  /// Image types that go onto the Windows clipboard as a bitmap: what
  /// `ClipboardDib.fromImageBytes` decodes.
  static const Set<String> windowsImageTypes = {
    'image/png', 'image/jpeg', 'image/gif', 'image/bmp', 'image/webp',
    'image/tiff',
  };

  /// [os] is a value of `Platform.operatingSystem`.
  ///
  /// - Linux: every medium; the bytes go with their MIME type to `wl-copy`
  ///   or `xclip` over standard input.
  /// - Windows: images only, as `CF_DIB` from memory. A file on the
  ///   clipboard (`CF_HDROP`) would need the decrypted file on the disk,
  ///   which §21.4.2 forbids; other media have no clipboard format.
  /// - macOS, Android, iOS: no. The only thing the item could put there is
  ///   the name of a file that does not exist (the medium lies encrypted
  ///   under `<name>.cmenc`). "Share" and "Save" remain.
  static bool canCopyMediaOn(String os, String? mimeType) {
    if (mimeType == null || mimeType.isEmpty) return false;
    switch (os) {
      case 'linux':
        return true;
      case 'windows':
        return windowsImageTypes.contains(mimeType.toLowerCase());
      default:
        return false;
    }
  }
}
