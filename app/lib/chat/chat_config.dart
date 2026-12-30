/// Whether chat requests ask the model to think before answering. Off by default: on a phone,
/// thinking makes answers much slower. One constant so it can become a setting later.
const bool kEnableThinking = false;

/// The most tokens one model request may generate, the cap on a reply that runs away (lowered from the eval's 2048); the
/// longest eval reply was 835 tokens. The engine stops at this count and the answer is what was generated.
const int kMaxTokens = 1200;
