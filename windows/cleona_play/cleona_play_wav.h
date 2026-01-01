// WAV header and speech PCM for cleona-play (cleona_play_wav.c). Portable C:
// built on every platform, so the arithmetic is compiled where the project is
// developed even though only the Windows build decodes voice messages.
#ifndef CLEONA_PLAY_WAV_H_
#define CLEONA_PLAY_WAV_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CLEONA_PLAY_WAV_HEADER_BYTES 44

// The input whisper.cpp takes: 16 kHz, mono, 16-bit PCM (v4_2 §21.7).
#define CLEONA_SPEECH_RATE 16000

// Canonical 44-byte header of a PCM WAV file: RIFF chunk, `fmt ` chunk with
// format tag 1 (PCM), `data` chunk.
void cleona_play_write_wav_header(uint8_t* h, uint32_t pcm_bytes,
                                  uint32_t channels, uint32_t rate);

// Mixes [frames] interleaved 16-bit frames of [channels] channels into
// [frames] mono samples at [out] (the mean of the channels, truncated).
void cleona_speech_mix_mono(const int16_t* in, size_t frames,
                            uint32_t channels, int16_t* out);

// Number of 16 kHz samples cleona_speech_resample writes for [frames] mono
// samples at [rate].
size_t cleona_speech_frames_out(size_t frames, uint32_t rate);

// Mono [rate] -> mono 16 kHz: low-pass first when decimating (79-tap
// windowed-sinc, Blackman, cutoff 0.425 * 16 kHz), then linear
// interpolation. [scratch] holds [frames] samples and is used only when
// [rate] > 16 kHz; [out] holds cleona_speech_frames_out(frames, rate)
// samples. Returns the number written.
size_t cleona_speech_resample(const int16_t* mono, size_t frames,
                              uint32_t rate, int16_t* scratch, int16_t* out);

#ifdef __cplusplus
}
#endif

#endif  // CLEONA_PLAY_WAV_H_
