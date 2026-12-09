#include "voice_duplex.hpp"

int main(int argc, char **argv) {
  if (argc != 4)
    return 1;
  std::signal(SIGPIPE, SIG_IGN);
  try {
    const bool call = std::strcmp(argv[1], "call") == 0;
    if (!call && std::strcmp(argv[1], "speaker") != 0)
      throw Error("invalid_mode");
    watch_owner();
    if (Pa_Initialize() != paNoError)
      throw Error("audio_service_unavailable");
    try {
      auto engine = std::make_unique<Audio>(call);
      engine->open(argv[2], argv[3]);
      engine->run();
    } catch (...) {
      Pa_Terminate();
      throw;
    }
    Pa_Terminate();
    return 0;
  } catch (const PortClosed &) {
    return 0;
  } catch (const std::exception &e) {
    // The owner may have gone away between detecting the error and reporting it.
    return write_packet('E', e.what(), std::strlen(e.what())) ? 1 : 0;
  }
}
