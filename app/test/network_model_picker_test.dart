import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/models/network_models.dart';
import 'package:cache/models/network_protocol.dart';
import 'package:cache/screens/models_screen.dart';
import 'package:cache/screens/ask_screen.dart';
import 'package:cache/theme.dart';
import 'package:cache/video/token_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'support/act_core_stand_in.dart';

class _PickerClient extends NetworkClient {
  @override
  Future<List<String>> models(Uri base, String? key) async => [
    'capable',
    'text-only',
  ];
  @override
  Future<bool> checkTools(Uri base, String? key, String model) async =>
      model == 'capable';
}

void main() {
  testWidgets(
    'public HTTP shows an HTTPS instruction without sending the key',
    (tester) async {
      var clients = 0;
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: () {
          clients++;
          return _PickerClient();
        },
      );
      final app = AppState(network: network, memory: () async => null);
      addTearDown(app.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: ModelsScreen(app: app, memory: 8 << 30),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('add-network-model')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('network-address')),
        'http://api.openai.com',
      );
      await tester.enterText(
        find.byKey(const ValueKey('network-key')),
        'dummy-key',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('connect-network-model')),
      );
      await tester.tap(find.byKey(const ValueKey('connect-network-model')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Use HTTPS for public model servers'),
        findsOneWidget,
      );
      expect(clients, 0);
      expect(network.models, isEmpty);
    },
  );

  testWidgets(
    'a loaded local model can be chosen from a network model without reloading it',
    (tester) async {
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: _PickerClient.new,
      );
      final app = AppState(network: network, memory: () async => null);
      addTearDown(app.dispose);
      final local = ModelEntry(path: '/models/local.gguf', size: 1024);
      app.models = [local];
      app.active = local;
      await network.connect('host', '');
      await network.choose(network.models.first);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: ModelsScreen(app: app, memory: 8 << 30),
        ),
      );
      await tester.scrollUntilVisible(find.text('local'), 200);
      await tester.tap(find.text('local'));
      await tester.pumpAndSettle();
      expect(network.selected, null);
      expect(app.active, same(local));
      expect(app.loadError, null);
    },
  );
  testWidgets(
    'Ask opens Models in one tap and selecting a network model returns to Ask',
    (tester) async {
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: _PickerClient.new,
      );
      final app = AppState(network: network, memory: () async => null);
      final chat = ChatController(
        actCore: const ActCoreStandIn(),
        tools: const [],
      );
      addTearDown(app.dispose);
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: AskScreen(app: app, chat: chat),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('model-name')));
      await tester.pumpAndSettle();
      expect(find.byType(ModelsScreen), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('add-network-model')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('network-address')),
        'host:11434',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('connect-network-model')),
      );
      await tester.tap(find.byKey(const ValueKey('connect-network-model')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('capable'), -200);
      await tester.tap(find.text('capable'));
      await tester.pumpAndSettle();
      expect(find.byType(ModelsScreen), findsNothing);
      expect(network.selected?.id, 'capable');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('model-name')),
          matching: find.text('capable'),
        ),
        findsOneWidget,
      );
    },
  );
  testWidgets(
    'one inline form connects and supported models share the existing picker',
    (tester) async {
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: _PickerClient.new,
      );
      final app = AppState(network: network, memory: () async => null);
      addTearDown(app.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: ModelsScreen(app: app, memory: 8 << 30),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('add-network-model')));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(
        find.textContaining('questions and matching source snippets'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('network-address')),
        'localhost:11434',
      );
      await tester.enterText(
        find.byKey(const ValueKey('network-key')),
        'fake-key',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('network-key')))
            .obscureText,
        true,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('connect-network-model')),
      );
      await tester.tap(find.byKey(const ValueKey('connect-network-model')));
      await tester.pumpAndSettle();
      expect(
        network.models.map((m) => m.id),
        contains('capable'),
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((t) => t.data)
            .join(' | '),
      );
      await tester.scrollUntilVisible(find.text('capable'), -200);
      expect(find.text('capable'), findsOneWidget);
      expect(find.text('text-only'), findsOneWidget);
      final unsupported = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('text-only'),
          matching: find.byType(ListTile),
        ),
      );
      expect(unsupported.onTap, null);
      await tester.tap(find.text('capable'));
      await tester.pumpAndSettle();
      expect(network.selected?.id, 'capable');
      expect(app.networkBackend, isNotNull);
      expect(app.askAvailable, true);
    },
  );

  testWidgets(
    'failed connection keeps one form open with a safe retry message',
    (tester) async {
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: () => NetworkClient(
          client: () => MockClient(
            (_) async => http.Response('sensitive-provider-body', 401),
          ),
        ),
      );
      final app = AppState(network: network, memory: () async => null);
      addTearDown(app.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: ModelsScreen(app: app, memory: 8 << 30),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('add-network-model')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('network-address')),
        'host',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('connect-network-model')),
      );
      await tester.tap(find.byKey(const ValueKey('connect-network-model')));
      await tester.pumpAndSettle();
      expect(
        find.text('The model server refused the API key.'),
        findsOneWidget,
      );
      expect(find.textContaining('sensitive-provider-body'), findsNothing);
      expect(network.models, isEmpty);
    },
  );
}
