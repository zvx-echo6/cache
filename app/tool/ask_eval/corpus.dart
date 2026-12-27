import 'dart:convert';
import 'dart:io';

typedef Row = Map<String, dynamic>;

/// The Markdown's numbered headings and collection references bind review order
/// to the JSONL IDs. Fragments with identical wording remain distinct cases.
List<Row> loadQuestions(File corpus, {File? review}) {
  final byId = <String, Row>{};
  for (final line in corpus.readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    final row = jsonDecode(line) as Row;
    final id = row['id'] as String;
    if (id.isEmpty ||
        byId.containsKey(id) ||
        (row['question_verbatim'] as String).trim().isEmpty ||
        !const {'yes', 'partly', 'no'}.contains(row['offline_answerable']) ||
        !const {'yes', 'no'}.contains(row['time_sensitive']) ||
        row['category'] is! int) {
      throw FormatException('Invalid or duplicate row $id');
    }
    byId[id] = row;
  }
  if (byId.isEmpty) throw const FormatException('Empty corpus');
  if (review == null) return byId.values.toList();
  final ordered = <Row>[];
  final seen = <String>{};
  String? title;
  for (final line in review.readAsLinesSync()) {
    final heading = RegExp(r'^(\d+)\. \*\*(.*)\*\*\s*$').firstMatch(line);
    if (heading != null) {
      if (title != null || int.parse(heading[1]!) != ordered.length + 1) {
        throw FormatException('Unexpected review heading: $line');
      }
      title = heading[2];
    }
    final reference = RegExp(
      r'^\s*- ChatGPT list row (\d+)\.',
    ).firstMatch(line);
    if (reference == null) continue;
    final id = 'c600-${reference[1]!.padLeft(3, '0')}';
    final row = byId[id];
    if (row == null || !seen.add(id) || row['question_verbatim'] != title) {
      throw FormatException('Review ID and wording disagree: $id');
    }
    ordered.add(row);
    title = null;
  }
  if (ordered.length != 50 || title != null) {
    throw const FormatException('Expected 50 complete review entries');
  }
  return ordered;
}

/// A JSONL file of objects keyed by their "id" (the locations and labels files beside the corpus).
Map<String, Row> loadById(File file) {
  final byId = <String, Row>{};
  for (final line in file.readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    final row = jsonDecode(line) as Row;
    final id = row['id'];
    if (id is! String || id.isEmpty || byId.containsKey(id)) {
      throw FormatException('Invalid or duplicate id in ${file.path}: $id');
    }
    byId[id] = row;
  }
  return byId;
}

/// Which tools a question needed, scored against what the model did. With a corrected label (labels.jsonl: `needs` is
/// the list of tools the answer needs, e.g. ["search", "live_data:openmeteo-forecast"]) the library is required only
/// when `needs` has "search", and live data only when it has a live_data entry. Without one, the corpus's own labels
/// apply, except that a pure calculation (needs "CALC" alone) does not require the library.
Row labelScore(Row row, {required bool library, required bool live, Row? label}) {
  final bool requiresLibrary;
  final bool needsLive;
  if (label != null) {
    final needs = [for (final n in label['needs'] as List) n as String];
    requiresLibrary = needs.contains('search');
    needsLive = needs.any((n) => n == 'live_data' || n.startsWith('live_data:'));
  } else {
    final corpusNeeds = '${row['needs'] ?? ''}'.split(',').map((n) => n.trim()).where((n) => n.isNotEmpty).toSet();
    final pureCalculation = corpusNeeds.isNotEmpty && corpusNeeds.every((n) => n == 'CALC');
    requiresLibrary = row['offline_answerable'] != 'no' && !pureCalculation;
    needsLive = row['time_sensitive'] == 'yes';
  }
  final misses = [
    if (requiresLibrary && !library) 'missed_library',
    if (needsLive && !live) 'missed_live',
    if (!needsLive && live) 'unnecessary_live',
  ];
  return {
    'library_attempted': library,
    'live_attempted': live,
    'library_required': requiresLibrary,
    'live_required': needsLive,
    'label_source': label != null ? 'labels' : 'corpus',
    if (label != null) 'should_say_not_found': label['intended_unanswerable'] == true,
    'misses': misses,
    'label_match': misses.isEmpty,
  };
}
