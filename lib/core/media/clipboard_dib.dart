import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Device-independent bitmaps (DIB) as the Windows clipboard carries them
/// (`CF_DIB`, `CF_DIBV5`), converted to and from ordinary image files.
///
/// Pure Dart without `dart:ffi`: the Win32 calls live in
/// `clipboard_windows.dart`; everything here runs on any platform, so the
/// smoke `smoke_clipboard_dib` proves it on Linux (S436, S414-12 2a/2b).
///
/// A DIB is a BMP without its 14-byte `BITMAPFILEHEADER`: a `BITMAPINFOHEADER`
/// (40 bytes) or one of its extensions (V4 = 108, V5 = 124 bytes) or the old
/// `BITMAPCOREHEADER` (12 bytes), optional colour masks and palette, then the
/// pixel rows, each padded to 4 bytes, bottom-up unless the height is negative.
class ClipboardDib {
  ClipboardDib._();

  static const int _biRgb = 0;
  static const int _biBitfields = 3;
  static const int _biAlphaBitfields = 6;

  /// The header fields this file needs, or `null` for a DIB too short or
  /// malformed to describe its own pixels.
  static _DibHeader? _header(Uint8List dib) {
    if (dib.length < 12) return null;
    final v = ByteData.sublistView(dib);
    final biSize = v.getUint32(0, Endian.little);
    if (biSize == 12) {
      // BITMAPCOREHEADER: 16-bit sizes, palette entries of 3 bytes.
      final bitCount = v.getUint16(10, Endian.little);
      final paletteEntries = bitCount <= 8 ? 1 << bitCount : 0;
      return _DibHeader(
        headerSize: 12,
        width: v.getUint16(4, Endian.little),
        height: v.getInt16(6, Endian.little),
        bitCount: bitCount,
        compression: _biRgb,
        externalMaskBytes: 0,
        paletteBytes: paletteEntries * 3,
      );
    }
    if (biSize < 40 || dib.length < biSize) return null;
    final bitCount = v.getUint16(14, Endian.little);
    final compression = v.getUint32(16, Endian.little);
    final clrUsed = v.getUint32(32, Endian.little);
    final paletteEntries =
        clrUsed != 0 ? clrUsed : (bitCount <= 8 ? 1 << bitCount : 0);
    // Only the plain 40-byte header keeps its masks behind itself; from V2
    // on (52 bytes and more) they are part of the header.
    var externalMaskBytes = 0;
    if (biSize == 40) {
      if (compression == _biBitfields) externalMaskBytes = 12;
      if (compression == _biAlphaBitfields) externalMaskBytes = 16;
    }
    return _DibHeader(
      headerSize: biSize,
      width: v.getInt32(4, Endian.little),
      height: v.getInt32(8, Endian.little),
      bitCount: bitCount,
      compression: compression,
      externalMaskBytes: externalMaskBytes,
      paletteBytes: paletteEntries * 4,
    );
  }

  /// Prepends the `BITMAPFILEHEADER`, which turns a DIB into a `.bmp` file.
  /// Returns `null` for a malformed DIB.
  static Uint8List? toBmp(Uint8List dib) {
    final h = _header(dib);
    if (h == null) return null;
    final out = Uint8List(14 + dib.length);
    final v = ByteData.sublistView(out);
    out[0] = 0x42; // 'B'
    out[1] = 0x4D; // 'M'
    v.setUint32(2, out.length, Endian.little);
    v.setUint32(10, 14 + h.pixelOffset, Endian.little);
    out.setRange(14, out.length, dib);
    return out;
  }

  /// Decodes a DIB into an image, or `null` if it cannot be read.
  ///
  /// The uncompressed 16/24/32-bit layouts (`BI_RGB`, `BI_BITFIELDS`,
  /// `BI_ALPHABITFIELDS`) — what screenshots and browsers put on the
  /// clipboard — are read here directly, because of the alpha rule below.
  /// Everything else (palettes, RLE) goes through the BMP decoder of the
  /// `image` package.
  ///
  /// Alpha: in a 32-bit `BI_RGB` DIB the fourth byte is "reserved" and is
  /// zero in a screenshot. Taken as alpha, the picture would be fully
  /// transparent. So an alpha channel counts only if at least one pixel has a
  /// non-zero value in it; otherwise every pixel is opaque.
  static img.Image? decode(Uint8List dib) {
    final h = _header(dib);
    if (h == null || h.width <= 0 || h.height == 0) return null;
    final direct = (h.bitCount == 16 || h.bitCount == 24 || h.bitCount == 32) &&
        (h.compression == _biRgb ||
            (h.bitCount != 24 &&
                (h.compression == _biBitfields ||
                    h.compression == _biAlphaBitfields)));
    if (!direct) return _decodeViaBmp(dib);

    final width = h.width;
    final height = h.height.abs();
    final topDown = h.height < 0;
    final stride = ((width * h.bitCount + 31) ~/ 32) * 4;
    final start = h.pixelOffset;
    if (start + stride * height > dib.length) return null;

    final v = ByteData.sublistView(dib);
    int rMask, gMask, bMask, aMask;
    if (h.compression == _biRgb) {
      if (h.bitCount == 16) {
        rMask = 0x7C00;
        gMask = 0x03E0;
        bMask = 0x001F;
        aMask = 0;
      } else {
        rMask = 0x00FF0000;
        gMask = 0x0000FF00;
        bMask = 0x000000FF;
        aMask = h.bitCount == 32 ? 0xFF000000 : 0;
      }
    } else {
      // Masks follow the 40-byte header, or sit at the same offset inside a
      // longer one.
      if (40 + 12 > dib.length) return null;
      rMask = v.getUint32(40, Endian.little);
      gMask = v.getUint32(44, Endian.little);
      bMask = v.getUint32(48, Endian.little);
      final hasAlphaMask =
          h.compression == _biAlphaBitfields || h.headerSize >= 56;
      aMask = hasAlphaMask && 56 <= dib.length
          ? v.getUint32(52, Endian.little)
          : 0;
    }
    final r = _Channel(rMask), g = _Channel(gMask), b = _Channel(bMask);
    final a = _Channel(aMask);

    final rgba = Uint8List(width * height * 4);
    var anyAlpha = false;
    for (var y = 0; y < height; y++) {
      final row = start + (topDown ? y : height - 1 - y) * stride;
      for (var x = 0; x < width; x++) {
        final int px;
        if (h.bitCount == 32) {
          px = v.getUint32(row + x * 4, Endian.little);
        } else if (h.bitCount == 24) {
          final o = row + x * 3;
          px = dib[o] | (dib[o + 1] << 8) | (dib[o + 2] << 16);
        } else {
          px = v.getUint16(row + x * 2, Endian.little);
        }
        final o = (y * width + x) * 4;
        rgba[o] = r.read(px);
        rgba[o + 1] = g.read(px);
        rgba[o + 2] = b.read(px);
        final alpha = a.read(px);
        rgba[o + 3] = alpha;
        if (alpha != 0) anyAlpha = true;
      }
    }
    if (!anyAlpha) {
      for (var o = 3; o < rgba.length; o += 4) {
        rgba[o] = 0xFF;
      }
    }
    return img.Image.fromBytes(
        width: width, height: height, bytes: rgba.buffer, numChannels: 4);
  }

