#include "../c_src/voice_duplex.hpp"
#include <cassert>
#include <random>

int main(int argc, char **argv) {
  if (argc == 3 && std::strcmp(argv[1], "closed-output") == 0) {
    // A BEAM Port has already closed its read end. The real worker must
    // survive losing the receiver while reporting a separate startup error.
    int ends[2];
    assert(pipe(ends) == 0);
    close(ends[0]);
    assert(dup2(ends[1], STDOUT_FILENO) == STDOUT_FILENO);
    close(ends[1]);
    execl(argv[2], argv[2], "invalid-mode", "", "", static_cast<char *>(nullptr));
    return 1;
  }
  if (argc > 1) {
    watch_owner();
    std::this_thread::sleep_for(std::chrono::seconds(4));
    return 1; // A closed Port input should already have terminated this process.
  }
  // The real worker sends capture and cursor packets. This fixture inspects the
  // same internal sample clock and DSP output, without opening any sound device.
  assert(std::freopen("/dev/null", "wb", stdout));
  auto audio = std::make_unique<Audio>(false);
  audio->rate = 48000;
  audio->frames = 480;
  audio->out_channels = 2;

  std::vector<Sample> wire(240);
  for (unsigned i = 0; i < wire.size(); ++i)
    wire[i] = Sample(i * 100);
  audio->enqueue(reinterpret_cast<const uint8_t *>(wire.data()), wire.size() * sizeof(Sample));
  std::vector<Sample> output(960);
  PaStreamCallbackTimeInfo clock{};
  clock.outputBufferDacTime = 100;
  assert(Audio::callback(nullptr, output.data(), 480, &clock, 0, audio.get()) == paContinue);
  assert(output[0] == 0 && output[1] == 0 && output[2] == 50 && output[3] == 50);
  audio->collect(99.999, true);
  assert(audio->confirmed == 0); // queued and rendered, still waiting for the DAC
  audio->collect(100.005001, true);
  assert(audio->confirmed == 120);
  audio->collect(100.010001, true);
  assert(audio->confirmed == 240);
  clock.outputBufferDacTime += 0.01;
  assert(Audio::callback(nullptr, output.data(), 480, &clock, 0, audio.get()) == paContinue);
  audio->collect(101.0, true);
  assert(audio->confirmed == 240 &&
         std::all_of(output.begin(), output.end(), [](Sample v) { return v == 0; }));

  auto echo = std::make_unique<Audio>(true);
  echo->rate = 48000;
  echo->frames = 480;
  echo->setup_capture();
  assert(echo->src); // device runs at 48 kHz, capture on the wire runs at 24 kHz
  Block b{};
  b.valid_input = true;
  b.frames = echo->frames;
  std::vector<Sample> room(echo->frames * 3, 0);
  std::minstd_rand noise(12);
  uint64_t position = 0;
  double input_power = 0, output_power = 0;
  for (int frame = 0; frame < 400; ++frame) {
    b.dac = 100.0 + frame * 0.01;
    b.adc = b.dac - 0.02;
    for (unsigned i = 0; i < b.frames; ++i, ++position) {
      b.reference[i] = Sample(int(noise() % 12001) - 6000);
      // Acoustic path contains hardware I/O delay plus one frame of room delay.
      b.mic[i] = room[position % room.size()] / 2;
      room[position % room.size()] = b.reference[i];
    }
    echo->capture_block(b);
    if (frame >= 300) {
      for (unsigned i = 0; i < b.frames; ++i) {
        input_power += double(b.mic[i]) * b.mic[i];
        output_power += double(echo->clean[i]) * echo->clean[i];
      }
    }
  }
  assert(input_power > 0 && output_power < input_power * 0.25);
}
