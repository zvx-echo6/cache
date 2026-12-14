import 'dart:io';

import '../app_fs.dart';
import '../files.dart';

/// One unsent first-use question. Its private support file is outside conversation
/// history, content indexes, exports and the settings-sync allowlist.
class FirstQuestionDraft {
  FirstQuestionDraft(this._supportOverride);
  final Directory? _supportOverride;
  File? _file;

  Future<String?> read() async {
    final file = _file ??= File('${_supportOverride?.path ?? await appSupportPath()}/.ask-first-question');
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  void save(String text) {
    final file = _file;
    if (file == null) throw StateError('Private draft storage is unavailable');
    writeStringAtomicSync(file, text);
  }

  void clear(String expected) {
    final file = _file;
    if (file != null && file.existsSync() && file.readAsStringSync() == expected) file.deleteSync();
  }
}
