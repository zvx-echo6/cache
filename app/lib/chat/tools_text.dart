import 'dart:convert';

import 'package:cache_llama/cache_llama.dart';

/// Text tools (on by default): the tools are given to the model as one-line signatures in the system prompt instead of a `tools`
/// field, and the model's own tool-call text is parsed here instead of by the engine. In the app only a LiteRT model has a family
/// here (chatToolFamilyFor), so a GGUF model keeps the structured `tools` path.
///
/// Nothing, or `--dart-define=CACHE_TOOLS_TEXT=true`: on; the model family comes from the active model (the app).
/// `--dart-define=CACHE_TOOLS_TEXT=lfm2` or `=gemma4`: on, with that family forced (the eval harness, which has no active model).
/// Anything else (`false`): off, the structured `tools` path for every model.
const String kToolsText = String.fromEnvironment('CACHE_TOOLS_TEXT');

/// Whether the switch value [value] leaves the text tools on.
bool toolsTextFor(String value) => value.isEmpty || value == 'true' || value == 'lfm2' || value == 'gemma4';

/// Whether [kToolsText] leaves the text tools on.
bool get toolsTextOn => toolsTextFor(kToolsText);

/// The family [kToolsText] forces, or null.
String? get forcedToolFamily => kToolsText == 'lfm2' || kToolsText == 'gemma4' ? kToolsText : null;

/// The tool-call text syntaxes of the model families (llama.cpp architecture names, as `architectureOf` gives them).
enum ToolFamily {
  /// `<|tool_call_start|>[name(arg='v', n=1, ok=True, l=[1, 2]), name2(...)]<|tool_call_end|>` (LFM2.5 chat template).
  lfm,

  /// `<|tool_call>call:name{key:<|"|>text<|"|>,n:1,ok:true,l:[1,2]}<tool_call|>` (Gemma 4 chat template).
  gemma;

  static ToolFamily? ofArchitecture(String? architecture) => switch (architecture) {
        'lfm2' => ToolFamily.lfm,
        'gemma4' => ToolFamily.gemma,
        _ => null,
      };
}

/// The tools as the system prompt shows them: a header and one line per tool, built from the same [schemas] the structured path
/// sends. A tool whose description already starts with its signature (`name(arg, arg?) -> result`) is shown as that description;
/// otherwise the signature is built from its parameters (an optional one has `?`). Each parameter that lists its values (an enum)
/// has them appended (`Values: mode=drive|walk`), since the signature alone would not tell the model which words are valid.
String renderToolSignatures(List<Map<String, dynamic>> schemas) {
  final lines = <String>['Tools:'];
  for (final s in schemas) {
    final f = (s['function'] as Map).cast<String, dynamic>();
    final name = f['name'] as String;
    final description = (f['description'] as String?)?.trim() ?? '';
    final params = ((f['parameters'] as Map?)?['properties'] as Map?)?.cast<String, dynamic>() ?? const {};
    final required = (((f['parameters'] as Map?)?['required']) as List?)?.cast<String>() ?? const [];
    final values = <String>[
      for (final e in params.entries)
        if (e.value is Map && (e.value as Map)['enum'] is List) '${e.key}=${((e.value as Map)['enum'] as List).join('|')}',
    ];
    final String line;
    if (description.startsWith('$name(')) {
      line = description;
    } else {
      final args = [for (final k in params.keys) required.contains(k) ? k : '$k?'].join(', ');
      line = '$name($args) -> $description';
    }
    final lastBreak = line.lastIndexOf('\n');
    // A tool whose description has lines of its own (act's action list) keeps them; the values go on the first line.
    if (values.isEmpty) {
      lines.add(line);
    } else if (lastBreak < 0) {
      lines.add('$line Values: ${values.join('; ')}.');
    } else {
      final first = line.substring(0, line.indexOf('\n'));
      lines.add('$first Values: ${values.join('; ')}.${line.substring(line.indexOf('\n'))}');
    }
  }
  return lines.join('\n');
}

/// What [parseToolCallText] found in a model's text.
class ParsedToolText {
  const ParsedToolText({required this.content, required this.calls, required this.malformed});

  /// The text with every tool-call span taken out (an unclosed opening takes the rest of the text with it).
  final String content;

  /// The calls read, in order: name and the JSON object text of the arguments.
  final List<({String name, String arguments})> calls;

  /// A call span was present but could not be read as a call (bad syntax, or no closing marker): the engine's parse failure.
  final bool malformed;
}

const _lfmOpen = '<|tool_call_start|>', _lfmClose = '<|tool_call_end|>';
const _gemmaOpen = '<|tool_call>', _gemmaClose = '<tool_call|>';
const _gemmaQuote = '<|"|>';

