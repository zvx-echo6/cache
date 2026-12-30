import CLiteRTLM
import Darwin
import Flutter
import Foundation
import os

// Gemma's recommended nucleus settings, used when a request gives only a temperature.
private let kTopK: Int32 = 64
private let kTopP: Float = 0.95
private let kMaxUnpinnedCheckpoints = 1

private struct LiteRtError: Error {
  let message: String
}

private struct LiteRtCancelled: Error {}

/// What the stream callback (a library thread) and the worker waiting for it share. The worker reads it only after `finished`.
private final class StreamState {
  let finished = DispatchSemaphore(value: 0)
  var onText: (String) -> Void = { _ in }
  var error: String?
}

/// No captures: it is a C function pointer. It only reads the chunk; `onText` may cancel on a chunk that is not final.
private let liteRtStreamCallback: LiteRtLmStreamCallback = { data, chunk in
  guard let data, let chunk else { return }
  let state = Unmanaged<StreamState>.fromOpaque(data).takeUnretainedValue()
  var text: UnsafePointer<CChar>?
  _ = litert_lm_stream_chunk_get_text(chunk, &text)
  var error: UnsafePointer<CChar>?
  _ = litert_lm_stream_chunk_get_error(chunk, &error)
  var isFinal = false
  _ = litert_lm_stream_chunk_is_final(chunk, &isFinal)
  if let text { state.onText(String(cString: text)) }
  if let error { state.error = String(cString: error) }
  if isFinal { state.finished.signal() }
}

// Renders the one user message as its own text, nothing added (the content arrives as a list of parts).
private let kPassThroughTemplate = "{% for p in messages[0]['content'] %}{{ p['text'] }}{% endfor %}"

/// The text parts of a Conversation's JSON message chunk; empty for anything else.
private func messageText(_ json: String) -> String {
  guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
        let parts = object["content"] as? [[String: Any]] else { return "" }
  return parts.compactMap { $0["text"] as? String }.joined()
}

/// The LiteRT-LM chat engine of a Cache iPhone test build, the counterpart of Android's LiteRtBridge.kt, over the LiteRT-LM C API.
/// Dart renders the prompt and parses the output (app/lib/litert/); this only prefills text, decodes it and streams the chunks back.
///
/// Channels (the contract in app/lib/litert/litert_runtime.dart; every offset is a UTF-16 String index):
/// - MethodChannel "cache/litert": load, generate, generateBanned, warm, cancel, stop, unload.
/// - EventChannel "cache/litert/stream": {id, chunk}, {id, done: true, ...}, {id, error, code?}.
///
/// One serial queue runs load, generate, warm and unload in order, so a question queues behind a warm. cancel and stop act at once
/// from the platform thread: they drop queued work and cancel the running session. Prefix reuse (CheckpointCache) works as on
/// Android: one checkpoint clone, filled by a warm or by the last question's head.
final class LiteRtBridge: NSObject, FlutterStreamHandler {
  static let shared = LiteRtBridge()

  private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cache", category: "CacheLiteRt")
  private let worker = DispatchQueue(label: "CacheLiteRt", qos: .userInitiated)

  private var sink: FlutterEventSink? // main thread
  private var engine: OpaquePointer? // worker
  private var backendName = "cpu" // worker
  private let checkpoints = CheckpointCache<OpaquePointer>(maxEntries: kMaxUnpinnedCheckpoints) { litert_lm_session_delete($0) } // worker

  // Request bookkeeping. lock guards everything below it. A session is deleted only after it has stopped being `working`, so a
  // cancel from the platform thread never meets a deleted one.
  private let lock = NSRecursiveLock()
  private var queuedGenerates: [Int] = []
  private var queuedWarms: [(id: Int, result: FlutterResult)] = []
  private var runningId = -1
  private var working: OpaquePointer?
  private var workingConversation: OpaquePointer?
  private var runCancelled = false

