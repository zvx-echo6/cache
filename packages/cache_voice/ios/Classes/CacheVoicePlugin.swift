// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import AVFoundation
import Flutter

/// Plays the navigation voice's speech (16-bit mono PCM, little endian) with AVAudioEngine and an AVAudioPlayerNode.
///
/// The audio session is the one the phone's own voice is given in the app (flutter_tts, nav/speaker.dart): playback, mode
/// voicePrompt, duckOthers and interruptSpokenAudioAndMixWithOthers. It is made active for every prompt and kept
/// until Dart says the queue of prompts is empty ("release"), which lets the other audio come back up.
///
/// Methods: play {pcm: bytes, rate: int} -> true when it played to the end, false when stopped; stop; release. Nothing here logs or
/// keeps the words of a prompt (it never has them).
public class CacheVoicePlugin: NSObject, FlutterPlugin {
  static let channelName = "co.cache.cache_voice/player"

  private let engine = AVAudioEngine()
  private let node = AVAudioPlayerNode()
  private var attached = false
  private var connectedRate = 0
  private var categorySet = false
  private var activatedSinceRelease = false
  private var observers: [NSObjectProtocol] = []

  /// The play that has not answered yet, and the number that tells its buffer's end from an older one's.
  private var pending: FlutterResult?
  private var playId = 0

  override init() {
    super.init()
    // A route change (CarPlay, Bluetooth) or an interruption (a call) stops the engine: answer the play waiting for its end false
    // and make the next play connect the node and start the engine again.
    let center = NotificationCenter.default
    let reset: (Notification) -> Void = { [weak self] _ in
      DispatchQueue.main.async {
        self?.stopNow()
        self?.connectedRate = 0
      }
    }
    observers = [
      center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: reset),
      center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil, using: reset),
    ]
  }

  deinit {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(CacheVoicePlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "play":
      guard let args = call.arguments as? [String: Any],
            let pcm = args["pcm"] as? FlutterStandardTypedData,
            let rate = args["rate"] as? Int, rate > 0 else {
        result(FlutterError(code: "bad_arguments", message: "play needs pcm and rate", details: nil))
        return
      }
      play(pcm.data, rate: rate, result: result)
    case "stop":
      stopNow()
      result(nil)
    case "release":
      stopNow()
      engine.stop()
      deactivateSession()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Plays [data] and answers true when it played to the end, false when a stop (or a newer play) came first.
  private func play(_ data: Data, rate: Int, result: @escaping FlutterResult) {
    stopNow()
    let frames = data.count / 2
    if frames == 0 {
      result(true)
      return
    }
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let out = buffer.floatChannelData?[0] else {
      result(FlutterError(code: "play_failed", message: "buffer", details: nil))
      return
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    // 16-bit samples to the engine's floats.
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      for i in 0..<frames {
        let s = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self))
        out[i] = Float(s) / 32768.0
      }
    }
    do {
      try activateSession()
      try prepareEngine(format: format, rate: rate)
    } catch {
      result(FlutterError(code: "play_failed", message: "engine", details: nil))
      return
    }
    playId += 1
    let mine = playId
    pending = result
    node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
      DispatchQueue.main.async {
        // A stop or a newer play has already answered for this buffer.
        guard let self = self, self.playId == mine, let reply = self.pending else { return }
        self.pending = nil
        reply(true)
      }
    }
    node.play()
  }

  /// Stops what is playing; the play waiting for its end answers false. The session stays active.
  private func stopNow() {
    playId += 1
    if attached { node.stop() }
    if let reply = pending {
      pending = nil
      reply(false)
    }
  }

  /// Attaches the node once, connects it at the speech's sample rate (the mixer converts to the device's), and starts the engine.
  private func prepareEngine(format: AVAudioFormat, rate: Int) throws {
    if !attached {
      engine.attach(node)
      attached = true
    }
    if connectedRate != rate {
      engine.stop()
      engine.disconnectNodeOutput(node)
      engine.connect(node, to: engine.mainMixerNode, format: format)
      connectedRate = rate
    }
    if !engine.isRunning {
      engine.prepare()
      try engine.start()
    }
  }

  /// The category is set once; the session is activated for every play (cheap when it is already active), because the phone's own
  /// voice shares the session and may have deactivated it between prompts.
  private func activateSession() throws {
    let session = AVAudioSession.sharedInstance()
    if !categorySet {
      try session.setCategory(.playback, mode: .voicePrompt,
                              options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
      categorySet = true
    }
    try session.setActive(true)
    activatedSinceRelease = true
  }

  /// Lets the other audio come back up. Errors are ignored, as the phone's own voice ignores focus changes.
  private func deactivateSession() {
    if !activatedSinceRelease { return }
    activatedSinceRelease = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
