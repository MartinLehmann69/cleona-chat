// cleona-play --media: plays ONE voice message (or any audio the system can
// decode) from a URL and exits -- the Windows counterpart of `ffplay`/`ffprobe`
// in the desktop branch of the chat's audio player
// (lib/ui/screens/chat_screen.dart `_AudioPlayerWidgetState`).
//
// Why this exists: a voice message is AAC-LC in an MPEG-4 container
// (`record`, `AudioEncoder.aacLc`, v4_2 §27.6). Windows ships no `ffplay`, and
// v4_2 §27.7 allows Windows no external programs besides the bundled helpers
// (`cleona-play.exe`, `cleona-notify.exe`). The AAC decoder of Windows itself
// (Media Foundation) reads it -- no decoder of our own, nothing to bundle.
//
// The attachment is encrypted at rest; the GUI hands a loopback URL of
// `MediaVault` (http://127.0.0.1:<port>/..., Range requests answered), so the
// plain text never reaches the disk -- the same URL `ffplay` reads on Linux.
//
// Output: waveOut, fed sample by sample while decoding -- memory stays bounded
// whatever the length of the message. Ending the process ends the sound (the
// GUI kills it on pause, like `ffplay`).
//
// cleona-play --decode-wav: the same reader for voice transcription, the
// Windows counterpart of `ffmpeg -ar 16000 -ac 1 -f wav` in
// lib/core/archive/voice_transcription_service.dart (S436 R-11b). The daemon
// hands the same loopback URL and a path in the identity's transient
// directory; the result is a 16 kHz mono PCM WAV file.
//
// Media Foundation documentation:
//   Source Reader      https://learn.microsoft.com/windows/win32/medfound/source-reader
//   MF_PD_DURATION     https://learn.microsoft.com/windows/win32/medfound/mf-pd-duration-attribute
//   SetCurrentPosition https://learn.microsoft.com/windows/win32/api/mfreadwrite/nf-mfreadwrite-imfsourcereader-setcurrentposition
//   waveOutWrite       https://learn.microsoft.com/windows/win32/api/mmeapi/nf-mmeapi-waveoutwrite

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <propvarutil.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cleona_play_media.h"
#include "cleona_play_wav.h"

namespace {

// Exit codes shared with cleona_play.c.
constexpr int kExitOk = 0;
constexpr int kExitOpen = 3;
constexpr int kExitDecode = 4;
constexpr int kExitDevice = 5;
constexpr int kExitFormat = 6;
constexpr int kExitMemory = 7;
constexpr int kExitPlatform = 8;

// Queued output buffers. Each holds one decoded sample (AAC: 1024 frames,
// about 21-23 ms); eight keep ~170 ms in flight.
constexpr int kBuffers = 8;

// --decode-wav holds the whole message as mono samples at the source rate
// before it filters and resamples. The cap bounds what a hostile or broken
// stream can make this process allocate: 32 Mi samples (64 MiB) is about
// 11 min at 48 kHz. The daemon drops a message longer than
// `maxAudioDurationSec` (default 300 s) after the conversion anyway.
constexpr size_t kMaxMonoSamples = size_t{32} * 1024 * 1024;

template <typename T>
void release(T** p) {
  if (*p != nullptr) {
    (*p)->Release();
    *p = nullptr;
  }
}

// One COM + Media Foundation session for the life of the process.
struct MfSession {
  bool com = false;
  bool mf = false;
  ~MfSession() {
    if (mf) MFShutdown();
    if (com) CoUninitialize();
  }
  bool start() {
    com = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
    if (!com) return false;
    mf = SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_LITE));
    return mf;
  }
};

// Opens [url] and sets the first audio stream to 16-bit PCM output.
int open_reader(const wchar_t* url, IMFSourceReader** out) {
  IMFSourceReader* reader = nullptr;
  if (FAILED(MFCreateSourceReaderFromURL(url, nullptr, &reader))) {
    return kExitOpen;
  }
  const DWORD audio = static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM);
  reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS),
                             FALSE);
  if (FAILED(reader->SetStreamSelection(audio, TRUE))) {
    release(&reader);
    return kExitFormat;
  }
  IMFMediaType* pcm = nullptr;
  if (FAILED(MFCreateMediaType(&pcm))) {
    release(&reader);
    return kExitMemory;
  }
  pcm->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
  pcm->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
  pcm->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
  const HRESULT set = reader->SetCurrentMediaType(audio, nullptr, pcm);
  release(&pcm);
  if (FAILED(set)) {
    release(&reader);
    return kExitFormat;
  }
  *out = reader;
  return kExitOk;
}

