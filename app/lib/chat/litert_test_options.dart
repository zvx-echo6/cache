/// The test-only LiteRT options of Ask settings (internal-acceptance builds only, see internal_acceptance.dart).
///
/// The final try is the one extra request after a capped request gave no answer (text tools only; tool_loop.dart).
enum FinalTry {
  /// The flattened request (the default).
  flattened('flattened'),

  /// Flattened, with the system prompt and time line that do not mention tools.
  noTools('no_tools'),

  /// Flattened, with the prompt ending in an already closed think block.
  prefill('prefill'),

  /// Both.
  noToolsPrefill('no_tools_prefill');

  const FinalTry(this.logName);
  final String logName;

  bool get dropsTools => this == noTools || this == noToolsPrefill;
  bool get closesThink => this == prefill || this == noToolsPrefill;

  static FinalTry byName(Object? name) => values.firstWhere((v) => v.logName == name, orElse: () => flattened);
}

/// The request key that asks the LiteRT runtime to close the prompt's open think block ([FinalTry.closesThink]).
const String kCloseThinkKey = 'cache_close_think';

/// The request key that asks the LiteRT runtime to suppress the model's tool-call tokens: the final try with text tools.
const String kBanCallsKey = 'cache_ban_calls';
