import 'dart:io';
import '../../../../packages/cache_search/lib/temporary_file.dart';

Future<void> main(List<String> args) async {
  final writer = TemporaryFile.acquireSync(File(args.single));
  writer.file.writeAsStringSync('interrupted output', flush: true);
  stdout.writeln('ready');
  await Future<void>.delayed(const Duration(hours: 1));
  writer.close();
}
