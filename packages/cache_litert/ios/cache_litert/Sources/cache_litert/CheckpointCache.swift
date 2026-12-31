/// The prompt checkpoints of the LiteRT bridge: a port of android/app/src/litert/.../CheckpointCache.kt, with the same rules.
/// `T` is whatever holds the engine state for a text (the bridge uses a LiteRT session); this class never calls into it, it only
/// hands it to `onEvict` when it leaves the cache.
///
/// Texts are UTF-16 code units, as on the channel and as Kotlin compares them (Swift's String.hasPrefix compares canonically
/// equivalent characters, which is not the same text to the engine).
///
/// - An entry is (text, sampler key, handle). It can be reused only by a prompt head that starts with its text and has the same
///   sampler key.
/// - `best` returns the longest such entry.
/// - At most `maxEntries` are kept; the least recently used one is evicted first.
final class CheckpointCache<T> {
  /// `warm`: the entry was put by a warm (only for the label in events and logs).
  final class Entry {
    let text: [UInt16]
    let sampler: String
    let handle: T
    let tokens: Int?
    let warm: Bool
    fileprivate var lastUsed: Int64 = 0

    fileprivate init(text: [UInt16], sampler: String, handle: T, tokens: Int?, warm: Bool) {
      self.text = text
      self.sampler = sampler
      self.handle = handle
      self.tokens = tokens
      self.warm = warm
    }
  }

  private let maxEntries: Int
  private let onEvict: (T) -> Void
  private var entries: [Entry] = []
  private var clock: Int64 = 0

  init(maxEntries: Int = 2, onEvict: @escaping (T) -> Void) {
    self.maxEntries = maxEntries
    self.onEvict = onEvict
  }

  /// Entries held.
  var count: Int { entries.count }

  private func tick() -> Int64 {
    clock += 1
    return clock
  }

  /// The longest entry of this sampler whose text starts `head`; nil when there is none. Marks it recently used.
  func best(_ sampler: String, _ head: [UInt16]) -> Entry? {
    var found: Entry?
    for e in entries {
      if e.sampler != sampler || e.text.count > head.count || !head.starts(with: e.text) { continue }
      if e.text.count > (found?.text.count ?? -1) { found = e }
    }
    found?.lastUsed = tick()
    return found
  }

  /// An entry of this sampler that already holds `prefix` (its text is the prefix or extends it), or nil. With `exact` (a new
  /// chat, which has no use for another chat's checkpoint) only an entry whose text is the prefix counts.
  func covers(_ sampler: String, _ prefix: [UInt16], exact: Bool = false) -> Entry? {
    entries.first { $0.sampler == sampler && (exact ? $0.text == prefix : $0.text.starts(with: prefix)) }
  }

  /// Keeps `handle`; evicts the least recently used entries beyond `maxEntries`. When an entry already holds the same text and
  /// sampler, `handle` itself is evicted instead (the text is held once).
  func put(_ text: [UInt16], _ sampler: String, _ handle: T, tokens: Int? = nil, warm: Bool = false) {
    if entries.contains(where: { $0.sampler == sampler && $0.text == text }) {
      onEvict(handle)
      return
    }
    let entry = Entry(text: text, sampler: sampler, handle: handle, tokens: tokens, warm: warm)
    entry.lastUsed = tick()
    entries.append(entry)
    while entries.count > maxEntries {
      guard let victim = entries.indices.min(by: { entries[$0].lastUsed < entries[$1].lastUsed }) else { return }
      onEvict(entries.remove(at: victim).handle)
    }
  }

  /// Evicts everything.
  func clear() {
    let all = entries
    entries.removeAll()
    for e in all { onEvict(e.handle) }
  }
}