// Duration of the presentation in milliseconds, or -1.
int64_t duration_ms(IMFSourceReader* reader) {
  PROPVARIANT var;
  PropVariantInit(&var);
  int64_t ms = -1;
  if (SUCCEEDED(reader->GetPresentationAttribute(
          static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION,
          &var)) &&
      var.vt == VT_UI8) {
    ms = static_cast<int64_t>(var.uhVal.QuadPart / 10000);  // 100 ns units
  }
  PropVariantClear(&var);
  return ms;
}

void write_stdout(const char* text) {
  const HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
  if (out == nullptr || out == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  WriteFile(out, text, static_cast<DWORD>(strlen(text)), &written, nullptr);
}

// Measurement S453 NT2-1 (no behaviour change): one line on stderr where the
// decode loop gives up or stops at a type change it cannot follow (S454
// NT2-1) -- which place, HRESULT,
// reader flags, ReadSample calls so far, frames so far, rate and channels.
// No path, no URL: only numbers. The caller (`WindowsAudioDecoder.decodeToWav`,
// `_AudioPlayerWidgetState._desktopPlay`) logs what arrives.
void note(const char* mode, const char* what, HRESULT hr, DWORD flags,
          size_t reads, size_t frames, UINT32 rate, UINT32 channels) {
  const HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
  if (err == nullptr || err == INVALID_HANDLE_VALUE) return;
  char line[200];
  _snprintf_s(line, sizeof(line), _TRUNCATE,
              "%s: %s hr=0x%08lx flags=0x%lx reads=%zu frames=%zu rate=%u "
              "ch=%u\n",
              mode, what, static_cast<unsigned long>(hr),
              static_cast<unsigned long>(flags), reads, frames, rate,
              channels);
  DWORD written = 0;
  WriteFile(err, line, static_cast<DWORD>(strlen(line)), &written, nullptr);
}

// Rate, channels and (if [bits] is given) bits per sample of the current
// output type of the audio stream; zeros for what cannot be read. Media
// Foundation may change this type while reading: ReadSample then sets
// MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED and the sample it delivers with
// the flag is already in the new type, so the loops read the type again.
// The AAC decoder does this with the FIRST sample of a stream with implicit
// SBR/PS signalling: it starts at twice the rate in stereo and corrects that
// with the first decoded frame (S454 NT2-1, 32000 Hz/2 -> 16000 Hz/1).
void stream_format(IMFSourceReader* reader, UINT32* rate, UINT32* channels,
                   UINT32* bits = nullptr) {
  *rate = 0;
  *channels = 0;
  if (bits != nullptr) *bits = 0;
  IMFMediaType* type = nullptr;
  if (FAILED(reader->GetCurrentMediaType(
          static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), &type))) {
    return;
  }
  type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, rate);
  type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, channels);
  if (bits != nullptr) type->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, bits);
  release(&type);
}

// The source formats --decode-wav converts: 16-bit PCM, 1..8 channels,
// 8..192 kHz.
bool decodable_format(UINT32 rate, UINT32 channels, UINT32 bits) {
  return channels >= 1 && channels <= 8 && rate >= 8000 && rate <= 192000 &&
         bits == 16;
}

void apply_volume(uint8_t* pcm, DWORD bytes, double volume) {
  if (volume >= 1.0) return;
  const int32_t gain = static_cast<int32_t>(volume * 65536.0 + 0.5);
  for (DWORD i = 0; i + 1 < bytes; i += 2) {
    const int16_t s = static_cast<int16_t>(
        static_cast<uint16_t>(pcm[i]) | (static_cast<uint16_t>(pcm[i + 1]) << 8));
    const int32_t scaled = (static_cast<int32_t>(s) * gain) / 65536;
    pcm[i] = static_cast<uint8_t>(scaled & 0xff);
    pcm[i + 1] = static_cast<uint8_t>((scaled >> 8) & 0xff);
  }
}

struct Output {
  HWAVEOUT device = nullptr;
  HANDLE done = nullptr;  // signalled by waveOut whenever a buffer finished
  WAVEHDR headers[kBuffers] = {};
  uint8_t* data[kBuffers] = {};
  DWORD capacity[kBuffers] = {};

  ~Output() {
    if (device != nullptr) {
      waveOutReset(device);
      for (int i = 0; i < kBuffers; i++) {
        if (headers[i].dwFlags & WHDR_PREPARED) {
          waveOutUnprepareHeader(device, &headers[i], sizeof(WAVEHDR));
        }
      }
      waveOutClose(device);
    }
    for (int i = 0; i < kBuffers; i++) HeapFree(GetProcessHeap(), 0, data[i]);
    if (done != nullptr) CloseHandle(done);
  }