  static img.Image? _decodeViaBmp(Uint8List dib) {
    final bmp = toBmp(dib);
    if (bmp == null) return null;
    try {
      return img.decodeBmp(bmp);
    } catch (_) {
      return null;
    }
  }

  /// A DIB from the clipboard as a PNG file — what the chat then shows and
  /// sends like any pasted image (a BMP of a full-screen screenshot is
  /// several megabytes, the PNG a fraction of it). `null` if unreadable.
  static Uint8List? toPng(Uint8List dib) {
    final image = decode(dib);
    if (image == null) return null;
    return Uint8List.fromList(img.encodePng(image));
  }

  /// Any image file the `image` package decodes (PNG, JPEG, GIF, BMP, WebP,
  /// TIFF) as a `CF_DIB`: `BITMAPINFOHEADER`, 32 bit `BI_RGB`, bottom-up, BGRA
  /// rows. Windows synthesises `CF_DIBV5` and `CF_BITMAP` from it for every
  /// program that asks for those. `null` if the bytes are no decodable image.
  static Uint8List? fromImageBytes(Uint8List encoded) {
    img.Image? image;
    try {
      image = img.decodeImage(encoded);
    } catch (_) {
      return null;
    }
    if (image == null || image.width <= 0 || image.height <= 0) return null;
    image = img.bakeOrientation(image);
    final width = image.width;
    final height = image.height;
    final out = Uint8List(40 + width * height * 4);
    final v = ByteData.sublistView(out);
    v.setUint32(0, 40, Endian.little); // biSize
    v.setInt32(4, width, Endian.little);
    v.setInt32(8, height, Endian.little); // positive = bottom-up
    v.setUint16(12, 1, Endian.little); // biPlanes
    v.setUint16(14, 32, Endian.little); // biBitCount
    v.setUint32(16, _biRgb, Endian.little);
    v.setUint32(20, width * height * 4, Endian.little); // biSizeImage
    for (var y = 0; y < height; y++) {
      var o = 40 + (height - 1 - y) * width * 4;
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, y);
        out[o] = _to8(p.bNormalized);
        out[o + 1] = _to8(p.gNormalized);
        out[o + 2] = _to8(p.rNormalized);
        out[o + 3] = image.hasAlpha ? _to8(p.aNormalized) : 0xFF;
        o += 4;
      }
    }
    return out;
  }

  static int _to8(num normalized) =>
      (normalized * 255).round().clamp(0, 255).toInt();
}

class _DibHeader {
  final int headerSize;
  final int width;
  final int height;
  final int bitCount;
  final int compression;
  final int externalMaskBytes;
  final int paletteBytes;

  const _DibHeader({
    required this.headerSize,
    required this.width,
    required this.height,
    required this.bitCount,
    required this.compression,
    required this.externalMaskBytes,
    required this.paletteBytes,
  });

  /// Offset of the first pixel row from the start of the DIB.
  int get pixelOffset => headerSize + externalMaskBytes + paletteBytes;
}

/// One colour channel described by a bit mask, scaled to 8 bits.
class _Channel {
  final int mask;
  final int shift;
  final int max;

  factory _Channel(int mask) {
    if (mask == 0) return const _Channel._(0, 0, 0);
    var shift = 0;
    while ((mask >> shift) & 1 == 0) {
      shift++;
    }
    return _Channel._(mask, shift, mask >> shift);
  }

  const _Channel._(this.mask, this.shift, this.max);

  int read(int px) {
    if (mask == 0) return 0;
    final raw = (px & mask) >> shift;
    return max == 0xFF ? raw : (raw * 255 + max ~/ 2) ~/ max;
  }
}
