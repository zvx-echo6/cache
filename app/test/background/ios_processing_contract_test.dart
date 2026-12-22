import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Future<Directory> applePluginSource() async {
  final config = File('.dart_tool/package_config.json').absolute;
  final packages = (jsonDecode(await config.readAsString()) as Map)['packages'] as List;
  final plugin = packages.cast<Map>().singleWhere((entry) => entry['name'] == 'workmanager_apple');
  final root = plugin['rootUri'] as String;
  final package = config.uri.resolve(root.endsWith('/') ? root : '$root/');
  return Directory.fromUri(package.resolve('ios/workmanager_apple/Sources/workmanager_apple/'));
}

String between(String text, String first, String next) =>
    text.substring(text.indexOf(first), text.indexOf(next, text.indexOf(first) + first.length));

void main() {
  test('iOS processing completion uses the worker result and expiration', () async {
    final source = await applePluginSource();
    final plugin = await File('${source.path}/WorkmanagerPlugin.swift').readAsString();
    final operation = await File('${source.path}/BackgroundTaskOperation.swift').readAsString();
    final handler = between(plugin, 'private static func handleBGProcessingTask(', '/// Handles execution of a periodic');
    expect(handler, contains('let outcome = operation.outcome'));
    expect(handler, contains('task.setTaskCompleted(success: outcome.isSuccessful)'));
    expect(handler, contains('task.expirationHandler = { operation.cancel() }'));
    expect(operation, contains('outcome.record(success: result == .newData)'));
    expect(operation, contains('outcome.cancel()'));
    expect(operation, contains('return succeeded && !cancelled'));
  });

  test('iOS processing submission errors reach the Dart scheduler', () async {
    final source = await applePluginSource();
    final plugin = await File('${source.path}/WorkmanagerPlugin.swift').readAsString();
    final register = between(plugin, 'func registerProcessingTask(', 'func registerHealthResearchTask(');
    final submit = between(plugin, 'private static func scheduleBackgroundProcessingTask(', '/// Handles execution of a health research');
    final completion = between(plugin, 'private func executeIfSupportedVoid(', 'static func createBackgroundOperation(');
    expect(register, contains('try WorkmanagerPlugin.scheduleBackgroundProcessingTask('));
    expect(submit, contains(') throws {'));
    expect(submit, contains('try BGTaskScheduler.shared.submit(request)'));
    expect(submit, contains('throw error'));
    expect(completion, contains('try action()'));
    expect(completion, contains('completion(.failure(error))'));
  });
}