/// Reads the tool calls a model of [family] wrote as text. It reads the machine format of the chat template only: no keywords or
/// language rules. Malformed text gives [ParsedToolText.malformed] and no call from the bad span (as an engine parse failure gives no
/// call and the loop treats the text as the answer).
ParsedToolText parseToolCallText(String text, ToolFamily family) {
  final (open, close) = family == ToolFamily.lfm ? (_lfmOpen, _lfmClose) : (_gemmaOpen, _gemmaClose);
  final out = StringBuffer();
  final calls = <({String name, String arguments})>[];
  var malformed = false;
  var i = 0;
  while (true) {
    final at = text.indexOf(open, i);
    if (at < 0) {
      out.write(text.substring(i));
      break;
    }
    out.write(text.substring(i, at));
    final start = at + open.length;
    final end = text.indexOf(close, start);
    if (end < 0) {
      // No closing marker: for a Gemma call that is also how a second call begins (the model may leave out the close).
      malformed = true;
      break;
    }
    final body = text.substring(start, end);
    final parsed = family == ToolFamily.lfm ? _parseLfmBody(body) : _parseGemmaBody(body);
    if (parsed == null) {
      malformed = true;
    } else {
      calls.addAll(parsed);
    }
    i = end + close.length;
  }
  return ParsedToolText(content: out.toString(), calls: calls, malformed: malformed);
}

/// [p] with its text parsed for [family]: the call spans out of [PartialMessage.content], the calls read into
/// [PartialMessage.toolCalls], and [PartialMessage.parseError] set for a malformed span (the final message only; a streamed partial
/// may still be waiting for its closing marker). Every other field is kept.
PartialMessage withParsedToolCalls(PartialMessage p, ToolFamily family) {
  final r = parseToolCallText(p.content, family);
  final open = family == ToolFamily.lfm ? _lfmOpen : _gemmaOpen;
  if (r.calls.isEmpty && !r.malformed && !p.content.contains(open)) return p;
  var n = 0;
  return PartialMessage(
    content: r.content,
    reasoning: p.reasoning,
    toolCalls: [
      ...p.toolCalls,
      for (final c in r.calls) ToolCall(id: 'call_${n++}', name: c.name, arguments: c.arguments),
    ],
    isFinal: p.isFinal,
    parseError: p.parseError ?? (p.isFinal && r.malformed ? 'malformed tool call text' : null),
    promptTokens: p.promptTokens,
    generatedTokens: p.generatedTokens,
    reusedTokens: p.reusedTokens,
    startMs: p.startMs,
    firstTokenMs: p.firstTokenMs,
    totalMs: p.totalMs,
    prefixNote: p.prefixNote,
    cutByContext: p.cutByContext,
  );
}

// ---- LFM: [name(arg=value, ...), name(...)] ----

List<({String name, String arguments})>? _parseLfmBody(String body) {
  final r = _Reader(body);
  r.skipSpace();
  if (!r.eat('[')) return null;
  final calls = <({String name, String arguments})>[];
  r.skipSpace();
  if (r.eat(']')) return r.atEnd ? calls : null;
  while (true) {
    r.skipSpace();
    final name = r.identifier();
    if (name == null) return null;
    r.skipSpace();
    if (!r.eat('(')) return null;
    final args = <String, dynamic>{};
    r.skipSpace();
    if (!r.eat(')')) {
      while (true) {
        r.skipSpace();
        final key = r.identifier();
        if (key == null) return null;
        r.skipSpace();
        if (!r.eat('=')) return null;
        r.skipSpace();
        final v = _lfmValue(r);
        if (v == _bad) return null;
        args[key] = v;
        r.skipSpace();
        if (r.eat(',')) continue;
        if (r.eat(')')) break;
        return null;
      }
    }
    calls.add((name: name, arguments: jsonEncode(args)));
    r.skipSpace();
    if (r.eat(',')) continue;
    if (r.eat(']')) break;
    return null;
  }
  r.skipSpace();
  return r.atEnd ? calls : null;
}

const Object _bad = _Bad();

class _Bad {
  const _Bad();
}

Object? _lfmValue(_Reader r) {
  final c = r.peek();
  if (c == null) return _bad;
  if (c == "'" || c == '"') return _lfmString(r);
  if (c == '[') {
    r.pos++;
    final list = <Object?>[];
    r.skipSpace();
    if (r.eat(']')) return list;
    while (true) {
      r.skipSpace();
      final v = _lfmValue(r);
      if (v == _bad) return _bad;
      list.add(v);
      r.skipSpace();
      if (r.eat(',')) continue;
      if (r.eat(']')) return list;
      return _bad;
    }
  }
  if (c == '{') {
    r.pos++;
    final map = <String, Object?>{};
    r.skipSpace();
    if (r.eat('}')) return map;
    while (true) {
      r.skipSpace();
      final k = r.peek();
      if (k != "'" && k != '"') return _bad;
      final key = _lfmString(r);
      if (key == _bad) return _bad;
      r.skipSpace();
      if (!r.eat(':')) return _bad;
      r.skipSpace();
      final v = _lfmValue(r);
      if (v == _bad) return _bad;
      map[key as String] = v;
      r.skipSpace();
      if (r.eat(',')) continue;
      if (r.eat('}')) return map;
      return _bad;
    }
  }
  return _bare(r);
}