  int open(IMFSourceReader* reader) {
    IMFMediaType* type = nullptr;
    if (FAILED(reader->GetCurrentMediaType(
            static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), &type))) {
      return kExitFormat;
    }
    UINT32 channels = 0;
    UINT32 rate = 0;
    type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &channels);
    type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &rate);
    release(&type);
    if (channels < 1 || channels > 2 || rate < 8000 || rate > 192000) {
      return kExitFormat;
    }
    WAVEFORMATEX format = {};
    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = static_cast<WORD>(channels);
    format.nSamplesPerSec = rate;
    format.wBitsPerSample = 16;
    format.nBlockAlign = static_cast<WORD>(channels * 2);
    format.nAvgBytesPerSec = rate * format.nBlockAlign;
    done = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (done == nullptr) return kExitMemory;
    if (waveOutOpen(&device, WAVE_MAPPER, &format,
                    reinterpret_cast<DWORD_PTR>(done), 0,
                    CALLBACK_EVENT) != MMSYSERR_NOERROR) {
      device = nullptr;
      return kExitDevice;
    }
    return kExitOk;
  }

  // A buffer that is not queued, waiting for one if all are.
  int free_slot() {
    for (;;) {
      for (int i = 0; i < kBuffers; i++) {
        if (!(headers[i].dwFlags & WHDR_PREPARED) ||
            (headers[i].dwFlags & WHDR_DONE)) {
          return i;
        }
      }
      WaitForSingleObject(done, INFINITE);
    }
  }

  int queue(const uint8_t* pcm, DWORD bytes, double volume) {
    const int i = free_slot();
    WAVEHDR* h = &headers[i];
    if (h->dwFlags & WHDR_PREPARED) {
      waveOutUnprepareHeader(device, h, sizeof(WAVEHDR));
    }
    if (capacity[i] < bytes) {
      HeapFree(GetProcessHeap(), 0, data[i]);
      data[i] = static_cast<uint8_t*>(HeapAlloc(GetProcessHeap(), 0, bytes));
      capacity[i] = data[i] == nullptr ? 0 : bytes;
      if (data[i] == nullptr) return kExitMemory;
    }
    memcpy(data[i], pcm, bytes);
    apply_volume(data[i], bytes, volume);
    ZeroMemory(h, sizeof(WAVEHDR));
    h->lpData = reinterpret_cast<LPSTR>(data[i]);
    h->dwBufferLength = bytes;
    if (waveOutPrepareHeader(device, h, sizeof(WAVEHDR)) != MMSYSERR_NOERROR ||
        waveOutWrite(device, h, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
      return kExitDevice;
    }
    return kExitOk;
  }

  // Returns when every queued buffer has been played.
  void drain() {
    for (;;) {
      bool busy = false;
      for (int i = 0; i < kBuffers; i++) {
        if ((headers[i].dwFlags & WHDR_PREPARED) &&
            !(headers[i].dwFlags & WHDR_DONE)) {
          busy = true;
        }
      }
      if (!busy) return;
      WaitForSingleObject(done, 200);
    }
  }
};

int play(IMFSourceReader* reader, int64_t start_ms, double volume) {
  if (start_ms > 0) {
    PROPVARIANT pos;
    InitPropVariantFromInt64(start_ms * 10000, &pos);  // 100 ns units
    reader->SetCurrentPosition(GUID_NULL, pos);
    PropVariantClear(&pos);
  }
  // The device is opened with the first sample that carries audio, in the
  // type that sample is in: a type change before it (S454 NT2-1) needs
  // nothing but the new type.
  Output out;

  // Measurement S453 NT2-1: format the device was opened with, and what was
  // queued so far.
  UINT32 rate = 0;
  UINT32 channels = 0;
  size_t reads = 0;
  size_t queued_bytes = 0;

  bool any = false;  // a buffer is queued, hence the device is open
  for (;;) {
    DWORD flags = 0;
    IMFSample* sample = nullptr;
    if (FAILED(reader->ReadSample(
            static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0,
            nullptr, &flags, nullptr, &sample))) {
      return kExitDecode;
    }
    reads++;
    if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
      release(&sample);
      break;
    }
    // A type change before the first queued buffer needs nothing: the device
    // is not open yet and opens below with the new type, and the sample is
    // played. After it, an open waveOut device cannot follow the change;
    // what came so far is played.
    if ((flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) != 0 && any) {
      const size_t frames =
          channels == 0 ? 0 : queued_bytes / (size_t{2} * channels);
      note("media", "type changed after audio, stop (old type)", S_OK, flags,
           reads, frames, rate, channels);
      UINT32 new_rate = 0;
      UINT32 new_channels = 0;
      stream_format(reader, &new_rate, &new_channels);
      note("media", "type changed after audio, stop (new type)", S_OK, flags,
           reads, frames, new_rate, new_channels);
      release(&sample);
      break;
    }
    if (sample == nullptr) continue;
    IMFMediaBuffer* buffer = nullptr;
    if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) {
      release(&sample);
      return kExitDecode;
    }
    BYTE* bytes = nullptr;
    DWORD length = 0;
    int queued = kExitOk;
    if (SUCCEEDED(buffer->Lock(&bytes, nullptr, &length))) {
      if (length > 0) {
        if (!any) {
          // First audio: open the device in the current type.
          queued = out.open(reader);
          if (queued == kExitOk) stream_format(reader, &rate, &channels);
        }
        if (queued == kExitOk) {
          queued = out.queue(bytes, length, volume);
          any = true;
          queued_bytes += length;
        }
      }
      buffer->Unlock();
    }
    release(&buffer);
    release(&sample);
    if (queued != kExitOk) return queued;
  }
  out.drain();
  return any ? kExitOk : kExitDecode;
}