  private func locked<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }

  private var cancelledNow: Bool { locked { runCancelled } }

  func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "cache/litert", binaryMessenger: messenger).setMethodCallHandler { [unowned self] call, result in
      self.handle(call, result)
    }
    FlutterEventChannel(name: "cache/litert/stream", binaryMessenger: messenger).setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = (args["id"] as? NSNumber)?.intValue
    let temperature = (args["temperature"] as? NSNumber)?.doubleValue
    switch call.method {
    case "load":
      guard let path = args["path"] as? String else {
        result(FlutterError(code: "bad_args", message: "no path", details: nil))
        return
      }
      let maxNum = (args["maxNumTokens"] as? NSNumber)?.intValue ?? 8192
      let cacheDir = args["cacheDir"] as? String
      let backend = (args["backend"] as? String) == "gpu" ? "gpu" : "cpu"
      worker.async { self.load(path, backend, maxNum, cacheDir, result) }
    case "generate":
      guard let id, let prompt = args["prompt"] as? String else {
        result(FlutterError(code: "bad_args", message: "no id or prompt", details: nil))
        return
      }
      let split = (args["split"] as? NSNumber)?.intValue ?? 0
      let maxTokens = (args["maxTokens"] as? NSNumber)?.intValue
      let checkpoint = args["checkpoint"] as? Bool ?? true
      locked { queuedGenerates.append(id) }
      worker.async { self.runGenerate(id, prompt, split, maxTokens, temperature, checkpoint) }
      result(nil)
    case "generateBanned":
      guard let id, let prompt = args["prompt"] as? String, let banIds = args["banIds"] as? [NSNumber] else {
        result(FlutterError(code: "bad_args", message: "no id, prompt or banIds", details: nil))
        return
      }
      let maxTokens = (args["maxTokens"] as? NSNumber)?.intValue
      let ids = banIds.map { $0.int32Value }
      locked { queuedGenerates.append(id) }
      worker.async { self.runBanned(id, prompt, ids, maxTokens, temperature) }
      result(nil)
    case "warm":
      guard let id, let prefix = args["prefix"] as? String else {
        result(FlutterError(code: "bad_args", message: "no id or prefix", details: nil))
        return
      }
      let checkOnly = args["checkOnly"] as? Bool ?? false
      let fresh = args["fresh"] as? Bool ?? false
      let chat = args["chat"] as? Bool ?? false
      locked { queuedWarms.append((id: id, result: result)) }
      worker.async { self.runWarm(id, prefix, temperature, checkOnly, fresh, chat) }
    case "cancel":
      if let id { cancel(id) }
      result(nil)
    case "stop":
      stopAll()
      result(nil)
    case "unload":
      worker.async {
        self.unload()
        self.reply(result, nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func emit(_ event: [String: Any]) {
    DispatchQueue.main.async { self.sink?(event) }
  }

  private func emitDone(_ id: Int, prefillMs: Int = 0, firstTokenMs: Int = -1, totalMs: Int = 0, reusedChars: Int = 0,
                        checkpoint: String = "none", chunks: Int = 0, cancelled: Bool, contextCut: Bool = false) {
    var event: [String: Any] = [
      "id": id, "done": true, "prefillMs": prefillMs, "firstTokenMs": firstTokenMs, "totalMs": totalMs,
      "reusedChars": reusedChars, "checkpoint": checkpoint, "chunks": chunks,
    ]
    if cancelled { event["cancelled"] = true }
    if contextCut { event["contextCut"] = true }
    emit(event)
  }

  private func reply(_ result: @escaping FlutterResult, _ value: Any?) {
    DispatchQueue.main.async { result(value) }
  }

  // ---- load / unload (on the worker) ----

  private func load(_ path: String, _ backend: String, _ maxNum: Int, _ cacheDir: String?, _ result: @escaping FlutterResult) {
    do {
      unload()
      let t0 = nowMs()
      // Step lines for a GPU load: one that never returns shows how far it got.
      let step: (String) -> Void = { [unowned self] line in
        if backend == "gpu" { self.note("gpu load: \(line) atMs=\(self.nowMs() - t0)") }
      }
      if backend == "gpu" { registerMetalAccelerator(step) }
      var settings: OpaquePointer?
      step("engine_settings_create start")
      try check(litert_lm_engine_settings_create(path, backend, nil, nil, &settings), "engine settings")
      defer { litert_lm_engine_settings_delete(settings) }
      step("engine_settings_create done")
      try check(litert_lm_engine_settings_set_max_num_tokens(settings, Int32(maxNum)), "max num tokens")
      if let cacheDir { try check(litert_lm_engine_settings_set_cache_dir(settings, cacheDir), "cache dir") }
      step("set_cache_dir \(cacheDir ?? "none")")
      try check(litert_lm_engine_settings_enable_benchmark(settings), "benchmark")
      var created: OpaquePointer?
      step("engine_create start")
      try check(litert_lm_engine_create(settings, &created), "engine create")
      step("engine_create done")
      engine = created
      backendName = backend
      let ms = nowMs() - t0
      note("load backend=\(backend) maxNumTokens=\(maxNum) cacheDir=\(cacheDir != nil) loadMs=\(ms) \(memoryNote())")
      log.notice("load path=\(path, privacy: .public)")
      reply(result, ["backend": backend, "loadMs": ms] as [String: Any])
    } catch {
      let message = (error as? LiteRtError)?.message ?? "\(error)"
      warn("load failed: \(message)")
      reply(result, FlutterError(code: "load_failed", message: message, details: nil))
    }
  }

  private var metalRegistered = false // worker

  /// The Metal accelerator is its own binary, which the TestFlight build embeds as LiteRtMetalAccelerator.framework. The engine's
  /// own search by name may not find it there, so it is loaded by its full path and handed to the engine's slot for a linked
  /// accelerator (LiteRtStaticLinkedAcceleratorGpuDef, exported by CLiteRTLM). Failure is only logged: the GPU load then fails
  /// or finds it itself, and Dart falls back to the CPU.
  private func registerMetalAccelerator(_ step: (String) -> Void) {
    if metalRegistered {
      step("Metal accelerator already loaded")
      return
    }
    guard let frameworks = Bundle.main.privateFrameworksPath else {
      warn("Metal accelerator: no frameworks folder")
      return
    }
    let path = frameworks + "/LiteRtMetalAccelerator.framework/LiteRtMetalAccelerator"
    step("dlopen start path=\(path) exists=\(FileManager.default.fileExists(atPath: path))")
    guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) else {
      let why = dlerror().map { String(cString: $0) } ?? "unknown"
      warn("Metal accelerator not loaded: \(why)")
      return
    }
    step("dlopen done")
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    let definition = dlsym(handle, "LiteRtAcceleratorImpl")
    let slot = dlsym(everywhere, "LiteRtStaticLinkedAcceleratorGpuDef")
    step("dlsym LiteRtAcceleratorImpl=\(definition != nil) LiteRtStaticLinkedAcceleratorGpuDef=\(slot != nil)")
    guard let definition, let slot else {
      warn("Metal accelerator: symbol not found")
      return
    }
    slot.assumingMemoryBound(to: UnsafeRawPointer?.self).pointee = UnsafeRawPointer(definition)
    metalRegistered = true
    step("accelerator slot written")
    note("Metal accelerator loaded")
  }

  /// Sessions go before their engine (the C API's ownership rule).
  private func unload() {
    checkpoints.clear()
    if let engine { litert_lm_engine_delete(engine) }
    engine = nil
  }

  // ---- cancel / stop (on the platform thread) ----

  private func cancel(_ id: Int) {
    var dropGenerate = false
    var dropWarm: FlutterResult?
    locked {
      if runningId == id {
        runCancelled = true
        cancelProcess(working)
        cancelConversation(workingConversation)
      } else if let i = queuedGenerates.firstIndex(of: id) {
        queuedGenerates.remove(at: i)
        dropGenerate = true
      } else if let i = queuedWarms.firstIndex(where: { $0.id == id }) {
        dropWarm = queuedWarms.remove(at: i).result
      }
    }
    if dropGenerate { emitDone(id, cancelled: true) }
    if let dropWarm { reply(dropWarm, ["outcome": "stopped"]) }
  }

  private func stopAll() {
    var generates: [Int] = []
    var warms: [FlutterResult] = []
    locked {
      generates = queuedGenerates
      queuedGenerates.removeAll()
      warms = queuedWarms.map { $0.result }
      queuedWarms.removeAll()
      if runningId != -1 {
        runCancelled = true
        cancelProcess(working)
        cancelConversation(workingConversation)
      }
    }
    for id in generates { emitDone(id, cancelled: true) }
    for r in warms { reply(r, ["outcome": "stopped"]) }
  }

  /// A cancelled session is never reused, only deleted.
  private func cancelProcess(_ session: OpaquePointer?) {
    guard let session else { return }
    let status = litert_lm_session_cancel_process(session)
    if status != kLiteRtLmStatusOk { warn("cancel failed: status \(status.rawValue)") }
  }

  private func cancelConversation(_ conversation: OpaquePointer?) {
    guard let conversation else { return }
    let status = litert_lm_conversation_cancel_process(conversation)
    if status != kLiteRtLmStatusOk { warn("cancel failed: status \(status.rawValue)") }
  }

  // ---- helpers (worker) ----

  private func nowMs() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

  /// A short line of the bridge's own: to os_log, and to Dart for the app log.
  private func note(_ line: String) {
    log.notice("\(line, privacy: .public)")
    emit(["log": line, "level": "info"])
  }

  private func warn(_ line: String) {
    log.error("\(line, privacy: .public)")
    emit(["log": line, "level": "warning"])
  }

  /// This app's physical footprint now and at its peak, the figures iOS's memory limit goes by.
  private func memoryNote() -> String {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard status == KERN_SUCCESS else { return "footprintMB=n/a peakMB=n/a" }
    return "footprintMB=\(info.phys_footprint >> 20) peakMB=\(info.ledger_phys_footprint_peak >> 20)"
  }

  /// Throws with the engine's last error, which is per thread: call right after the failing call.
  private func check(_ status: LiteRtLmStatusCode, _ what: String) throws {
    if status == kLiteRtLmStatusOk { return }
    var message = "status \(status.rawValue)"
    if let last = litert_lm_get_last_error_message() { message = String(cString: last) }
    throw LiteRtError(message: "\(what): \(message)")
  }

  // nil: the model's own sampling. 0 (or less): greedy. Otherwise the temperature with Gemma's top-k and top-p. The sampler type
  // is top-p in both cases, as Android's binding sets it. The caller deletes the config.
  private func makeSessionConfig(_ temperature: Double?) throws -> OpaquePointer? {
    guard let temperature else { return nil }
    let greedy = temperature <= 0
    var config: OpaquePointer?
    try check(litert_lm_session_config_create(&config), "session config")
    do {
      var params: OpaquePointer?
      try check(litert_lm_sampler_params_create(kLiteRtLmSamplerTypeTopP, &params), "sampler")
      defer { litert_lm_sampler_params_delete(params) }
      try check(litert_lm_sampler_params_set_top_k(params, greedy ? 1 : kTopK), "top k")
      try check(litert_lm_sampler_params_set_top_p(params, greedy ? 1 : kTopP), "top p")
      try check(litert_lm_sampler_params_set_temperature(params, greedy ? 0 : Float(temperature)), "temperature")
      try check(litert_lm_sampler_params_set_seed(params, 0), "seed")
      try check(litert_lm_session_config_set_sampler_params(config, params), "session sampler")
    } catch {
      litert_lm_session_config_delete(config)
      throw error
    }
    return config
  }

  private func newSession(_ engine: OpaquePointer, _ temperature: Double?) throws -> OpaquePointer {
    let config = try makeSessionConfig(temperature)
    defer { if let config { litert_lm_session_config_delete(config) } }
    var session: OpaquePointer?
    try check(litert_lm_engine_create_session(engine, config, &session), "create session")
    guard let session else { throw LiteRtError(message: "create session: no session") }
    return session
  }

  private func cloneSession(_ source: OpaquePointer) throws -> OpaquePointer {
    var clone: OpaquePointer?
    try check(litert_lm_session_clone(source, &clone), "clone session")
    guard let clone else { throw LiteRtError(message: "clone session: no session") }
    return clone
  }

  /// Hands `body` the text as the C API's input array (the engine copies what it keeps).
  private func withInput(_ text: String, _ body: (UnsafePointer<OpaquePointer?>) throws -> Void) throws {
    let bytes = Array(text.utf8)
    var data: OpaquePointer?
    let status = bytes.withUnsafeBytes {
      litert_lm_input_data_create(kLiteRtLmInputDataTypeText, $0.baseAddress, $0.count, &data)
    }
    try check(status, "input data")
    defer { litert_lm_input_data_delete(data) }
    let inputs: [OpaquePointer?] = [data]
    try inputs.withUnsafeBufferPointer { try body($0.baseAddress!) }
  }

  private func prefill(_ session: OpaquePointer, _ text: String) throws {
    try withInput(text) { try check(litert_lm_session_run_prefill(session, $0, 1), "prefill") }
  }

  private func checkCancelled() throws {
    if cancelledNow { throw LiteRtCancelled() }
  }

  private func setWorking(_ session: OpaquePointer?) {
    locked { working = session }
  }

  // The tokens the engine reports for its last prefill; nil when the benchmark info is not there.
  private func lastPrefillTokens(_ session: OpaquePointer) -> Int? {
    var info: OpaquePointer?
    guard litert_lm_session_get_benchmark_info(session, &info) == kLiteRtLmStatusOk, let info else { return nil }
    defer { litert_lm_benchmark_info_delete(info) }
    var turns = 0
    guard litert_lm_benchmark_info_get_num_prefill_turns(info, &turns) == kLiteRtLmStatusOk, turns > 0 else { return nil }
    var tokens = 0
    guard litert_lm_benchmark_info_get_prefill_token_count_at(info, turns - 1, &tokens) == kLiteRtLmStatusOk else { return nil }
    return tokens
  }

  // The engine's own messages, the same texts as Android's isContextLimitMessage. "max number of tokens" is how the C API ends a
  // stream that filled the context.
  private func isContextLimit(_ message: String) -> Bool {
    let m = message.lowercased()
    return m.contains("max_num_tokens") || m.contains("maxnumtokens") || m.contains("exceed") || m.contains("token limit")
      || m.contains("max number of tokens") || m.contains("maximum kv-cache size")
  }

  private func samplerKey(_ temperature: Double?) -> String {
    temperature.map { String($0) } ?? "default"
  }

  // ---- generate (worker) ----

  private func runGenerate(_ id: Int, _ prompt: String, _ split: Int, _ maxTokens: Int?, _ temperature: Double?, _ checkpoint: Bool) {
    let go: Bool = locked {
      guard let i = queuedGenerates.firstIndex(of: id) else { return false }
      queuedGenerates.remove(at: i)
      runningId = id
      runCancelled = false
      return true
    }
    if !go { return }
    defer {
      locked {
        runningId = -1
        working = nil
      }
    }
    generate(id, prompt, split, maxTokens, temperature, checkpoint)
  }

  private func generate(_ id: Int, _ prompt: String, _ splitIn: Int, _ maxTokens: Int?, _ temperature: Double?, _ checkpoint: Bool) {
    guard let engine else {
      emit(["id": id, "error": "No LiteRT model is loaded"])
      return
    }
    let t0 = nowMs()
    let units = Array(prompt.utf16)
    var session: OpaquePointer?
    var reused = 0
    var checkpointKind = "none"
    var prefillMs = 0
    var firstTokenMs = -1
    var chunks = 0
    var evaluated: Int?
    defer {
      setWorking(nil)
      if let session { litert_lm_session_delete(session) }
    }
    func done(_ end: String, cancelled: Bool, contextCut: Bool) {
      let totalMs = nowMs() - t0
      logRequest(units.count, reused, evaluated, prefillMs, firstTokenMs, chunks, totalMs, end)
      emitDone(id, prefillMs: prefillMs, firstTokenMs: firstTokenMs, totalMs: totalMs, reusedChars: reused,
               checkpoint: checkpointKind, chunks: chunks, cancelled: cancelled, contextCut: contextCut)
    }
    do {
      let key = samplerKey(temperature)
      // The prompt is cut at `split`, a token boundary where its last control token starts. The head is prefilled and
      // checkpointed; the tail is the stream's input. With no split the whole prompt is streamed on a fresh session.
      var cut = (splitIn >= 1 && splitIn < units.count) ? splitIn : 0
      if cut > 0 && (0xDC00...0xDFFF).contains(units[cut]) && (0xD800...0xDBFF).contains(units[cut - 1]) { cut -= 1 }
      let head = Array(units[0..<cut])
      let tail = String(decoding: units[cut...], as: UTF16.self)
      let tPrefill = nowMs()
      try checkCancelled()
      let live: OpaquePointer
      if cut == 0 {
        live = try newSession(engine, temperature)
        session = live
        setWorking(live)
      } else {
        let best = checkpoints.best(key, head)
        reused = best?.text.count ?? 0
        checkpointKind = best.map { $0.warm ? "warm" : "chat" } ?? "none"
        if let best {
          live = try cloneSession(best.handle)
        } else {
          live = try newSession(engine, temperature)
        }
        session = live
        setWorking(live)
        try checkCancelled()
        if head.count > reused {
          try prefill(live, String(decoding: head[reused...], as: UTF16.self))
          try checkCancelled()
          evaluated = lastPrefillTokens(live)
          // Taken before decoding, so the checkpoint holds exactly the head. A side question takes none.
          if checkpoint {
            let copy = try cloneSession(live)
            checkpoints.put(head, key, copy)
          }
        }
      }
      prefillMs = nowMs() - tPrefill

      var capHit = false
      let state = StreamState()
      // Runs on a library thread; the worker reads these again only after `finished`.
      state.onText = { [unowned self] text in
        if firstTokenMs < 0 { firstTokenMs = self.nowMs() - t0 }
        chunks += 1
        self.emit(["id": id, "chunk": text])
        if let maxTokens, maxTokens > 0, chunks >= maxTokens, !capHit {
          capHit = true
          self.locked { self.cancelProcess(live) }
        }
      }
      try withExtendedLifetime(state) {
        try withInput(tail) { inputs in
          try check(litert_lm_session_generate_content_stream(
            live, inputs, 1, liteRtStreamCallback, Unmanaged.passUnretained(state).toOpaque()), "generate")
          state.finished.wait()
        }
      }
      if let tailTokens = lastPrefillTokens(live) { evaluated = (evaluated ?? 0) + tailTokens }
      let cancelled = cancelledNow
      // A cancel (cancel, stop, or the token cap) is a normal end.
      var failure = state.error
      if failure?.hasPrefix("CANCELLED") == true { failure = nil }
      if let f = failure, !cancelled, !(chunks > 0 && isContextLimit(f)) { throw LiteRtError(message: f) }
      let contextCut = failure != nil && !cancelled
      done(cancelled ? "cancelled" : contextCut ? "context" : "ok", cancelled: cancelled, contextCut: contextCut)
    } catch {
      if error is LiteRtCancelled || cancelledNow {
        done("cancelled", cancelled: true, contextCut: false)
      } else {
        let message = (error as? LiteRtError)?.message ?? "\(error)"
        warn("generate failed: \(message)")
        var event: [String: Any] = ["id": id, "error": message]
        if isContextLimit(message) { event["code"] = "context_full" }
        emit(event)
      }
    }
  }

  private func logRequest(_ promptChars: Int, _ reusedChars: Int, _ evaluatedTokens: Int?, _ prefillMs: Int, _ firstTokenMs: Int,
                          _ generated: Int, _ totalMs: Int, _ end: String) {
    let tokens = evaluatedTokens.map { String($0) } ?? "n/a"
    var line = "request backend=\(backendName) promptChars=\(promptChars) reusedChars=\(reusedChars)"
    line += " evaluatedChars=\(promptChars - reusedChars) evaluatedTokens=\(tokens) prefillMs=\(prefillMs)"
    line += " firstTokenMs=\(firstTokenMs) generated=\(generated) totalMs=\(totalMs) end=\(end) \(memoryNote())"
    note(line)
  }

  // ---- generate with tokens suppressed (worker) ----

  // The final try: the text Dart rendered goes whole, as one user message, through a Conversation whose template adds nothing, so
  // the engine can suppress the given token ids (the Session API cannot). The engine puts its start token in front, as for a
  // Session. No checkpoint is used. The stream's chunks are JSON messages; their text parts are the model's text.
  private func runBanned(_ id: Int, _ prompt: String, _ banIds: [Int32], _ maxTokens: Int?, _ temperature: Double?) {
    let go: Bool = locked {
      guard let i = queuedGenerates.firstIndex(of: id) else { return false }
      queuedGenerates.remove(at: i)
      runningId = id
      runCancelled = false
      return true
    }
    if !go { return }
    defer {
      locked {
        runningId = -1
        workingConversation = nil
      }
    }
    banned(id, prompt, banIds, maxTokens, temperature)
  }

  private func banned(_ id: Int, _ prompt: String, _ banIds: [Int32], _ maxTokens: Int?, _ temperature: Double?) {
    guard let engine else {
      emit(["id": id, "error": "No LiteRT model is loaded"])
      return
    }
    let t0 = nowMs()
    var conversation: OpaquePointer?
    var firstTokenMs = -1
    var chunks = 0
    defer {
      locked { workingConversation = nil }
      if let conversation { litert_lm_conversation_delete(conversation) }
    }
    func done(_ end: String, cancelled: Bool, contextCut: Bool) {
      let totalMs = nowMs() - t0
      logRequest(prompt.utf16.count, 0, nil, 0, firstTokenMs, chunks, totalMs, "\(end) bannedTokens=\(banIds.count)")
      emitDone(id, firstTokenMs: firstTokenMs, totalMs: totalMs, chunks: chunks, cancelled: cancelled, contextCut: contextCut)
    }
    do {
      try checkCancelled()
      var config: OpaquePointer?
      try check(litert_lm_conversation_config_create(&config), "conversation config")
      defer { litert_lm_conversation_config_delete(config) }
      let sessionConfig = try makeSessionConfig(temperature)
      defer { if let sessionConfig { litert_lm_session_config_delete(sessionConfig) } }
      if let sessionConfig {
        try check(litert_lm_conversation_config_set_session_config(config, sessionConfig), "conversation session config")
      }
      try check(litert_lm_conversation_config_set_prompt_template(config, kPassThroughTemplate), "prompt template")
      var created: OpaquePointer?
      try check(litert_lm_conversation_create(engine, config, &created), "create conversation")
      guard let live = created else { throw LiteRtError(message: "create conversation: no conversation") }
      conversation = live
      locked { workingConversation = live }
      try checkCancelled()

      var suppress: OpaquePointer?
      try check(litert_lm_suppress_tokens_config_create(&suppress), "suppress config")
      defer { litert_lm_suppress_tokens_config_delete(suppress) }
      try banIds.withUnsafeBufferPointer {
        try check(litert_lm_suppress_tokens_config_set_suppress_tokens(suppress, $0.baseAddress, $0.count), "suppress tokens")
      }
      var optional: OpaquePointer?
      try check(litert_lm_conversation_optional_args_create(&optional), "optional args")
      defer { litert_lm_conversation_optional_args_delete(optional) }
      try check(litert_lm_conversation_optional_args_set_suppress_tokens_config(optional, suppress), "set suppress tokens")
      if let maxTokens, maxTokens > 0 {
        try check(litert_lm_conversation_optional_args_set_max_output_tokens(optional, Int32(maxTokens)), "max output tokens")
      }
      let data = try JSONSerialization.data(withJSONObject: ["role": "user", "content": prompt])
      let message = String(decoding: data, as: UTF8.self)

      let state = StreamState()
      // Runs on a library thread; the worker reads these again only after `finished`.
      state.onText = { [unowned self] json in
        let text = messageText(json)
        if text.isEmpty { return }
        if firstTokenMs < 0 { firstTokenMs = self.nowMs() - t0 }
        chunks += 1
        self.emit(["id": id, "chunk": text])
      }
      try withExtendedLifetime(state) {
        try check(litert_lm_conversation_send_message_stream(
          live, message, nil, optional, liteRtStreamCallback, Unmanaged.passUnretained(state).toOpaque()), "generate")
        state.finished.wait()
      }
      let cancelled = cancelledNow
      var failure = state.error
      if failure?.hasPrefix("CANCELLED") == true { failure = nil }
      if let f = failure, !cancelled, !(chunks > 0 && isContextLimit(f)) { throw LiteRtError(message: f) }
      let contextCut = failure != nil && !cancelled
      done(cancelled ? "cancelled" : contextCut ? "context" : "ok", cancelled: cancelled, contextCut: contextCut)
    } catch {
      if error is LiteRtCancelled || cancelledNow {
        done("cancelled", cancelled: true, contextCut: false)
      } else {
        let message = (error as? LiteRtError)?.message ?? "\(error)"
        warn("generate with suppressed tokens failed: \(message)")
        var event: [String: Any] = ["id": id, "error": message]
        if isContextLimit(message) { event["code"] = "context_full" }
        emit(event)
      }
    }
  }

  // ---- warm (worker) ----

  private func runWarm(_ id: Int, _ prefix: String, _ temperature: Double?, _ checkOnly: Bool, _ fresh: Bool, _ chat: Bool) {
    let queued: FlutterResult? = locked {
      guard let i = queuedWarms.firstIndex(where: { $0.id == id }) else { return nil }
      let r = queuedWarms.remove(at: i).result
      runningId = id
      runCancelled = false
      return r
    }
    guard let result = queued else { return }
    defer {
      locked {
        runningId = -1
        working = nil
      }
    }
    do {
      let answer = try warm(prefix, temperature, checkOnly, fresh, chat)
      reply(result, answer)
    } catch {
      if error is LiteRtCancelled || cancelledNow {
        reply(result, ["outcome": "stopped"])
      } else {
        let message = (error as? LiteRtError)?.message ?? "\(error)"
        warn("warm failed: \(message)")
        reply(result, FlutterError(code: "warm_failed", message: message, details: nil))
      }
    }
  }

  private func warm(_ prefix: String, _ temperature: Double?, _ checkOnly: Bool, _ fresh: Bool, _ chat: Bool) throws -> [String: Any] {
    let t0 = nowMs()
    guard let engine else { throw LiteRtError(message: "No LiteRT model is loaded") }
    let key = samplerKey(temperature)
    let units = Array(prefix.utf16)
    let held = checkpoints.covers(key, units, exact: fresh)
    if checkOnly {
      let outcome = held != nil ? "covered" : "read"
      note("warm check backend=\(backendName) chars=\(units.count) outcome=\(outcome)")
      var answer: [String: Any] = ["outcome": outcome]
      if let tokens = held?.tokens { answer["tokens"] = tokens }
      return answer
    }
    if held != nil || units.isEmpty {
      var answer: [String: Any] = ["outcome": "read"]
      if let tokens = held?.tokens { answer["tokens"] = tokens }
      return answer
    }
    var session: OpaquePointer?
    var kept = false
    defer {
      setWorking(nil)
      if !kept, let session { litert_lm_session_delete(session) }
    }
    try checkCancelled()
    // Start from the longest checkpoint that already starts the prefix (a warm after a changed prompt reuses what it can).
    let base = checkpoints.best(key, units)
    let reused = base?.text.count ?? 0
    let live: OpaquePointer
    if let base {
      live = try cloneSession(base.handle)
    } else {
      live = try newSession(engine, temperature)
    }
    session = live
    setWorking(live)
    try checkCancelled()
    try prefill(live, String(decoding: units[reused...], as: UTF16.self))
    let tokens = lastPrefillTokens(live).map { $0 + (base?.tokens ?? 0) }
    // The session itself becomes the checkpoint: a cancel must not reach it any more, and a cancelled one is not kept.
    try locked {
      if runCancelled { throw LiteRtCancelled() }
      working = nil
    }
    checkpoints.put(units, key, live, tokens: tokens, warm: !chat)
    kept = true
    let counted = tokens.map { String($0) } ?? "n/a"
    note("warm backend=\(backendName) chat=\(chat) chars=\(units.count) reusedChars=\(reused) evaluatedTokens=\(counted) ms=\(nowMs() - t0) \(memoryNote())")
    var answer: [String: Any] = ["outcome": "read"]
    if let tokens { answer["tokens"] = tokens }
    return answer
  }
}
