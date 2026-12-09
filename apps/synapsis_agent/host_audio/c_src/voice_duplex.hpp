#pragma once

// One PortAudio callback owns the ADC and DAC clocks. The callback only copies into
// preallocated single-producer/single-consumer rings. DSP, IPC and clock queries
// run on the Port worker thread, outside both the callback and the Erlang VM.
#include <portaudio.h>
#include <speex/speex_echo.h>
#include <speex/speex_resampler.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {
constexpr unsigned wire_rate = 24000;
constexpr unsigned max_frames = 2048; // 10 ms at up to 192 kHz
using Sample = int16_t;
using Error = std::runtime_error;

// Pa_Initialize, device open and abort can block in a host driver. Once the
// owning Port closes its input pipe, even a stuck driver must release the OS
// process and its audio handles. Normally run() sees EOF and closes gracefully.
void watch_owner() {
  std::thread([] {
    pollfd owner{STDIN_FILENO, POLLHUP | POLLERR, 0};
    while (poll(&owner, 1, -1) < 0 && errno == EINTR) {
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    std::_Exit(0);
  }).detach();
}

struct PortClosed {};

bool write_packet(char tag, const void *payload, size_t size) noexcept {
  const uint32_t n = static_cast<uint32_t>(1 + size);
  const uint8_t header[] = {uint8_t(n >> 24), uint8_t(n >> 16), uint8_t(n >> 8), uint8_t(n),
                            uint8_t(tag)};
  return fwrite(header, 1, sizeof(header), stdout) == sizeof(header) &&
         (!size || fwrite(payload, 1, size, stdout) == size) && fflush(stdout) == 0;
}

void packet(char tag, const void *payload = nullptr, size_t size = 0) {
  if (!write_packet(tag, payload, size))
    throw PortClosed{};
}

void count_packet(char tag, uint64_t count) {
  uint8_t bytes[8];
  for (int i = 7; i >= 0; --i) {
    bytes[i] = uint8_t(count);
    count >>= 8;
  }
  packet(tag, bytes, sizeof(bytes));
}

template <class T, unsigned capacity> struct Ring {
  std::array<T, capacity> slots;
  // A continuously active voice agent exceeds 2^32 wire samples in 50 hours.
  std::atomic<uint64_t> read{0}, write{0};
  unsigned size() const {
    return write.load(std::memory_order_acquire) - read.load(std::memory_order_acquire);
  }
  T &front(unsigned offset = 0) {
    return slots[(read.load(std::memory_order_relaxed) + offset) % capacity];
  }
  T &back(unsigned offset = 0) {
    return slots[(write.load(std::memory_order_relaxed) + offset) % capacity];
  }
  void produce(unsigned count = 1) { write.fetch_add(count, std::memory_order_release); }
  void consume(unsigned count = 1) { read.fetch_add(count, std::memory_order_release); }
  void clear() {
    read.store(0);
    write.store(0);
  } // only with stream stopped
};

struct Block {
  unsigned frames;
  bool valid_input;
  double adc, dac;
  std::array<Sample, max_frames> mic, reference;
  std::array<uint64_t, max_frames> positions;
};

struct ClockBlock {
  double dac;
  std::vector<uint64_t> samples;
};

PaDeviceIndex device(const char *name, bool input) {
  const char *error = input ? "input_device_unavailable" : "output_device_unavailable";
  if (!*name) {
    auto id = input ? Pa_GetDefaultInputDevice() : Pa_GetDefaultOutputDevice();
    if (id != paNoDevice)
      return id;
    throw Error(error);
  }
  // Device indices vary across PortAudio builds and hotplug events. The stock
  // Membrane plugin exports names but no host API identifiers; reject ambiguity.
  PaDeviceIndex found = paNoDevice;
  const auto count = Pa_GetDeviceCount();
  for (int i = 0; i < count; ++i) {
    auto info = Pa_GetDeviceInfo(i);
    if (info && (input ? info->maxInputChannels : info->maxOutputChannels) > 0 &&
        std::strcmp(info->name, name) == 0) {
      if (found != paNoDevice)
        throw Error(error);
      found = i;
    }
  }
  if (found == paNoDevice)
    throw Error(error);
  return found;
}

struct Audio {
  unsigned rate = 0, frames = 0, in_channels = 0, out_channels = 0;
  bool capture;
  PaStream *stream = nullptr;
  Ring<Sample, wire_rate * 4> playback;
  Ring<Block, 100> callbacks;
  std::atomic<bool> overflow{false};
  std::atomic<uint64_t> played{0};
  uint64_t consumed = 0, enqueued = 0, confirmed = 0, notified = 0;
  unsigned phase = 0;
  std::deque<ClockBlock> clocks;
  SpeexEchoState *echo = nullptr;
  SpeexResamplerState *src = nullptr;
  std::vector<Sample> history, aligned, clean, converted;
  uint64_t history_end = 0;

  explicit Audio(bool input) : capture(input) {}
  ~Audio() {
    if (stream) {
      Pa_AbortStream(stream);
      Pa_CloseStream(stream);
    }
    if (echo)
      speex_echo_state_destroy(echo);
    if (src)
      speex_resampler_destroy(src);
  }

  static int callback(const void *in, void *out, unsigned long n,
                      const PaStreamCallbackTimeInfo *time, PaStreamCallbackFlags flags,
                      void *userdata) {
    auto &a = *static_cast<Audio *>(userdata);
    auto *output = static_cast<Sample *>(out);
    if (n != a.frames || n > max_frames || !time || !out ||
        a.callbacks.size() >= a.callbacks.slots.size() ||
        (flags & paOutputUnderflow && a.consumed > a.played.load(std::memory_order_relaxed))) {
      if (output)
        std::fill_n(output, n * a.out_channels, 0);
      a.overflow.store(true, std::memory_order_release);
      return paAbort;
    }

    Block &b = a.callbacks.back();
    b.frames = unsigned(n);
    b.valid_input = in && !(flags & (paPrimingOutput | paInputUnderflow));
    b.dac = time->outputBufferDacTime;
    b.adc = time->inputBufferAdcTime;
    const auto *input = static_cast<const Sample *>(in);
    for (unsigned i = 0; i < n; ++i) {
      const auto available = a.playback.size();
      Sample sample = 0;
      if (available) {
        // Interpolate from the 24 kHz wire timeline onto the negotiated DAC clock.
        int32_t current = a.playback.front();
        int32_t next = available > 1 ? a.playback.front(1) : current;
        sample = static_cast<Sample>(current + (int64_t(next - current) * a.phase) / a.rate);
        a.phase += wire_rate;
        auto used = std::min(available, a.phase / a.rate);
        a.phase %= a.rate;
        a.playback.consume(used);
        a.consumed += used;
      } else {
        a.phase = 0;
      }
      for (unsigned c = 0; c < a.out_channels; ++c)
        output[i * a.out_channels + c] = sample;
      b.reference[i] = sample;
      b.mic[i] = input ? input[i * a.in_channels] : 0;
      b.positions[i] = a.consumed;
    }
    a.callbacks.produce();
    return paContinue;
  }

  // ALSA plugins (including the PulseAudio bridge) need the device's safe
  // buffer size for duplex streams. The callback still processes 10 ms frames.
  static bool use_high_latency(const PaDeviceInfo *info) {
    const auto *api = Pa_GetHostApiInfo(info->hostApi);
    return api && api->type == paALSA;
  }

  void open(const char *input, const char *output) {
    PaStreamParameters out{}, in{};
    out.device = device(output, false);
    auto oi = Pa_GetDeviceInfo(out.device);
    if (!oi)
      throw Error("output_device_unavailable");
    out.sampleFormat = paInt16;
    out.suggestedLatency = use_high_latency(oi) ? oi->defaultHighOutputLatency : oi->defaultLowOutputLatency;
    auto ii = oi;
    if (capture) {
      in.device = device(input, true);
      ii = Pa_GetDeviceInfo(in.device);
      if (!ii)
        throw Error("input_device_unavailable");
      in.sampleFormat = paInt16;
      in.suggestedLatency = use_high_latency(ii) ? ii->defaultHighInputLatency : ii->defaultLowInputLatency;
    }
    const unsigned candidates[] = {wire_rate,
                                   unsigned(oi->defaultSampleRate),
                                   unsigned(ii->defaultSampleRate),
                                   48000,
                                   44100,
                                   32000,
                                   16000};
    for (unsigned candidate : candidates) {
      if (candidate < 8000 || candidate > 192000)
        continue;
      for (int outputs = 1; outputs <= std::min(2, oi->maxOutputChannels); ++outputs) {
        for (int inputs = 1; inputs <= (capture ? std::min(2, ii->maxInputChannels) : 1);
             ++inputs) {
          in.channelCount = inputs;
          out.channelCount = outputs;
          auto *ip = capture ? &in : nullptr;
          if (Pa_IsFormatSupported(ip, &out, candidate) != paFormatIsSupported)
            continue;
          rate = candidate;
          frames = (rate + 50) / 100;
          in_channels = unsigned(inputs);
          out_channels = unsigned(outputs);
          if (Pa_OpenStream(&stream, ip, &out, rate, frames, paNoFlag, callback, this) == paNoError)
            break;
          stream = nullptr;
        }
        if (stream)
          break;
      }
      if (stream)
        break;
    }
    if (!stream)
      throw Error("audio_stream_unavailable");
    if (capture)
      setup_capture();
    if (Pa_StartStream(stream) != paNoError)
      throw Error("audio_stream_unavailable");
    packet('R');
  }

  void setup_capture() {
    echo = speex_echo_state_init(int(frames), int(rate * 3 / 10));
    if (!echo)
      throw Error("echo_cancellation_unavailable");
    int hz = int(rate);
    speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &hz);
    history.assign(rate * 2, 0);
    aligned.resize(frames);
    clean.resize(frames);
    if (rate != wire_rate) {
      int err;
      src = speex_resampler_init(1, rate, wire_rate, SPEEX_RESAMPLER_QUALITY_DEFAULT, &err);
      if (!src || err)
        throw Error("input_format_unavailable");
      converted.resize((uint64_t(frames) * wire_rate + rate - 1) / rate + 64);
    }
  }

  void enqueue(const uint8_t *bytes, size_t n) {
    if (!n || n % 2 || n / 2 + playback.size() > playback.slots.size())
      throw Error("playback_queue_overflow");
    for (size_t i = 0; i < n; i += 2) {
      playback.back(unsigned(i / 2)) =
          static_cast<Sample>(bytes[i] | (uint16_t(bytes[i + 1]) << 8));
    }
    playback.produce(unsigned(n / 2));
    enqueued += n / 2;
  }

  void capture_block(const Block &b) {
    const auto first = history_end;
    for (unsigned i = 0; i < b.frames; ++i)
      history[history_end++ % history.size()] = b.reference[i];
    // Startup/priming can have a valid DAC render and no corresponding ADC
    // timestamp yet. Remember the reference but never send invented capture.
    if (!b.valid_input)
      return;
    // PA's ADC and DAC timestamps refer to the first sample of each buffer.
    // Align with the historical samples actually emitted, including underrun silence.
    const double delta = (b.dac - b.adc) * rate;
    if (!std::isfinite(delta) || delta < -1 || delta > double(history.size() - frames))
      throw Error("audio_clock_unavailable");
    auto lag = uint64_t(std::max<long long>(0, std::llround(delta)));
    for (unsigned i = 0; i < b.frames; ++i)
      aligned[i] = first + i < lag ? 0 : history[(first + i - lag) % history.size()];
    speex_echo_cancellation(echo, b.mic.data(), aligned.data(), clean.data());
    if (!src) {
      packet('C', clean.data(), clean.size() * sizeof(Sample));
    } else {
      spx_uint32_t input_n = b.frames, output_n = spx_uint32_t(converted.size());
      if (speex_resampler_process_int(src, 0, clean.data(), &input_n, converted.data(),
                                      &output_n) ||
          input_n != b.frames)
        throw Error("capture_failed");
      if (output_n)
        packet('C', converted.data(), output_n * sizeof(Sample));
    }
  }

  void collect(double now, bool send_capture) {
    if (overflow.load(std::memory_order_acquire))
      throw Error("audio_stream_discontinuity");
    while (callbacks.size()) {
      Block &b = callbacks.front();
      if (b.positions[b.frames - 1] > (clocks.empty() ? confirmed : clocks.back().samples.back())) {
        if (!std::isfinite(b.dac) || b.dac <= 0)
          throw Error("audio_clock_unavailable");
        if (clocks.size() > 200)
          throw Error("audio_clock_unavailable");
        clocks.push_back(
            {b.dac, std::vector<uint64_t>(b.positions.begin(), b.positions.begin() + b.frames)});
      }
      if (capture && send_capture)
        capture_block(b);
      callbacks.consume();
    }
    while (!clocks.empty()) {
      const auto &block = clocks.front();
      auto elapsed = (now - block.dac) * rate;
      if (!(elapsed >= 1))
        break;
      const auto count = size_t(std::min(double(block.samples.size()), elapsed));
      confirmed = std::max(confirmed, block.samples[count - 1]);
      if (count != block.samples.size())
        break;
      clocks.pop_front();
    }
    played.store(confirmed, std::memory_order_relaxed);
    // Coalesce cursor/demand notifications to one per wire frame, except for the
    // exact end of playback and the frozen position used by stop_playback.
    if (confirmed > notified &&
        (!send_capture || confirmed == enqueued || confirmed - notified >= wire_rate / 50)) {
      count_packet('P', confirmed);
      notified = confirmed;
    }
  }

  void flush() {
    // Snapshot the last DAC sample before abort. Never count the discarded tail.
    const double cutoff = Pa_GetStreamTime(stream);
    if (Pa_AbortStream(stream) != paNoError)
      throw Error("audio_stream_unavailable");
    collect(cutoff, false);
    const auto old_confirmed = confirmed;
    playback.clear();
    callbacks.clear();
    clocks.clear();
    consumed = enqueued = confirmed = notified = phase = history_end = 0;
    played.store(0);
    if (echo) {
      speex_echo_state_reset(echo);
      std::fill(history.begin(), history.end(), 0);
    }
    if (src)
      speex_resampler_reset_mem(src);
    if (Pa_StartStream(stream) != paNoError)
      throw Error("audio_stream_unavailable");
    count_packet('S', old_confirmed);
  }

  void run() {
    std::vector<uint8_t> data;
    uint8_t chunk[8192];
    pollfd watcher{STDIN_FILENO, POLLIN, 0};
    while (true) {
      collect(Pa_GetStreamTime(stream), true);
      if (Pa_IsStreamActive(stream) != 1)
        throw Error("audio_stream_unavailable");
      const int n = poll(&watcher, 1, 4);
      if (n < 0) {
        if (errno == EINTR)
          continue;
        throw Error("port_closed");
      }
      if (!n)
        continue;
      const auto got = read(STDIN_FILENO, chunk, sizeof(chunk));
      if (got < 0 && errno == EINTR)
        continue;
      if (got <= 0)
        return;
      data.insert(data.end(), chunk, chunk + got);
      while (data.size() >= 4) {
        uint32_t len = (uint32_t(data[0]) << 24) | (uint32_t(data[1]) << 16) |
                       (uint32_t(data[2]) << 8) | data[3];
        if (len == 0 || len > 96001)
          throw Error("invalid_audio");
        if (data.size() < 4 + len)
          break;
        if (data[4] == 'P')
          enqueue(data.data() + 5, len - 1);
        else if (data[4] == 'S' && len == 1)
          flush();
        else
          throw Error("invalid_command");
        data.erase(data.begin(), data.begin() + 4 + len);
      }
    }
  }
};
} // namespace
