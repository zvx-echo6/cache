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

Row labelScore(Row row, {required bool library, required bool live}) {
  final requiresLibrary = row['offline_answerable'] != 'no';
  final needsLive = row['time_sensitive'] == 'yes';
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
    'misses': misses,
    'label_match': misses.isEmpty,
  };
}
