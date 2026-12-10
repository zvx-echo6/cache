import 'dart:convert';
import 'dart:async';
import 'dart:io' show FileSystemException;
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import '../platform.dart' as platform;
import '../notebook/save_bytes.dart';
import 'tccc_model.dart';

class TcccExportException implements Exception {
  const TcccExportException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// No file or network side effect: caller explicitly chooses export and destination.
Future<Uint8List> buildTcccPdf(TcccRecord record, {AssetBundle? assets, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccExport,
      suboperation: DiagnosticSuboperation.tcccPdfBuild);
  try {
    final bundle = assets ?? rootBundle;
    final fields =
        (jsonDecode(await bundle.loadString('assets/firstaid/pdf-fields.json'))
                as List)
            .cast<Map<String, dynamic>>();
    final font = pw.Font.ttf(
      await bundle.load('assets/fonts/RobotoMono-Bold.ttf'),
    );
    final doc = pw.Document(
      title: 'TCCC card',
      author: 'Cache',
      creator: 'Cache',
      compress: true,
    );
    final labels = {
      for (final group in tcccGroups.values)
        for (final f in group) f.key: f.label,
    };
    final retired = {for (final f in tcccRetiredFields) f.key};
    final allowed = {...labels.keys, ...retired};
    if (record.fields.entries.any(
      (e) => e.value.isNotEmpty && !allowed.contains(e.key),
    )) {
      throw const TcccExportException(
        'This card contains fields this exporter cannot print. The record is unchanged.',
      );
    }
    String text(Map<String, dynamic> field) {
      final key = field['key'] as String, mode = field['mode'] as String;
      // Removed combat-only fields: the box stays blank even when an older card holds a value.
      if (retired.contains(key)) return '';
      if (mode == 'flag') return record.value(key) == 'true' ? 'X' : '';
      if (mode.startsWith('equals:')) {
        return record.value(key) == mode.substring(7) ? 'X' : '';
      }
      if (mode.startsWith('mechanism:')) {
        return record.value(key) == 'true' ||
                record.marks.any((m) => m.mechanisms.contains(mode.substring(10)))
            ? 'X'
            : '';
      }
      if (mode.startsWith('pulse:')) {
        final i = mode.substring(6);
        return [
          record.value('v${i}_pulse'),
          record.value('v${i}_location'),
        ].where((s) => s.isNotEmpty).join(' ');
      }
      if (mode == 'other') {
        return [
          record.value(key),
          for (final m in record.marks)
            if (m.other.isNotEmpty)
              'Mark ${record.marks.indexOf(m) + 1}: ${m.other}',
        ].where((s) => s.isNotEmpty).join('; ');
      }
      if (mode == 'notes') {
        return [
          record.value('notes'),
          if (record.value('other_types').isNotEmpty)
            'Other device types: ${record.value('other_types')}',
          for (final m in record.marks)
            if (m.tqLimb == '')
              'Mark ${record.marks.indexOf(m) + 1} TQ (limb not recorded): type ${m.tqType.isEmpty ? 'not recorded' : m.tqType}; time ${m.tqTime.isEmpty ? 'not recorded' : m.tqTime}',
        ].where((s) => s.isNotEmpty).join('\n');
      }
      return record.value(key);
    }

    for (var page = 1; page <= 2; page++) {
      final background = pw.MemoryImage(
        (await bundle.load(
          'assets/firstaid/dd1380-$page.png',
        )).buffer.asUint8List(),
      );
      doc.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.letter,
          margin: pw.EdgeInsets.zero,
          build: (context) => pw.Stack(
            children: [
              pw.Positioned.fill(
                child: pw.Image(background, fit: pw.BoxFit.fill),
              ),
              for (final f in fields.where((f) => f['page'] == page))
                if (text(f).isNotEmpty)
                  pw.Positioned(
                    left: (f['rect'][0] as num).toDouble() + .7,
                    top: 792 - (f['rect'][3] as num).toDouble() + .4,
                    child:
                        (f['mode'] == 'flag' ||
                            (f['mode'] as String).startsWith('equals:') ||
                            (f['mode'] as String).startsWith('mechanism:'))
                        ? pw.CustomPaint(
                            size: const PdfPoint(8, 8),
                            painter: (canvas, size) {
                              canvas.setLineWidth(.8);
                              canvas.drawLine(1, 1, 7, 7);
                              canvas.drawLine(1, 7, 7, 1);
                              canvas.strokePath();
                            },
                          )
                        : _FormText(
                            text(f),
                            font,
                            (f['rect'][2] as num).toDouble() -
                                (f['rect'][0] as num).toDouble() -
                                1.4,
                            (f['rect'][3] as num).toDouble() -
                                (f['rect'][1] as num).toDouble() -
                                .8,
                            labels[f['key']] ?? 'Recorded details',
                          ),
                  ),
              if (page == 1)
                pw.Positioned.fill(
                  child: pw.CustomPaint(
                    size: const PdfPoint(612, 792),
                    painter: (canvas, size) {
                      canvas.setStrokeColor(PdfColors.black);
                      canvas.setLineWidth(.7);
                      for (final m in record.marks) {
                        final x =
                            (m.side == 'front' ? 120.6000061 : 295.1999969) +
                            m.x * 100.8;
                        final y = 333.3540039 + (1 - m.y) * 226.799;
                        canvas.drawLine(x - 3, y - 3, x + 3, y + 3);
                        canvas.drawLine(x - 3, y + 3, x + 3, y - 3);
                        canvas.strokePath();
                        if (m.mechanisms.length > 1 || record.marks.length > 1) {
                          for (final mechanism in m.mechanisms.where(tcccMechanisms.contains)) {
                            final f = fields.firstWhere(
                              (f) =>
                                  f['page'] == 1 &&
                                  f['mode'] == 'mechanism:$mechanism',
                            );
                            final rect = (f['rect'] as List).cast<num>();
                            canvas.drawLine(
                              (rect[0] + rect[2]) / 2,
                              rect[1].toDouble() - 1,
                              x,
                              y,
                            );
                            canvas.strokePath();
                          }
                        }
                      }
                    },
                  ),
                ),
            ],
          ),
        ),
      );
    }
    final bytes = await doc.save();
    span?.end(DiagnosticOutcome.succeeded);
    return bytes;
  } catch (e) {
    _tcccExportFailure(span, e);
    rethrow;
  }
}

