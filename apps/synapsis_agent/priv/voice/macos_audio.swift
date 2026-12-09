import AVFoundation
import Foundation

private struct LaunchError: Error {
  let reason: String
  init(_ reason: String) { self.reason = reason }
}

private func fail(_ error: Error) -> Never {
  let reason = (error as? LaunchError)?.reason ?? "audio_worker_unavailable"
  let data = try! JSONSerialization.data(withJSONObject: ["event": "error", "reason": reason])
  var length = UInt32(data.count).bigEndian
  var packet = Data(bytes: &length, count: 4)
  packet.append(data)
  FileHandle.standardOutput.write(packet)
  exit(1)
}

// The signed app stays alive as the responsible process. The fixed release next
// to this bundle runs the same media worker and packet protocol used on Linux.
func launchMediaWorker(requestAccess: (@escaping @Sendable (Bool) -> Void) -> Void) -> Never {
  do {
    let args = CommandLine.arguments
    guard args.count == 3, args[1] == "--launcher-pid-file" else { throw LaunchError("audio_worker_unavailable") }
    let owner = URL(fileURLWithPath: args[2])
    guard owner.lastPathComponent == "app.pid",
      owner.deletingLastPathComponent().lastPathComponent.hasPrefix("synapsis-audio.")
    else {
      throw LaunchError("audio_worker_unavailable")
    }
    try "\(getpid())\n".write(to: owner, atomically: true, encoding: .utf8)

    let voice = Bundle.main.bundleURL.deletingLastPathComponent()
    let executable = voice.appendingPathComponent("runtime/bin/synapsis_host_audio")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      throw LaunchError("audio_worker_unavailable")
    }
    let worker = Process()
    worker.executableURL = executable
    worker.arguments = ["eval", "Synapsis.Voice.AudioEndpoint.MediaWorker.run()", "--launcher-pid-file", owner.path]
    worker.environment = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
      "TMPDIR": FileManager.default.temporaryDirectory.path,
      "LANG": ProcessInfo.processInfo.environment["LANG"] ?? "en_US.UTF-8",
      "ERL_CRASH_DUMP": "/dev/null",
    ]
    worker.currentDirectoryURL = voice
    worker.standardInput = FileHandle.standardInput
    worker.standardOutput = FileHandle.standardOutput
    worker.standardError = FileHandle.standardError
    worker.terminationHandler = { child in
      DispatchQueue.main.async {
        let status = child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus
        let file = owner.deletingLastPathComponent().appendingPathComponent("worker.status")
        try? "\(status)\n".write(to: file, atomically: true, encoding: .utf8)
        exit(status)
      }
    }

    let signals = [SIGTERM, SIGHUP].map { sig -> DispatchSourceSignal in
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      source.setEventHandler {
        if worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
        exit(1)
      }
      source.resume()
      return source
    }
    requestAccess { authorized in
      DispatchQueue.main.async {
        guard authorized else { fail(LaunchError("microphone_permission_required")) }
        do {
          try worker.run()
          let file = owner.deletingLastPathComponent().appendingPathComponent("worker.pid")
          try "\(worker.processIdentifier)\n".write(to: file, atomically: true, encoding: .utf8)
        } catch {
          if worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
          fail(error)
        }
      }
    }
    withExtendedLifetime(signals) { dispatchMain() }
  } catch { fail(error) }
}

#if !MACOS_AUDIO_LAUNCHER_TEST
  @main
  private struct MacOSAudioLauncher {
    static func main() {
      launchMediaWorker { callback in
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: callback(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio, completionHandler: callback)
        default: callback(false)
        }
      }
    }
  }
#endif
