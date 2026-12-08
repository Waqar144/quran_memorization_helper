import AVFoundation
import Flutter
import Foundation

/// MethodChannel bridge for iOS microphone capture (16 kHz mono PCM16 pushed
/// directly into the C++ TilawaEngine ring buffer) and mistake clip playback.
public final class TilawaAudioPlugin: NSObject, FlutterPlugin {
  private static let channelName = "org.quran_rev_helper/tilawaAudio"

  private let channel: FlutterMethodChannel
  private let capture = TilawaAudioCapture()
  private let playback = TilawaAudioPlayback()

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = TilawaAudioPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "hasPermission":
      let granted = AVAudioSession.sharedInstance().recordPermission == .granted
      result(granted)

    case "requestPermission":
      let session = AVAudioSession.sharedInstance()
      if session.recordPermission == .granted {
        result(true)
      } else {
        session.requestRecordPermission { granted in
          DispatchQueue.main.async {
            result(granted)
          }
        }
      }

    case "startCapture":
      guard let args = call.arguments as? [String: Any],
            let handleNum = args["engineHandle"] as? NSNumber else {
        result(FlutterError(
          code: "AUDIO_START_ERROR",
          message: "Missing engineHandle",
          details: nil
        ))
        return
      }
      do {
        try capture.start(engineHandle: handleNum.int64Value) { [weak self] reason in
          DispatchQueue.main.async {
            self?.channel.invokeMethod("onInterrupted", arguments: reason)
          }
        }
        result(nil)
      } catch {
        result(FlutterError(
          code: "AUDIO_START_ERROR",
          message: error.localizedDescription,
          details: nil
        ))
      }

    case "stopCapture":
      capture.stop()
      result(nil)

    case "playPcm16":
      if let args = call.arguments as? [String: Any],
         let typed = args["pcm"] as? FlutterStandardTypedData {
        playback.play(pcmData: typed.data) { [weak self] in
          DispatchQueue.main.async {
            self?.channel.invokeMethod("onPlaybackComplete", arguments: nil)
          }
        }
      }
      result(nil)

    case "stopPlayback":
      playback.stop()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Low-latency 16 kHz mono PCM16 capture via AVAudioEngine + AVAudioConverter.
private final class TilawaAudioCapture {
  private var audioEngine: AVAudioEngine?
  private var interruptionObserver: NSObjectProtocol?
  private var onInterrupted: ((String) -> Unit)?
  private var running = false

  private typealias Unit = Void

  func start(engineHandle: Int64, onInterrupted: @escaping (String) -> Void) throws {
    guard engineHandle != 0 else {
      throw NSError(
        domain: "TilawaAudio",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Invalid native engine handle"]
      )
    }
    if running { return }

    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord,
      mode: .measurement,
      options: [.defaultToSpeaker, .allowBluetooth]
    )
    try session.setActive(true)

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    let inputFormat = inputNode.outputFormat(forBus: 0)

    guard let targetFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: 16000,
      channels: 1,
      interleaved: true
    ) else {
      throw NSError(
        domain: "TilawaAudio",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: "Failed to create 16 kHz PCM16 format"]
      )
    }

    guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
      throw NSError(
        domain: "TilawaAudio",
        code: -3,
        userInfo: [NSLocalizedDescriptionKey: "Failed to create AVAudioConverter"]
      )
    }

    let enginePtr = UnsafeMutablePointer<TilawaEngine>(bitPattern: Int(truncatingIfNeeded: engineHandle))
    let ratio = targetFormat.sampleRate / max(inputFormat.sampleRate, 1.0)

    inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
      guard let ptr = enginePtr else { return }
      let outCap = AVAudioFrameCount(max(320, Int(ceil(Double(buffer.frameLength) * ratio)) + 64))
      guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
        return
      }
      var provided = false
      var convErr: NSError?
      let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
        if provided {
          outStatus.pointee = .noDataNow
          return nil
        }
        provided = true
        outStatus.pointee = .haveData
        return buffer
      }
      if status == .error || convErr != nil || outBuf.frameLength == 0 {
        return
      }
      if let ch = outBuf.int16ChannelData {
        _ = tilawa_engine_push_pcm16(ptr, ch[0], Int32(outBuf.frameLength))
      }
    }

    engine.prepare()
    try engine.start()

    self.audioEngine = engine
    self.onInterrupted = onInterrupted
    self.running = true

    interruptionObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: session,
      queue: .main
    ) { [weak self] note in
      guard let self = self, self.running else { return }
      guard let info = note.userInfo,
            let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeVal),
            type == .began else {
        return
      }
      let cb = self.onInterrupted
      self.stop()
      cb?("audio_interrupted")
    }
  }

  func stop() {
    if let obs = interruptionObserver {
      NotificationCenter.default.removeObserver(obs)
      interruptionObserver = nil
    }
    onInterrupted = nil
    guard running else { return }
    running = false
    if let engine = audioEngine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      audioEngine = nil
    }
  }
}

/// Simple 16 kHz mono PCM16 clip player backed by AVAudioEngine + AVAudioPlayerNode.
private final class TilawaAudioPlayback {
  private var engine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var generation: Int = 0

  func play(pcmData: Data, onComplete: @escaping () -> Void) {
    stop()
    let sampleCount = pcmData.count / 2
    guard sampleCount > 0,
          let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
          ),
          let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(sampleCount)
          ) else {
      onComplete()
      return
    }

    buffer.frameLength = AVAudioFrameCount(sampleCount)
    if let dst = buffer.floatChannelData?[0] {
      pcmData.withUnsafeBytes { raw in
        let src = raw.bindMemory(to: Int16.self)
        let scale: Float = 1.0 / 32768.0
        for i in 0..<sampleCount {
          dst[i] = Float(src[i]) * scale
        }
      }
    }

    let gen = generation
    let eng = AVAudioEngine()
    let node = AVAudioPlayerNode()
    eng.attach(node)
    eng.connect(node, to: eng.mainMixerNode, format: format)

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default)
      try session.setActive(true)
      try eng.start()
    } catch {
      onComplete()
      return
    }

    self.engine = eng
    self.playerNode = node

    node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self = self, self.generation == gen else { return }
        self.stop()
        onComplete()
      }
    }
    node.play()
  }

  func stop() {
    generation &+= 1
    playerNode?.stop()
    playerNode = nil
    engine?.stop()
    engine = nil
  }
}
