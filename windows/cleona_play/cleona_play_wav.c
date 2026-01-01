// WAV header and speech PCM for cleona-play.
//
// The header writer serves the Ogg path (cleona_play.c, PlaySound plays an
// in-memory WAV image) and --decode-wav (cleona_play_media.cpp).
//
// The speech part turns decoded audio into what whisper.cpp takes: 16 kHz,
// mono, 16-bit PCM. It is the same arithmetic as the Android decoder
// (android/app/src/main/kotlin/chat/cleona/cleona/MainActivity.kt
// `resamplePcm`/`lowPass`), so that a voice message reaches the recogniser
// the same way on both platforms: mix to mono, low-pass when decimating, then
// linear interpolation. Without the low-pass everything above 8 kHz of a
// 44.1/48 kHz recording folds back into the speech band (docs/ARCHIVE.md
// 2.3.1).

#include "cleona_play_wav.h"

#include <math.h>
#include <string.h>

// Low-pass of the Android decoder: 79 taps, cutoff at 85 % of the 8 kHz
// destination Nyquist frequency. Flat to 6 kHz (-0.5 dB), -38 to -43 dB at
// 8 kHz, -80 dB and beyond above 10 kHz (measured for 44.1 and 48 kHz
// sources, MainActivity.kt).
#define CLEONA_SPEECH_TAPS 79
#define CLEONA_SPEECH_CUTOFF_FACTOR 0.425

static const double kPi = 3.14159265358979323846;

static void put_u16(uint8_t* p, uint32_t v) {
  p[0] = (uint8_t)(v & 0xff);
  p[1] = (uint8_t)((v >> 8) & 0xff);
}

static void put_u32(uint8_t* p, uint32_t v) {
  p[0] = (uint8_t)(v & 0xff);
  p[1] = (uint8_t)((v >> 8) & 0xff);
  p[2] = (uint8_t)((v >> 16) & 0xff);
  p[3] = (uint8_t)((v >> 24) & 0xff);
}

void cleona_play_write_wav_header(uint8_t* h, uint32_t pcm_bytes,
                                  uint32_t channels, uint32_t rate) {
  const uint32_t block_align = channels * 2;
  memcpy(h, "RIFF", 4);
  put_u32(h + 4, 36 + pcm_bytes);
  memcpy(h + 8, "WAVE", 4);
  memcpy(h + 12, "fmt ", 4);
  put_u32(h + 16, 16);
  put_u16(h + 20, 1);
  put_u16(h + 22, channels);
  put_u32(h + 24, rate);
  put_u32(h + 28, rate * block_align);
  put_u16(h + 32, block_align);
  put_u16(h + 34, 16);
  memcpy(h + 36, "data", 4);
  put_u32(h + 40, pcm_bytes);
}

void cleona_speech_mix_mono(const int16_t* in, size_t frames,
                            uint32_t channels, int16_t* out) {
  if (channels == 1) {
    memcpy(out, in, frames * sizeof(int16_t));
    return;
  }
  for (size_t i = 0; i < frames; i++) {
    int64_t sum = 0;
    for (uint32_t ch = 0; ch < channels; ch++) {
      sum += in[i * channels + ch];
    }
    // C division truncates toward zero, as Kotlin's Long division does.
    out[i] = (int16_t)(sum / (int64_t)channels);
  }
}

size_t cleona_speech_frames_out(size_t frames, uint32_t rate) {
  if (frames == 0 || rate == 0) return 0;
  const double ratio = (double)rate / (double)CLEONA_SPEECH_RATE;
  return (size_t)((double)frames / ratio);
}

static int16_t clamp_to_i16(double v) {
  // Truncate toward zero, then clamp -- Kotlin's toInt().coerceIn(). The
  // range test comes first: casting an out-of-range double is undefined in C.
  if (v >= 32767.0) return 32767;
  if (v <= -32768.0) return -32768;
  return (int16_t)(int32_t)v;
}

// Windowed-sinc FIR low-pass (Blackman window, linear phase), zero-padded at
// both edges, unity gain at DC.
static void low_pass(const int16_t* in, size_t frames, uint32_t rate,
                     double cutoff_hz, int16_t* out) {
  const int taps = CLEONA_SPEECH_TAPS;
  const int half = taps / 2;
  const double fc = cutoff_hz / (double)rate;  // cycles per sample
  double kernel[CLEONA_SPEECH_TAPS];
  double sum = 0.0;
  for (int i = 0; i < taps; i++) {
    const int n = i - half;
    const double sinc = n == 0 ? 2.0 * fc
                               : sin(2.0 * kPi * fc * (double)n) / (kPi * (double)n);
    const double w = 0.42 - 0.5 * cos(2.0 * kPi * (double)i / (double)(taps - 1)) +
                     0.08 * cos(4.0 * kPi * (double)i / (double)(taps - 1));
    kernel[i] = sinc * w;
    sum += kernel[i];
  }
  for (int i = 0; i < taps; i++) kernel[i] /= sum;

  for (size_t i = 0; i < frames; i++) {
    double acc = 0.0;
    for (int k = 0; k < taps; k++) {
      // idx = i + k - half, kept unsigned: skip what lies before the start.
      if ((size_t)k + i < (size_t)half) continue;
      const size_t idx = i + (size_t)k - (size_t)half;
      if (idx >= frames) continue;
      acc += (double)in[idx] * kernel[k];
    }
    out[i] = clamp_to_i16(acc);
  }
}

size_t cleona_speech_resample(const int16_t* mono, size_t frames,
                              uint32_t rate, int16_t* scratch, int16_t* out) {
  const size_t count = cleona_speech_frames_out(frames, rate);
  if (count == 0) return 0;
  const int16_t* src = mono;
  if (rate > CLEONA_SPEECH_RATE) {
    low_pass(mono, frames, rate,
             (double)CLEONA_SPEECH_RATE * CLEONA_SPEECH_CUTOFF_FACTOR, scratch);
    src = scratch;
  }
  const double ratio = (double)rate / (double)CLEONA_SPEECH_RATE;
  const size_t last = frames - 1;
  for (size_t i = 0; i < count; i++) {
    const double pos = (double)i * ratio;
    const size_t idx = (size_t)pos;
    const double frac = pos - (double)idx;
    const int16_t s0 = src[idx < last ? idx : last];
    const int16_t s1 = src[idx + 1 < last ? idx + 1 : last];
    out[i] = (int16_t)(int32_t)((double)s0 * (1.0 - frac) + (double)s1 * frac);
  }
  return count;
}
