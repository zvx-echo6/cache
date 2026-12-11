import 'package:flutter/material.dart';

import '../app_state.dart';
import '../screens/settings/widgets.dart';
import 'add_pdf/add_pdf_pages.dart' show openWatchedFolders;
import 'add_pdf/watch_folders.dart' show watchFoldersShared;

/// Library settings (the gear in the Library's top bar): Dark pages for the PDF reader (it moved here from Appearance), the Watched
/// folders list and Hidden books. How Bookshelves look is chosen on Bookshelves itself.
class LibrarySettingsPage extends StatelessWidget {
  const LibrarySettingsPage({super.key, required this.changes, required this.hiddenBooks, required this.onOpenHidden, this.app});

  /// What the counts below follow (the Library's own changes).
  final Listenable changes;

  /// How many books are hidden from Bookshelves now.
  final int Function() hiddenBooks;

  /// Opens the Hidden books page.
  final VoidCallback onOpenHidden;

  /// Holds the Dark pages choice; the switch is left out where there is none.
  final AppState? app;

  @override
  Widget build(BuildContext context) {
    final watch = watchFoldersShared;
    return ListenableBuilder(
      listenable: Listenable.merge([changes, ?app, ?watch]),
      builder: (context, _) {
        final hidden = hiddenBooks();
        final folders = watch?.folders.length ?? 0;
        return SettingsPage(
          title: 'Library settings',
          children: [
            if (app case final a?)
              SettingsGroup(
                label: 'Reading',
                rows: [
                  SwitchRow(
                    key: const ValueKey('pdf-dark-pages'),
                    
                    title: 'Dark pages',
                    status: [Part(a.darkPdfPages ? 'On: in a dark theme, pages are light on dark. Pictures look wrong' : 'Off: pages look as printed, dimmed in a dark theme')],
                    value: a.darkPdfPages,
                    onChanged: a.setDarkPdfPages,
                  ),
                ],
              ),
            SettingsGroup(
              label: 'Your PDFs',
              rows: [
                if (watch != null)
                  SettingsRow(
                    key: const ValueKey('library-settings-watched'),
                    icon: Icons.folder_outlined,
                    title: 'Watched folders',
                    status: [Part(folders == 0 ? 'None yet' : folders == 1 ? '1 folder' : '$folders folders')],
                    onTap: () => openWatchedFolders(context),
                  ),
                SettingsRow(
                  key: const ValueKey('library-settings-hidden'),
                  icon: Icons.visibility_off_outlined,
                  title: 'Hidden books',
                  status: [Part(hidden == 0 ? 'None hidden' : '$hidden hidden from Bookshelves')],
                  onTap: onOpenHidden,
                ),
              ],
            ),
            const NoteText('New PDFs in a watched folder are added by themselves. How Bookshelves look is chosen on Bookshelves itself.'),
          ],
        );
      },
    );
  }
}