// Mono samples at the source rate, grown as the decoder delivers them.
struct MonoBuffer {
  int16_t* data = nullptr;
  size_t size = 0;      // samples in use
  size_t capacity = 0;  // samples allocated

  ~MonoBuffer() { free(data); }

  // Room for [more] samples after the ones in use; kExitFormat beyond the cap.
  int reserve(size_t more) {
    if (more > kMaxMonoSamples - size) return kExitFormat;
    const size_t need = size + more;
    if (need <= capacity) return kExitOk;
    size_t grown = capacity == 0 ? size_t{1} << 16 : capacity;
    while (grown < need) grown *= 2;
    if (grown > kMaxMonoSamples) grown = kMaxMonoSamples;
    void* bigger = realloc(data, grown * sizeof(int16_t));
    if (bigger == nullptr) return kExitMemory;
    data = static_cast<int16_t*>(bigger);
    capacity = grown;
    return kExitOk;
  }
};

// Writes [length] bytes to a new file at [path]; a partial file is removed.
int write_file(const wchar_t* path, const uint8_t* bytes, size_t length) {
  if (length > MAXDWORD) return kExitFormat;
  const HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, nullptr,
                                  CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return kExitOpen;
  DWORD written = 0;
  const BOOL wrote =
      WriteFile(file, bytes, static_cast<DWORD>(length), &written, nullptr);
  const BOOL closed = CloseHandle(file);
  if (!wrote || !closed || written != length) {
    DeleteFileW(path);
    return kExitOpen;
  }
  return kExitOk;
}

