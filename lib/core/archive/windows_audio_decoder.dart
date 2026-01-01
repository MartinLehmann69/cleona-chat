/// Audio decoder of voice transcription on Windows (S436 R-11b).
///
/// Voice transcription needs the message as 16 kHz mono 16-bit PCM WAV
/// (`VoiceTranscriptionService._convertToWav`). Linux gets it from `ffmpeg`,
/// Android from `MediaCodec` (`lib/main.dart` `_androidDecodeToWav`). Windows
/// ships no `ffmpeg`, and v4_2 §27.7 allows it only the bundled helpers — so
/// the bundled `cleona-play.exe` decodes it with Media Foundation, the decoder
/// it already plays voice messages with (`--decode-wav`,
/// `windows/cleona_play/cleona_play_media.cpp`), and filters and resamples it
/// with the arithmetic of the Android decoder
/// (`windows/cleona_play/cleona_play_wav.c`).
///
/// Every failure is one log line and `null` — no transcript, no crash, and
/// no `ffmpeg` call.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/platform/process_runner.dart';
import 'package:cleona/core/service/notification_sound_service.dart';

/// The Windows decoder, set as the platform audio decoder of every identity
/// of the daemon (`lib/service_daemon.dart` `_bindAudioDecoder`).
class WindowsAudioDecoder {
  WindowsAudioDecoder._();

  // Purely static, without identity reference -> AppPaths.dataDir (pattern
  // of `ProcessRunner`).
  static final _log =
      CLogger.get('audio-decode', profileDir: AppPaths.dataDir);

  /// Upper bound for one conversion. Decoding is far faster than real time;
  /// the helper caps what it buffers at about 11 min of 48 kHz audio.
  static const Duration timeout = Duration(seconds: 120);

  /// Sample rate the recogniser takes (v4_2 §21.7, whisper.cpp).
  static const int speechRate = 16000;

  /// `STATUS_DLL_NOT_FOUND`: Windows could not load a DLL the helper links
  /// against. On a Windows "N" edition without the Media Feature Pack these
  /// are the Media Foundation DLLs (`mfplat.dll`, `mfreadwrite.dll`).
  static const int statusDllNotFound = 0xC0000135;

  /// [AudioDecoderCallback] for `CleonaService.setPlatformAudioDecoder`:
  /// decodes [inputPath] (a `MediaVault` loopback URL or a path) into
  /// [outputPath] and returns the WAV bytes, or `null`.
  static Future<Uint8List?> decodeToWav(
      String inputPath, String outputPath) async {
    final r = await ProcessRunner.run(
      NotificationSoundService.windowsPlayerPath(AppPaths.bundleDir),
      NotificationSoundService.windowsMediaDecodeArgs(inputPath, outputPath),
      timeout: timeout,
    );
    if (r == null) {
      // ProcessRunner has logged whether the start failed; a timeout it
      // does not log.
      _log.warn('cleona-play --decode-wav gave no result '
          '(not started, or not done within ${timeout.inSeconds} s)');
      return null;
    }
    if (r.exitCode != 0) {
      // Measurement S453 NT2-1: `decode_wav` names on stderr where it gave
      // up (place, HRESULT, flags, counts; no path). CLogger redacts the line.
      final detail = stderrDetail(r.stderr);
      _log.warn('cleona-play --decode-wav failed: ${describeExit(r.exitCode)}'
          '${detail.isEmpty ? '' : ' — stderr: $detail'}');
      return null;
    }
    final file = File(outputPath);
    if (!file.existsSync()) {
      _log.warn('cleona-play --decode-wav exited 0 but wrote no file');
      return null;
    }
    final bytes = await file.readAsBytes();
    final problem = speechWavProblem(bytes);
    if (problem != null) {
      _log.warn('cleona-play --decode-wav wrote an unusable WAV: $problem');
      return null;
    }
    return bytes;
  }

  /// Upper bound for the stderr text taken into one log line.
  static const int stderrMaxChars = 600;

  /// The stderr text of `cleona-play` as one line: trimmed, line breaks as
  /// ` | `, cut at [stderrMaxChars]. Empty if there was none.
  static String stderrDetail(Object? stderr) {
    if (stderr is! String) return '';
    final text = stderr.trim().replaceAll(RegExp(r'\s*[\r\n]+\s*'), ' | ');
    if (text.length <= stderrMaxChars) return text;
    return '${text.substring(0, stderrMaxChars)}…';
  }

  /// What an exit code of `cleona-play --decode-wav` means
  /// (`windows/cleona_play/cleona_play.c`, exit codes).
  static String describeExit(int code) {
    // Dart may report the NTSTATUS signed or unsigned.
    if (code == statusDllNotFound || code == statusDllNotFound - 0x100000000) {
      return 'exit 0xC0000135, a DLL is missing — Media Foundation is not '
          'installed (Windows N without the Media Feature Pack?)';
    }
    final meaning = switch (code) {
      2 => 'usage error',
      3 => 'source or output file cannot be opened',
      4 => 'decode error or no audio',
      6 => 'audio format not supported, or longer than the cap',
      7 => 'out of memory',
      8 => 'Media Foundation cannot be started on this system',
      _ => 'unexpected exit code',
    };
    return 'exit $code, $meaning';
  }

  /// `null` if [wav] is a RIFF/WAVE file with PCM format, one channel,
  /// 16 kHz, 16 bits per sample and a non-empty `data` chunk — what
  /// `VoiceTranscriptionService._extractWavSamples` reads as 16 kHz samples.
  /// Otherwise the reason.
  static String? speechWavProblem(Uint8List wav) {
    if (wav.length < 44) return 'shorter than a WAV header (${wav.length} bytes)';
    final view = ByteData.sublistView(wav);
    if (String.fromCharCodes(wav, 0, 4) != 'RIFF' ||
        String.fromCharCodes(wav, 8, 12) != 'WAVE') {
      return 'not a RIFF/WAVE file';
    }
    var offset = 12;
    var fmtSeen = false;
    while (offset + 8 <= wav.length) {
      final id = String.fromCharCodes(wav, offset, offset + 4);
      final size = view.getUint32(offset + 4, Endian.little);
      final body = offset + 8;
      if (id == 'fmt ') {
        if (size < 16 || body + 16 > wav.length) return 'fmt chunk too short';
        final format = view.getUint16(body, Endian.little);
        final channels = view.getUint16(body + 2, Endian.little);
        final rate = view.getUint32(body + 4, Endian.little);
        final bits = view.getUint16(body + 14, Endian.little);
        if (format != 1) return 'format tag $format, not PCM (1)';
        if (channels != 1) return '$channels channels, not mono';
        if (rate != speechRate) return '$rate Hz, not $speechRate Hz';
        if (bits != 16) return '$bits bits per sample, not 16';
        fmtSeen = true;
      } else if (id == 'data') {
        if (!fmtSeen) return 'data chunk before the fmt chunk';
        if (size == 0) return 'empty data chunk';
        if (body + size > wav.length) {
          return 'data chunk ($size bytes) longer than the file';
        }
        return null;
      }
      offset = body + size + (size.isOdd ? 1 : 0);
    }
    return fmtSeen ? 'no data chunk' : 'no fmt chunk';
  }
}