/// A quoted string with Python escapes (the template writes `\\`, `\'`, `\n`, `\r` and leaves other characters as they are).
Object _lfmString(_Reader r) {
  final q = r.text[r.pos++];
  final b = StringBuffer();
  while (r.pos < r.text.length) {
    final c = r.text[r.pos++];
    if (c == q) return b.toString();
    if (c == r'\') {
      if (r.pos >= r.text.length) return _bad;
      final e = r.text[r.pos++];
      b.write(switch (e) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        _ => e,
      });
    } else {
      b.write(c);
    }
  }
  return _bad;
}

/// A bare word: a number, True/False/None (also true/false/null).
Object? _bare(_Reader r) {
  final m = RegExp(r'[^\s,)\]}:]+').matchAsPrefix(r.text, r.pos);
  if (m == null) return _bad;
  final w = m.group(0)!;
  r.pos = m.end;
  switch (w) {
    case 'True' || 'true':
      return true;
    case 'False' || 'false':
      return false;
    case 'None' || 'null':
      return null;
  }
  final n = num.tryParse(w);
  return n ?? _bad;
}

// ---- Gemma: call:name{key:value,...} (one or more calls back to back inside the markers is not used: each has its own) ----

List<({String name, String arguments})>? _parseGemmaBody(String body) {
  final r = _Reader(body);
  r.skipSpace();
  if (!r.eatWord('call:')) return null;
  final name = r.identifier();
  if (name == null) return null;
  if (!r.eat('{')) return null;
  final map = _gemmaMapBody(r, '}');
  if (map == _bad) return null;
  r.skipSpace();
  if (!r.atEnd) return null;
  return [(name: name, arguments: jsonEncode(map))];
}

/// Entries up to [closer] (consumed): `key:value` pairs, the key bare or in `<|"|>` quotes.
Object? _gemmaMapBody(_Reader r, String closer) {
  final map = <String, Object?>{};
  r.skipSpace();
  if (r.eat(closer)) return map;
  while (true) {
    r.skipSpace();
    String? key;
    if (r.startsWith(_gemmaQuote)) {
      final s = _gemmaString(r);
      if (s == _bad) return _bad;
      key = s as String;
    } else {
      key = r.identifier();
    }
    if (key == null) return _bad;
    r.skipSpace();
    if (!r.eat(':')) return _bad;
    r.skipSpace();
    final v = _gemmaValue(r);
    if (v == _bad) return _bad;
    map[key] = v;
    r.skipSpace();
    if (r.eat(',')) continue;
    if (r.eat(closer)) return map;
    return _bad;
  }
}

Object? _gemmaValue(_Reader r) {
  if (r.startsWith(_gemmaQuote)) return _gemmaString(r);
  final c = r.peek();
  if (c == null) return _bad;
  if (c == '[') {
    r.pos++;
    final list = <Object?>[];
    r.skipSpace();
    if (r.eat(']')) return list;
    while (true) {
      r.skipSpace();
      final v = _gemmaValue(r);
      if (v == _bad) return _bad;
      list.add(v);
      r.skipSpace();
      if (r.eat(',')) continue;
      if (r.eat(']')) return list;
      return _bad;
    }
  }
  if (c == '{') {
    r.pos++;
    return _gemmaMapBody(r, '}');
  }
  return _bare(r);
}

/// `<|"|>text<|"|>`: the text is taken as it stands up to the next quote marker.
Object _gemmaString(_Reader r) {
  r.pos += _gemmaQuote.length;
  final end = r.text.indexOf(_gemmaQuote, r.pos);
  if (end < 0) return _bad;
  final s = r.text.substring(r.pos, end);
  r.pos = end + _gemmaQuote.length;
  return s;
}

class _Reader {
  _Reader(this.text);

  final String text;
  int pos = 0;

  bool get atEnd => pos >= text.length;

  String? peek() => pos < text.length ? text[pos] : null;

  void skipSpace() {
    while (pos < text.length && (text[pos] == ' ' || text[pos] == '\n' || text[pos] == '\t' || text[pos] == '\r')) {
      pos++;
    }
  }

  bool eat(String c) {
    if (text.startsWith(c, pos)) {
      pos += c.length;
      return true;
    }
    return false;
  }

  bool eatWord(String w) => eat(w);

  bool startsWith(String s) => text.startsWith(s, pos);

  String? identifier() {
    final m = RegExp(r'[A-Za-z_][A-Za-z0-9_.]*').matchAsPrefix(text, pos);
    if (m == null) return null;
    pos = m.end;
    return m.group(0);
  }
}