// Reads the whole stream, mixes it to mono, resamples it to 16 kHz
// (cleona_play_wav.c, the arithmetic of the Android decoder) and writes one
// PCM WAV file. Nothing is played.
int decode_wav(IMFSourceReader* reader, const wchar_t* wav_path) {
  const DWORD audio = static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM);
  // rate and channels are those of the current type; a type change while
  // reading updates them (below).
  UINT32 channels = 0;
  UINT32 rate = 0;
  UINT32 bits = 0;
  stream_format(reader, &rate, &channels, &bits);
  if (!decodable_format(rate, channels, bits)) return kExitFormat;

  MonoBuffer mono;
  // Measurement S453 NT2-1: ReadSample calls and the last reader flags.
  size_t reads = 0;
  DWORD last_flags = 0;
  for (;;) {
    DWORD flags = 0;
    IMFSample* sample = nullptr;
    const HRESULT read_hr = reader->ReadSample(audio, 0, nullptr, &flags,
                                               nullptr, &sample);
    if (FAILED(read_hr)) {
      note("decode-wav", "ReadSample failed", read_hr, flags, reads, mono.size,
           rate, channels);
      return kExitDecode;
    }
    reads++;
    last_flags = flags;
    if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
      release(&sample);
      break;
    }
    // The sample delivered with this flag is in the new type. Before the
    // first frame, or at the same rate (mixing to mono absorbs a change of
    // channels), the new type is taken over and the sample is converted as
    // usual. One WAV header cannot describe a change of rate after audio;
    // then what came so far is converted, as in play().
    if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) {
      UINT32 new_rate = 0;
      UINT32 new_channels = 0;
      UINT32 new_bits = 0;
      stream_format(reader, &new_rate, &new_channels, &new_bits);
      if (decodable_format(new_rate, new_channels, new_bits) &&
          (mono.size == 0 || new_rate == rate)) {
        rate = new_rate;
        channels = new_channels;
      } else {
        // Also reached with an unusable new type before the first frame.
        note("decode-wav", "type changed, not followed, stop (old type)",
             S_OK, flags, reads, mono.size, rate, channels);
        note("decode-wav", "type changed, not followed, stop (new type)",
             S_OK, flags, reads, mono.size, new_rate, new_channels);
        release(&sample);
        break;
      }
    }
    if (sample == nullptr) continue;
    IMFMediaBuffer* buffer = nullptr;
    const HRESULT converted = sample->ConvertToContiguousBuffer(&buffer);
    if (FAILED(converted)) {
      note("decode-wav", "ConvertToContiguousBuffer failed", converted, flags,
           reads, mono.size, rate, channels);
      release(&sample);
      return kExitDecode;
    }
    BYTE* bytes = nullptr;
    DWORD length = 0;
    int added = kExitOk;
    const HRESULT locked = buffer->Lock(&bytes, nullptr, &length);
    if (SUCCEEDED(locked)) {
      const size_t frames = length / (size_t{2} * channels);
      if (frames > 0) {
        added = mono.reserve(frames);
        if (added == kExitOk) {
          // 16-bit little-endian interleaved, the type open_reader set.
          cleona_speech_mix_mono(reinterpret_cast<const int16_t*>(bytes),
                                 frames, channels, mono.data + mono.size);
          mono.size += frames;
        }
      }
      buffer->Unlock();
    } else {
      note("decode-wav", "Lock failed", locked, flags, reads, mono.size, rate,
           channels);
      added = kExitDecode;
    }
    release(&buffer);
    release(&sample);
    if (added != kExitOk) return added;
  }
  if (mono.size == 0) {
    note("decode-wav", "no audio frames", S_OK, last_flags, reads, mono.size,
         rate, channels);
    return kExitDecode;
  }

  const size_t out_frames = cleona_speech_frames_out(mono.size, rate);
  if (out_frames == 0) {
    note("decode-wav", "no output frames after resampling", S_OK, last_flags,
         reads, mono.size, rate, channels);
    return kExitDecode;
  }
  int16_t* scratch = nullptr;
  if (rate > CLEONA_SPEECH_RATE) {
    scratch = static_cast<int16_t*>(malloc(mono.size * sizeof(int16_t)));
    if (scratch == nullptr) return kExitMemory;
  }
  const size_t pcm_bytes = out_frames * sizeof(int16_t);
  const size_t wav_bytes = CLEONA_PLAY_WAV_HEADER_BYTES + pcm_bytes;
  uint8_t* wav = static_cast<uint8_t*>(malloc(wav_bytes));
  if (wav == nullptr) {
    free(scratch);
    return kExitMemory;
  }
  cleona_speech_resample(
      mono.data, mono.size, rate, scratch,
      reinterpret_cast<int16_t*>(wav + CLEONA_PLAY_WAV_HEADER_BYTES));
  free(scratch);
  cleona_play_write_wav_header(wav, static_cast<uint32_t>(pcm_bytes), 1,
                               CLEONA_SPEECH_RATE);
  const int written = write_file(wav_path, wav, wav_bytes);
  free(wav);
  return written;
}

}  // namespace

extern "C" int cleona_play_media(const wchar_t* url, int probe_only,
                                 long long start_ms, double volume) {
  MfSession session;
  if (!session.start()) return kExitPlatform;
  IMFSourceReader* reader = nullptr;
  const int opened = open_reader(url, &reader);
  if (opened != kExitOk) return opened;
  int result = kExitOk;
  if (probe_only) {
    // Machine-readable: the duration in milliseconds and a newline.
    const int64_t ms = duration_ms(reader);
    if (ms < 0) {
      result = kExitDecode;
    } else {
      char line[32];
      _snprintf_s(line, sizeof(line), _TRUNCATE, "%lld\n",
                  static_cast<long long>(ms));
      write_stdout(line);
    }
  } else {
    result = play(reader, start_ms, volume);
  }
  release(&reader);
  return result;
}

extern "C" int cleona_play_media_decode_wav(const wchar_t* url,
                                            const wchar_t* wav_path) {
  MfSession session;
  if (!session.start()) return kExitPlatform;
  IMFSourceReader* reader = nullptr;
  const int opened = open_reader(url, &reader);
  if (opened != kExitOk) return opened;
  // The reader goes before the session ends Media Foundation.
  const int result = decode_wav(reader, wav_path);
  release(&reader);
  return result;
}
