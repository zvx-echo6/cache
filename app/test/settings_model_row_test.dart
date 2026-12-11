import 'package:cache/app_state.dart';
import 'package:cache/screens/settings/assistant_page.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

void main() {
  testWidgets('Ask settings: with the chosen model let go from memory, the model row names it, not "Choose a model"', (tester) async {
    final r = await SettingsRig.create(tester);
    r.app.resting = ModelEntry(path: '${r.modelsDir.path}/gemma-4-E2B-it-Q4_K_M.gguf', size: 16);
    await r.show(tester, AssistantPage(deps: r.deps));
    await tester.pump();
    expect(find.text('Choose a model'), findsNothing);
    expect(find.text(r.app.displayName(r.app.resting!)), findsOneWidget);
    expect(find.textContaining('Loads when you open Ask'), findsOneWidget);
    await r.dispose(tester);
  });
}