/// Layout with a readable minimum; never silently drops text to force a two-page result.
class _FormText extends pw.Widget {
  _FormText(this.text, this.font, this.width, this.height, this.label);
  final String text, label;
  final pw.Font font;
  final double width, height;
  pw.Text? _child;
  @override
  void layout(
    pw.Context context,
    pw.BoxConstraints constraints, {
    bool parentUsesSize = false,
  }) {
    final pdfFont = font.getFont(context);
    if (text.runes.any(
      (r) => r != 10 && r != 13 && r != 9 && !pdfFont.isRuneSupported(r),
    )) {
      throw TcccExportException(
        'The PDF font cannot print a character in $label. The card is unchanged.',
      );
    }
    for (var size = 10.0; size >= 7; size -= .5) {
      final child = pw.Text(
        text,
        style: pw.TextStyle(font: font, fontSize: size, lineSpacing: 0),
      );
      child.layout(context, pw.BoxConstraints(maxWidth: width));
      if (child.box!.height <= height && child.box!.width <= width + .01) {
        _child = child;
        box = PdfRect(0, 0, width, height);
        return;
      }
    }
    throw TcccExportException(
      '$label is too long to fit the two-sided form legibly. Shorten it for export; the saved card is unchanged.',
    );
  }

  @override
  void paint(pw.Context context) {
    super.paint(context);
    final child = _child!;
    child.box = PdfRect(
      box!.left,
      box!.top - child.box!.height,
      child.box!.width,
      child.box!.height,
    );
    child.paint(context);
  }
}

Future<bool> exportTcccPdf(TcccRecord record, {DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccExport,
      suboperation: DiagnosticSuboperation.tcccPdfExport);
  try {
    final bytes = await runWithDiagnosticContext(span,
        () => buildTcccPdf(record, diagnostics: () => recorder));
    // Generic file name avoids exposing patient identity through the file picker or recent-file lists.
    const name = 'TCCC-card.pdf';
    if (platform.isWeb) {
      saveBytesInBrowser(name, 'application/pdf', bytes);
      span?.event(DiagnosticPhase.admitted);
      span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      return true;
    }
    final selected = await FilePicker.saveFile(
          fileName: name,
          bytes: bytes,
          mimeType: 'application/pdf',
        ) !=
        null;
    span?.end(selected ? DiagnosticOutcome.completedUnknown : DiagnosticOutcome.cancelled,
        reason: selected ? DiagnosticReason.unknown : DiagnosticReason.cancelled);
    return selected;
  } catch (e) {
    _tcccExportFailure(span, e);
    rethrow;
  }
}

void _tcccExportFailure(DiagnosticSpan? span, Object error) {
  final reason = error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
      : error is TcccExportException ? DiagnosticReason.unknown
      : error is FormatException ? DiagnosticReason.decode
      : error is FileSystemException ? DiagnosticReason.io
      : error is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception;
  final outcome = error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code)
      ? DiagnosticOutcome.cancelled : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed;
  span?.end(outcome, reason: reason);
}
