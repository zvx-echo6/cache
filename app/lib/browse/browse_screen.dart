import '../app_state.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_search/cache_search.dart' show ZimSubIndex;
import 'package:flutter/material.dart';

import '../desktop/desktop.dart' show isLinuxDesktop;
import '../pdf/index/pdf_index_app.dart';
import '../pdf/index/pdf_index_state.dart' show PdfPart, PdfPartPhase, PdfPause;
import '../pdf/index/pdf_index_ui.dart';
import '../search/core_index_calls.dart' show coreIndexShared;
import '../search/epub_index_row.dart';
import '../search/index_overview.dart';
import '../search/index_scheduler.dart' show IndexState, indexSchedulerShared, indexProgressShared;
import '../search/index_status.dart';
import '../pdf/open_pdf.dart';
import '../pdf/pdf_address.dart';
import '../layout/adaptive.dart';
import '../platform.dart' as plat;

import '../guide/guide_book.dart';
import '../groups/group_sync_status_lines.dart';
import '../sharing/groups_models.dart';
import '../library/add_pdf/add_pdf_pages.dart' show addPdfLibraryDeps;
import '../library/cds_shelf_source.dart';
import '../library/library_pages.dart';
import '../library/library_panes.dart';
import '../library/library_prefs.dart';
import '../library/own_book_files.dart';
import '../library/shelf_server.dart';
import '../library/shelf_source.dart';
import '../regions/regions_state.dart';
import '../settings/hub.dart';
import '../sharing/sharing_state.dart';
import '../guide/guide_reader.dart';
import '../layout/layout_state.dart';
import '../layout/modules_screen.dart' as modules show addToHome;
import '../screens/hold.dart';
import '../sources/libraries_state.dart';
import '../sources/sources_state.dart';
import '../theme.dart';
import '../video/format.dart';
import 'catalogue_screen.dart' show AddToLibraryScreen, YourOwnGroup;
import 'browse_state.dart';
import '../discover/discover_state.dart';
import '../discover/ui/discover_screen.dart';
import 'free_space.dart' show freeBytesOnDisk;
import 'zim_dl.dart';
import '../downloads/download_row.dart';
import 'library_actions.dart';
import 'letter_icon.dart';
import '../linked_folders/linked_folder_management.dart';
import 'reader_screen.dart';
import 'library_passage_screen.dart';
import 'web/build_common.dart' show buildBadge, builtLibraryLine;
import 'web/build_library_page.dart' show BuiltLibraryPage;
import 'web/build_page.dart' show BuildPage;
import 'web/device_api.dart' show DeviceJob;
import 'web/local_files.dart' show LocalFile;
import 'web/device_flows.dart';
import 'web/device_library.dart' show kUploadedAgain;
import 'web/library_icons.dart' show pickBrowserLibraryIcon;
import 'web/device_widgets.dart';
import 'zim_urls.dart';

export 'letter_icon.dart' show LetterIcon;

/// The Library module (1.1, UX-library-11b): four rows, ZIM Collections, Bookshelves, Catalog and Cache Documentation, with the
/// search progress above them and "Add to Library", the one way to add anything. ZIM Collections is the list people know (each ZIM
/// with its icon, name, a short description and its size, and a badge only for an exception; tap opens it, press and hold opens
/// its menu). In a browser (Cache for Linux) it is the same Library over Cache Server's data: Bookshelves are the server's (its
/// Bookshelves log, read and written through the server), and what only a browser has (uploads, downloads the server runs, libraries
/// built from PDFs) sits with the rows.
class BrowseScreen extends StatefulWidget {
  const BrowseScreen({
    super.key,
    required this.browse,
    required this.active,
    this.layout,
    this.app,
    this.regions,
    this.sharing,
    this.shelves,
    this.files,
    this.originals,
    this.looks,
    this.shelfServer,
    this.structured,
  });

  /// The Library as the app shows it, from every way in (its tab and Settings > Storage > Library): the regions and Sharing come
  /// from the [hub], so Catalog shows the same places, routing and sync lines wherever it is opened from.
  BrowseScreen.inHub({super.key, required this.browse, required this.active, this.layout, this.app, required SettingsHub hub})
    : regions = hub.regions,
      sharing = hub.sharing,
      shelves = null,
      files = null,
      originals = null,
      looks = null,
      shelfServer = null,
      structured = null;

  final BrowseState browse;

  /// The app's state, for Library settings (Dark pages).
  final AppState? app;

  /// A browser: Cache Server's Bookshelves (the browser's own [HttpShelfServer] when null); a test gives its own.
  final ShelfServer? shelfServer;

  /// Whether this is the 1.1 Library with its four rows (null: it is, except for the old browser list in tests with a device; a
  /// browser always has it).
  final bool? structured;

  /// The regions, for Catalog's places and routing; null leaves them out.
  final RegionsState? regions;

  /// Sharing, for Catalog's sync lines; null leaves them out.
  final SharingState? sharing;

  /// What Bookshelves shows (the Cache Decimal System over the libraries when null).
  final ShelfSource? shelves;

  /// This device's copies of the books (none on a phone yet when null: [BookFilesUnavailable]).
  final BookFiles? files;

  /// The book page's "Open original", where there is one.
  final OriginalFileProvider? originals;

  /// The Bookshelves look kept on this device.
  final ShelfLookPrefs? looks;

  /// Where "Add to Home" puts its shortcut (offered only when this is given).
  final LayoutState? layout;

  /// True while the Library is the screen showing.
  final bool active;

  @override
  State<BrowseScreen> createState() => _BrowseScreenState();
}

class _BrowseScreenState extends State<BrowseScreen> {
  bool _checked = false;

  BrowseState get b => widget.browse;
  SourcesState get sources => b.sources;
  LibrariesState? get libs => b.libraries;

  /// The 1.1 Library (a phone, a tablet, a computer's app, and a browser).
  bool get _structured => widget.structured ?? (b.device == null || plat.isWeb);

  CdsShelfSource? _ownShelves;
  late final ShelfSource _shelves = widget.shelves ??
      (_ownShelves = CdsShelfSource(libs, pollEvery: const Duration(seconds: 10), server: b.device == null ? null : (widget.shelfServer ?? (plat.isWeb ? HttpShelfServer() : null))));
  // Own-book deletion belongs to this device or the browser's host. The source
  // checks host capability and sends only the book identity for a remote delete.
  late final BookFiles _files = widget.files ?? _ownFiles();

  BookFiles _ownFiles() {
    final s = _shelves;
    return s is CdsShelfSource && (s.isServerBacked || (b.device == null && !plat.isWeb))
        ? OwnBookFiles(s, sharing: widget.sharing) : BookFilesUnavailable();
  }
  late final ShelfLookPrefs _looks = widget.looks ?? ShelfLookPrefs();

  /// The Library's root page's context in the panes (citations open from it).
  BuildContext? _root;

  late final LibraryDeps _deps = LibraryDeps(
    app: widget.app,
    browse: b,
    shelves: _shelves,
    files: _files,
    looks: _looks,
    originals: widget.originals,
    regions: widget.regions,
    sharing: widget.sharing,
    zims: _zimsPage,
    addToLibrary: _addFrom,
    openGuide: _openGuideFrom,
    openOwnLibrary: (ctx, l) => LibraryNav.of(ctx).open(
      ctx,
      LibraryPageSpec('library:${l.folderName}', (_) => LibraryItemScreen(libraries: libs!, item: l, menu: (c) => showLibraryMenu(c, _libraryActions(l))), leaf: true),
    ),
    holdsBooks: (l) => switch (_shelves) {
      final CdsShelfSource c => c.holdsBooks(l),
      _ => false,
    },
    booksIn: (l) => switch (_shelves) {
      final CdsShelfSource c => c.booksIn(l),
      _ => 0,
    },
    documentsIn: (l) => switch (_shelves) {
      final CdsShelfSource c => c.documentsIn(l),
      _ => const [],
    },
    rootTop: (ctx) => [
      if (libs?.task case final t?) _taskRow(ctx.t, t),
      // a browser: what the device is doing for this tab (uploads, downloads, a library being built)
      if (b.device case final dv?) DeviceLibraryTop(device: dv, onAddPackage: _addPackage, onOpenBuilt: (id) => _openBuiltFrom(ctx, id), whileClosed: !isLinuxDesktop(ctx)),
    ],
    rootBottom: (ctx) => _builtRows(ctx.t, from: ctx, heading: true),
    // The desktop draws "While this tab was closed" last, under the list, so a card that turns up never moves the rows above it.
    rootEnd: (ctx) => [if (isLinuxDesktop(ctx) && b.device != null) DeviceWhileClosedBelow(device: b.device!)],
  );

  @override
  void initState() {
    super.initState();
    // Add PDF's result actions (Move, Undo, Place, Open book) work on this Library's pages and Bookshelves
    addPdfLibraryDeps = _deps;
    b.addListener(_onBrowse);
    _maybeCheck();
  }

  @override
  void didUpdateWidget(BrowseScreen old) {
    super.didUpdateWidget(old);
    _maybeCheck();
    _onBrowse();
  }

  @override
  void dispose() {
    if (identical(addPdfLibraryDeps, _deps)) addPdfLibraryDeps = null;
    b.removeListener(_onBrowse);
    _ownShelves?.dispose();
    super.dispose();
  }

  /// Looks for updates once, the first time the tab is shown and there are ZIMs to check. After the frame: this runs while the tab
  /// builds, and the check tells the state's listeners at once (others may be on screen, Add to Library beside the list).
  void _maybeCheck() {
    if (!widget.active || _checked || sources.zims.isEmpty) return;
    _checked = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) b.checkUpdates();
    });
  }

  /// A citation asked for an article.
  void _onBrowse() {
    final a = b.requestedAddress;
    if (a == null || !widget.active) return;
    final quote = b.requestedQuote;
    b.requestedAddress = null;
    b.requestedQuote = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => _openAddress(a, quote: quote));
  }

  void _say(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  void _openAddress(String address, {String? quote}) {
    if (address.startsWith('lib:')) {
      final root = _root;
      if (_structured && root != null && root.mounted) {
        LibraryNav.of(root).open(root, LibraryPageSpec('library-passage:$address', (_) => LibraryPassageScreen(sources: sources, address: address), leaf: true));
        return;
      }
      openDetail(
        _pane ?? context,
        key: 'library-passage:$address',
        builder: (_) => LibraryPassageScreen(sources: sources, address: address),
      );
      return;
    }
    final id = zimIdOfAddress(address);
    final z = id == null ? null : sources.zimById(id);
    if (z == null) {
      _say('That source is not on this device any more.');
      return;
    }
    // A PDF entry takes the whole window, not the pane beside the list.
    if (isPdfAddress(address)) {
      openZimPdf(context, sources, address, quote: quote);
      return;
    }
    // An EPUB chapter opens at the cited block, with the quote's first words marked.
    final root = _root;
    _openZim(z, address: address, quote: quote, from: _structured && root != null && root.mounted ? root : null);
  }

  /// The list's context inside the two panes (a tablet opens items beside the list).
  BuildContext? _pane;

  /// Opens a ZIM in the reader: from ZIM Collections (or the Library's root, for a citation) in the 1.1 Library, [from] being that
  /// page's context; in a browser beside the one list.
  void _openZim(ZimFile z, {String? address, String? quote, BuildContext? from}) {
    Widget reader(BuildContext _) => ZimReaderScreen(
      sources: sources,
      zim: z,
      address: address,
      quote: quote,
      layout: widget.layout,
      itemMenu: (ctx, addPage) => showLibraryMenu(ctx, _zimActions(z, addToHome: addPage)),
    );
    if (from != null) {
      LibraryNav.of(from).open(from, LibraryPageSpec('zim:${z.path}', reader, leaf: true));
      return;
    }
    // A browser on a desktop window opens a ZIM in the full window: the list slides away (rail stays), its Show button brings it back.
    if (plat.isWeb && _pane != null && isDesktop(context)) _pane!.findAncestorStateOfType<TwoPaneState>()?.setListHidden(true);
    openDetail(_pane ?? context, key: 'zim:${z.path}', builder: reader);
  }

  /// The guide that ships in the app opens as a book: its chapters, links and search, with the library's usual menu.
  Future<void> _openGuideBook(LibraryItem l) async {
    final book = await GuideBook.load();
    if (!mounted) return;
    await Navigator.of(context).push(guideContentsRoute(book, menu: (ctx) async => showLibraryMenu(ctx, _libraryActions(l))));
  }

  /// Cache Documentation's "The Cache guide": the book, from [from] (in its pane on a tablet), with the guide's menu when it is
  /// installed.
  Future<void> _openGuideFrom(BuildContext from) async {
    final book = await GuideBook.load();
    if (!from.mounted) return;
    final l = libs?.libraries.where((x) => libs!.isGuide(x)).firstOrNull;
    await Navigator.of(from).push(guideContentsRoute(book, menu: l == null ? null : (ctx) async => showLibraryMenu(ctx, _libraryActions(l))));
  }

  void _openLibrary(LibraryItem l) {
    openDetail(_pane ?? context, key: 'library:${l.folderName}', builder: (_) => LibraryItemScreen(libraries: libs!, item: l, menu: (ctx) => showLibraryMenu(ctx, _libraryActions(l))));
  }

  int? get _free => b.device != null ? b.device!.spaceForDialog.free : freeBytesOnDisk(sources.zimsDir?.path ?? '.');

  Future<void> _changeHostIcon(String kind, String name) async {
    final host = b.device;
    if (host == null) return;
    try {
      final bytes = await pickBrowserLibraryIcon();
      if (bytes == null) return;
      await host.icons.save(kind, name, bytes);
    } on FormatException catch (e) {
      if (mounted) _say(e.message);
    } catch (_) {
      if (mounted) _say('The icon could not be saved. Try again.');
    }
  }

  LibraryActions _zimActions(ZimFile z, {VoidCallback? addToHome, bool parts = true}) {
    final id = sources.idOf(z);
    final layout = widget.layout;
    return LibraryActions(
      title: sources.titleOf(z),
      bytes: z.size,
      free: _free,
      checkUpdate: sources.originOf(z) == null
          ? null
          : () async {
              // The messenger is taken now: the words must reach the person even if this screen has moved on while the check ran.
              final messenger = ScaffoldMessenger.maybeOf(context);
              void say(String text) => messenger
                ?..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(content: Text(text)));
              say('Checking ${sources.titleOf(z)} for updates…');
              try {
                await b.checkUpdates();
              } catch (_) {
                say('The library could not be read.');
                return;
              }
              final u = b.updates[z.path];
              say(b.updateError ?? (u == null ? '${sources.titleOf(z)} is up to date' : 'Update ready: ${u.release}, ${formatBytes(u.size)}'));
            },
      // The host's installed-item API writes the same sidecar under its item lock.
      changeIcon: b.device != null ? () => _changeHostIcon('zim', z.fileName) : () async {
        final dest = File('${z.path}.icon.png');
        if (await pickIconInto(dest)) {
          await FileImage(dest).evict();
          if (mounted) setState(() {});
        } else if (mounted) {
          _say('Choose a picture (PNG, JPEG, WebP or GIF).');
        }
      },
      getIcon: () async {
        _say('Getting icon…');
        final got = await b.getIconFromSource(z);
        if (b.device == null) {
          await FileImage(File('${z.path}.icon.png')).evict();
          await FileImage(File('${z.path}.illustration.png')).evict();
        }
        if (!mounted) return;
        setState(() {});
        _say(got ? 'Icon updated' : 'No icon found at the source');
      },
      addToHome: addToHome ??
          (layout == null || id == null
              ? null
              : () async {
                  final address = await sources.zimMainPage(id);
                  if (mounted) modules.addToHome(context, layout, Shortcut.page(address: address, title: sources.titleOf(z), library: 'Library'));
                }),
      delete: () => sources.remove(z),
      again: b.device?.wasUploaded(z.fileName) == true ? kUploadedAgain : null,
      // The PDFs part: make the ZIM's PDFs searchable on this device (nothing shows while the core cannot, or it has none); its
      // EPUBs beside it (the scheduler's core work).
      // The 1.1 Library: Pause, Resume and fixes are in Catalog only (the row's search line opens it), never twice.
      parts: !parts || (pdfIndexShared == null && coreIndexShared == null)
          ? null
          : (_) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (pdfIndexShared != null)
                  PdfIndexPartRow(
                    state: pdfIndexShared!,
                    zim: pdfZimRef(sources, z),
                    changes: indexSchedulerShared,
                    schedulerLine: (part) => _schedulerPdfLine(z, part),
                  ),
                // the EPUBs and the caption files, as the scheduler says them (only what it runs says "Making")
                ListenableBuilder(
                  listenable: Listenable.merge([sources, ?coreIndexShared?.progress, ?indexSchedulerShared]),
                  builder: (context, _) {
                    final st = sources.statusAt(z.path);
                    final s = indexSchedulerShared;
                    Widget sub(String kind, ZimSubIndex? e) {
                      final id = e?.sourceId ?? sources.idOf(z);
                      final key = '$kind/$id';
                      return EpubIndexRow(
                        kind: kind,
                        epub: e,
                        progress: id == null ? null : coreIndexShared?.progress.value[key],
                        item: id == null ? null : s?.statusOf(key),
                        battery: s?.reading,
                      );
                    }

                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [sub('zim-epub', st?.epubIndex), sub('zim-captions', st?.captionsIndex)],
                    );
                  },
                ),
              ],
            ),
    );
  }

  /// What a ZIM's row says of its search index work, from the index scheduler (the one source: only what it runs says
  /// "Making", with progress; queued work says "Waiting to make ..."; held work says why and what makes it go on); then what
  /// only the PDF state knows (the person's pause, no room, a failure).
  String? _indexNote(ZimFile z) {
    final part = pdfIndexShared?.partOf(pdfZimRef(sources, z));
    final s = indexSchedulerShared;
    if (s == null) return pdfRowNote(part);
    final id = sources.idOf(z);
    final words = id == null ? null : indexRowWords(s, zimIndexKeys(id));
    if (words != null) return words;
    return switch (part?.phase) {
      PdfPartPhase.paused when part!.pause == PdfPause.person => pdfPartLine(part),
      PdfPartPhase.needsSpace || PdfPartPhase.failed => pdfRowNote(part),
      _ => null,
    };
  }

  /// The PDFs line in a ZIM's menu as the scheduler says it, when it has the ZIM's PDFs and they are not done, out of room,
  /// failed or paused by the person (the PDF state's own line says those).
  String? _schedulerPdfLine(ZimFile z, PdfPart part) {
    final s = indexSchedulerShared;
    final id = sources.idOf(z);
    if (s == null || id == null) return null;
    if (part.phase == PdfPartPhase.done || part.phase == PdfPartPhase.needsSpace || part.phase == PdfPartPhase.failed) return null;
    if (part.phase == PdfPartPhase.paused && part.pause == PdfPause.person) return null;
    final item = s.statusOf('zim-pdf/$id');
    if (item == null || item.state == IndexState.done) return null;
    return indexItemWords(item, battery: s.reading);
  }

  LibraryActions _libraryActions(LibraryItem l) => LibraryActions(
    title: libs!.titleOf(l),
    bytes: l.size,
    free: _free,
    changeIcon: b.device != null ? () => _changeHostIcon('library', l.folderName) : () async {
      final dest = File('${l.path}${Platform.pathSeparator}icon.png');
      if (await pickIconInto(dest)) {
        await FileImage(dest).evict();
        if (mounted) setState(() {});
      } else if (mounted) {
        _say('Choose a picture (PNG, JPEG, WebP or GIF).');
      }
    },
    // The guide that ships in the app is always there.
    delete: libs!.isGuide(l) ? null : () => libs!.remove(l),
    linkedFolders: b.device?.build?.linkedFolders == null || libs!.isGuide(l) ? null : () async {
      final controller = b.device!.build!.linkedFolders!;
      openDetail(_pane ?? context, key: 'linked-folders:${l.folderName}', builder: (_) => LinkedFolderManagementPage(controller: controller, libraryId: l.folderName, build: b.device!.build));
    },
  );

  /// A library package the device downloaded is added by the app, with the usual prompts.
  Future<void> _addPackage(DeviceJob job) async {
    final libraries = libs;
    final device = b.device;
    if (libraries == null || device == null) return;
    await addPackageOnDevice(context, libraries, job.name);
    // It no longer waits, whether it was added or not (a package that failed is deleted, as on a phone).
    await device.packageHandled(job);
  }

  /// Add to Library: in the detail pane on a desktop window (where it is the page Library opens on), else a page of its own.
  void _add() {
    final pane = _pane;
    if (pane != null && pane.mounted && isDesktop(context)) {
      openDetail(pane, key: _kAddKey, builder: (_) => _addPage());
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _addPage()));
  }

  static const _kAddKey = 'add-to-library';

  /// What Add to Library opens: Discover's Resources (libraries, maps and collections, the one place to get things), keeping the
  /// name Add to Library; the catalogue's own page where the app has no Discover (tests).
  Widget _addPage() {
    final d = DiscoverState.shared;
    return d == null ? AddToLibraryScreen(browse: b) : DiscoverScreen(discover: d, face: DiscoverFace.resources, yourOwn: YourOwnGroup.forBrowse(b));
  }

  /// The 1.1 Library's Add to Library: in the detail on a desktop window, else a page of its own.
  void _addFrom(BuildContext from) {
    if (isDesktop(from) && !LibraryNav.of(from).compact) {
      LibraryNav.of(from).goTo(from, [LibraryPageSpec(_kAddKey, (_) => _addPage(), leaf: true)]);
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _addPage()));
  }

  /// A library built from PDFs (a browser): its own page beside the list, or a page of its own.
  void _openBuilt(String id) {
    final bc = b.device?.build;
    if (bc == null) return;
    openDetail(_pane ?? context, key: 'built:$id', builder: (_) => BuiltLibraryPage(build: bc, libraryId: id));
  }

  /// A library built from PDFs (a browser), opened in the panes from the Library's own pages.
  void _openBuiltFrom(BuildContext from, String id) {
    final bc = b.device?.build;
    if (bc == null) return;
    LibraryNav.of(from).open(from, LibraryPageSpec('built:$id', (_) => BuiltLibraryPage(build: bc, libraryId: id), leaf: true));
  }

  /// PDFs (or a folder of them) dropped anywhere on the Library: the build page holds them until the person says where they go.
  void _dropPdfs(List<LocalFile> files) {
    final bc = b.device?.build;
    if (bc == null) return;
    final sink = bc.sink;
    if (sink != null) {
      sink(files);
      return;
    }
    openDetail(_pane ?? context, key: 'build', builder: (_) => BuildPage(build: bc, initialFiles: files));
  }

  @override
  Widget build(BuildContext context) {
    if (_structured) {
      final panes = LibraryPanes(
        // A desktop window opens on Add to Library while nothing is chosen (only while the tab shows: it reads the catalogue).
        desktopInitial: widget.active ? (_) => _addPage() : null,
        root: (c) {
          _root = c;
          return LibraryRootPage(deps: _deps);
        },
      );
      final dv = b.device;
      // In a browser a file dropped anywhere on the Library is added from this computer; PDFs build a library.
      return dv == null
          ? panes
          : DropOverlay(
              onFile: (f) => addFromComputer(context, device: dv, libraries: libs, dropped: f),
              onPdfs: dv.build == null ? null : _dropPdfs,
              // The Library stays built under the other modules: only its own tab takes a drop.
              enabled: widget.active,
              child: panes,
            );
    }
    final pane = TwoPane(
      id: 'library',
      listName: 'Library',
      // A desktop window opens on Add to Library while nothing is chosen (only while the tab shows: it reads the catalogue).
      desktopInitial: widget.active ? (_) => _addPage() : null,
      list: Builder(
        builder: (c) {
          _pane = c;
          return _list(c);
        },
      ),
    );
    final device = b.device;
    // In a browser a file dropped anywhere on the Library is added from this computer; PDFs build a library.
    return device == null
        ? pane
        : DropOverlay(
            onFile: (f) => addFromComputer(context, device: device, libraries: libs, dropped: f),
            onPdfs: device.build == null ? null : _dropPdfs,
            enabled: widget.active,
            child: pane,
          );
  }

  Widget _list(BuildContext context) {
    final k = context.t;
    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(title: const Text('Library'), actions: [?paneHideButton(context)]),
      bottomNavigationBar: b.device == null ? null : DeviceStorageFooter(device: b.device!),
      body: ListenableBuilder(
        listenable: Listenable.merge([b, sources, ?libs, ?pdfIndexShared, ?indexSchedulerShared, ?coreIndexShared?.progress]),
        builder: (context, _) {
          _maybeCheck();
          final transfers = b.transfers.values.toList();
          final task = libs?.task;
          final items = sources.zims.length + (libs?.libraries.length ?? 0) + (b.device?.build?.libraries.length ?? 0);
          final empty = items == 0 && transfers.isEmpty && task == null && (b.device == null || (b.device!.jobs.isEmpty && b.device!.upload == null));
          final addBeside = paneShowsDesktopInitial(context) || isPaneSelected(context, _kAddKey);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
            children: [
              if (empty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
                  child: Text(
                    sources.unavailable ??
                        (b.device == null
                            ? 'Nothing in your library yet. Add Wikipedia, medical guides, survival manuals or your own library, and read them with no signal.'
                            : 'Nothing in your library yet. Add Wikipedia, medical guides, survival manuals or your own library. They are kept on this device and work with no internet.'),
                    key: const ValueKey('library-empty'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: k.secondary),
                  ),
                )
              // The compact browser list shows a header only for host activity; icon actions remain available in the hold menu.
              else if (b.device == null || b.device!.activityHint != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Text(
                    b.device?.activityHint ?? 'Icons come from each source; change one from the hold menu.',
                    style: TextStyle(fontSize: 12, color: k.secondary),
                  ),
                ),
              // one line while search indexes are being made: what runs and why anything waits; tap for the queue
              if (indexProgressShared case final s?) IndexOverviewLine(scheduler: s),
              if (b.device != null) DeviceLibraryTop(device: b.device!, onAddPackage: _addPackage, onOpenBuilt: _openBuilt),
              for (final t in transfers) _transferRow(k, t),
              if (task != null) _taskRow(k, task),
              for (final z in sources.zims) _zimRow(k, z),
              for (final l in libs?.libraries ?? const <LibraryItem>[])
                if (b.device?.build?.library(l.folderName) == null) _libraryRow(k, l),
              ..._builtRows(k),
              if (b.updateError != null && items > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Text("Couldn't check for updates: ${b.updateError}", style: TextStyle(fontSize: 12, color: k.warning)),
                ),
              // Not while Add to Library is the page beside the list (a desktop window): never two ways to one place.
              if (!addBeside) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const ValueKey('add-to-library'),
                    onPressed: _add,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Add to Library'),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  /// ZIM Collections (the 1.1 Library): the ZIMs as people know them, each opening in the reader, with its search line read-only
  /// (tapping it opens that entry in Catalog, where Pause and Resume are).
  Widget _zimsPage(BuildContext context) {
    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: libraryAppBar(context, title: 'ZIM Collections'),
      bottomNavigationBar: b.device == null ? null : DeviceStorageFooter(device: b.device!),
      body: ListenableBuilder(
        listenable: Listenable.merge([b, sources, ?pdfIndexShared, ?indexSchedulerShared, ?coreIndexShared?.progress]),
        builder: (context, _) {
          final k = context.t;
          _maybeCheck();
          final transfers = b.transfers.values.toList();
          final nav = LibraryNav.of(context);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
            children: [
              if (!nav.compact) const LibraryCrumbs(crumbs: [Crumb('Library', []), Crumb('ZIM Collections')]),
              if (sources.zims.isEmpty && transfers.isEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 8, 6, 12),
                  child: Text(
                    sources.unavailable ?? 'No ZIM Collections yet. Add Wikipedia, medical guides or survival manuals.',
                    key: const ValueKey('zims-empty'),
                    style: TextStyle(fontSize: 14, color: k.secondary),
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const ValueKey('zims-add'),
                    onPressed: () => _addFrom(context),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Add to Library'),
                  ),
                ),
              ] else
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                  child: Text("Each opens in the reader. Icons come from each source; change one from the hold menu.", style: TextStyle(fontSize: 13, color: k.secondary)),
                ),
              for (final t in transfers) _transferRow(k, t),
              for (final z in sources.zims) _zimRow(k, z, from: context),
              if (b.updateError != null && sources.zims.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Text("Couldn't check for updates: ${b.updateError}", style: TextStyle(fontSize: 12, color: k.warning)),
                ),
            ],
          );
        },
      ),
    );
  }

  /// The Catalog entry a ZIM's search line is about: the work the scheduler has on it now, else its PDFs.
  String _catalogKeyOf(ZimFile z) {
    final id = sources.idOf(z) ?? z.path;
    final s = indexSchedulerShared;
    for (final key in zimIndexKeys(id)) {
      final item = s?.statusOf(key);
      if (item != null && item.state != IndexState.done) return key;
    }
    return 'zim-pdf/$id';
  }

  Widget _zimRow(CacheTokens k, ZimFile z, {BuildContext? from}) {
    final phase = sources.phaseOf(z);
    final update = b.updates[z.path];
    final o = sources.originOf(z);
    final Widget? badge = switch (phase) {
      ZimPhase.indexing => RowBadge(sources.indexFraction(z) == null ? 'Indexing' : 'Indexing ${(sources.indexFraction(z)! * 100).toStringAsFixed(0)}%', color: k.secondary),
      ZimPhase.failed => RowBadge("Can't be read", color: k.warning),
      ZimPhase.waiting when sources.coreReady => RowBadge('Waiting to index', color: k.secondary),
      _ when update != null && !b.transfers.containsKey(update.id) =>
        RowBadge('Update ready', color: k.accent, onTap: () => downloadZim(context, b, update, replaces: z)),
      _ => null,
    };
    final canOpen = sources.idOf(z) != null && phase != ZimPhase.failed;
    final note = _indexNote(z);
    final f = from;
    return LibraryRow(
      key: ValueKey('zim-${z.fileName}'),
      icon: b.device == null ? sources.iconOf(z) : null,
      iconBytes: b.device?.icons.bytesFor('zim', z.fileName,
        illustration: sources.coreReady && sources.idOf(z) != null ? () => sources.illustrationBytes(z) : null),
      tintIcon: true,
      title: sources.titleOf(z),
      detail: [
        if (o != null && o.summary.isNotEmpty) o.summary,
        formatBytes(z.size),
        if (f == null) ?note,
      ].join(' · '),
      badge: badge,
      // the search line, read-only: it opens that entry in Catalog
      below: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (f != null && note != null)
            InkWell(
              key: ValueKey('zim-index-line-${z.fileName}'),
              onTap: () => LibraryNav.of(f).goTo(f, [catalogSpec(_deps, focus: _catalogKeyOf(z))]),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(note, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: k.accent)),
              ),
            ),
          if (widget.sharing case final sharing?)
            GroupSyncStatusLine(
              sharing: sharing,
              kind: GroupSyncKind.library,
              folder: 'library',
              name: z.fileName,
              higherPriorityStatus: b.transfers.values.any((transfer) => transfer.replaces?.path == z.path),
            ),
        ],
      ),
      selected: f != null && LibraryNav.of(f).isOpen('zim:${z.path}'),
      onTap: canOpen ? () => _openZim(z, from: f) : null,
      onHold: () => showLibraryMenu(f ?? context, _zimActions(z, parts: f == null)),
    );
  }

  /// The libraries built from PDFs on the device (a browser): their own rows, with a badge while they are being built. [from]: the
  /// rows of the Library's own page (they open in its panes), with [heading] over them.
  List<Widget> _builtRows(CacheTokens k, {BuildContext? from, bool heading = false}) {
    final bc = b.device?.build;
    if (bc == null || (heading && bc.libraries.isEmpty)) return const [];
    return [
      if (heading)
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
          child: Text('Libraries built from your PDFs', style: TextStyle(fontSize: 13, color: k.secondary)),
        ),
      for (final l in bc.libraries)
        LibraryRow(
          key: ValueKey('built-${l.id}'),
          iconBytes: b.device?.icons.bytesFor('library', l.id),
          title: l.title,
          detail: builtLibraryLine(l, bc.freesOf(l.id)),
          badge: switch (buildBadge(bc, l)) {
            final String t => RowBadge(t, color: t.endsWith('failed') || t == 'Paused' ? k.warning : k.secondary),
            _ => null,
          },
          selected: from != null ? LibraryNav.of(from).isOpen('built:${l.id}') : isPaneSelected(context, 'built:${l.id}'),
          onTap: () => from != null ? _openBuiltFrom(from, l.id) : _openBuilt(l.id),
          onHold: b.device?.icons.contains('library', l.id) == true
              ? () => showLibraryMenu(from ?? context, LibraryActions(
                  title: l.title, bytes: bc.freesOf(l.id) ?? 0,
                  changeIcon: () => _changeHostIcon('library', l.id)))
              : null,
        ),
    ];
  }

  Widget _libraryRow(CacheTokens k, LibraryItem l) {
    final s = libs!;
    final phase = s.phaseOf(l);
    final icon = b.device != null ? null : File('${l.path}${Platform.pathSeparator}icon.png');
    final Widget? badge = switch (phase) {
      LibraryPhase.indexing => RowBadge(s.indexFraction(l) == null ? 'Building index' : 'Building index ${(s.indexFraction(l)! * 100).toStringAsFixed(0)}%', color: k.secondary),
      LibraryPhase.failed => RowBadge("Can't be opened", color: k.warning),
      LibraryPhase.opening => RowBadge('Getting ready', color: k.secondary),
      _ => null,
    };
    final n = s.docsOf(l);
    return LibraryRow(
      key: ValueKey('library-${l.folderName}'),
      icon: icon != null && icon.existsSync() ? icon : null,
      iconBytes: b.device?.icons.bytesFor('library', l.folderName),
      title: s.titleOf(l),
      // The guide ships inside the app; every other library is one the person added.
      detail: [s.isGuide(l) ? 'Built in' : 'Your own', if (n > 0) '$n ${n == 1 ? 'entry' : 'entries'}', formatBytes(l.size)].join(' · '),
      badge: badge,
      below: widget.sharing == null ? null : GroupSyncStatusLine(
        sharing: widget.sharing!, kind: GroupSyncKind.library, folder: 'libraries', name: l.folderName,
      ),
      onTap: () => s.isGuide(l) ? _openGuideBook(l) : _openLibrary(l),
      onHold: () => showLibraryMenu(context, _libraryActions(l)),
    );
  }

  Widget _transferRow(CacheTokens k, ZimTransfer t) {
    final e = t.entry;
    return DownloadRow(
      key: ValueKey('transfer-${e.id}'),
      keyBase: 'transfer-${e.id}',
      title: t.replaces == null ? e.title : 'Updating ${e.title}',
      state: zimDl(t),
      actions: zimActions(context, b, e),
    );
  }

  Widget _taskRow(CacheTokens k, AddTask t) {
    final s = libs!;
    return DownloadRow(
      key: const ValueKey('add-task'),
      keyBase: 'add-task',
      title: 'Adding ${t.name}',
      state: addDl(t),
      actions: addActions(s, t),
    );
  }
}

/// One row of the Library: the icon (the source's own, or a letter), the name on one line, the description and size on one line,
/// and a badge for an exception. The size always stays visible; a long name ends in an ellipsis.
class LibraryRow extends StatelessWidget {
  const LibraryRow({super.key, required this.title, required this.detail, this.icon, this.iconBytes, this.badge, this.onTap, this.onHold, this.selected = false, this.below, this.tintIcon = false});

  final String title;
  final String detail;

  /// A line under the detail with its own tap (ZIM Collections' search line).
  final Widget? below;
  final File? icon;
  final Uint8List? iconBytes;

  /// Draws the picture in the theme's single hue (Tactical) when the theme has one: a ZIM's icon, which is full colour art from
  /// elsewhere. The letter stays in the theme's colours either way.
  final bool tintIcon;
  final Widget? badge;
  final VoidCallback? onTap;
  final VoidCallback? onHold;

  /// The item whose page is open beside the list.
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    // A mouse has no hold: in a browser the menu opens from a "..." that shows while the pointer is over the row.
    final more = plat.isWeb && onHold != null;
    Widget content(bool hover) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                LetterIcon(title: title, file: icon, bytes: iconBytes, tint: tintIcon),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: k.text)),
                      Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: k.secondary)),
                      ?below,
                    ],
                  ),
                ),
                if (badge != null) ...[const SizedBox(width: 8), badge!],
                if (more) SizedBox(width: 36, height: 32, child: hover ? IconButton(key: const ValueKey('row-menu'), padding: EdgeInsets.zero, tooltip: 'More', icon: const Icon(Icons.more_horiz, size: 20), onPressed: onHold) : null),
              ],
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Holdable(
        color: selected ? Color.alphaBlend(k.accent.withValues(alpha: 0.16), k.surface) : null,
        onTap: onTap,
        onHold: onHold,
        child: more ? HoverReveal(builder: content) : content(false),
      ),
    );
  }
}

/// One of your own libraries, opened: what it holds, with the same menu as the list behind "...".
class LibraryItemScreen extends StatelessWidget {
  const LibraryItemScreen({super.key, required this.libraries, required this.item, required this.menu});

  final LibrariesState libraries;
  final LibraryItem item;
  final Future<void> Function(BuildContext context) menu;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final s = libraries;
    final icons = s.device?.icons;
    return ListenableBuilder(
      // An icon replacement need not change the library's name or size, so it
      // does not cause LibrariesState to rescan or notify this open page.
      listenable: icons == null ? s : Listenable.merge([s, icons]),
      builder: (context, _) {
        final l = s.libraries.where((x) => x.path == item.path).firstOrNull ?? item;
        final title = Text(s.titleOf(l), maxLines: 1, overflow: TextOverflow.ellipsis);
        final whole = s.wholeLibraryOnly(l);
        final rows = <(String, String)>[
          ('Entries', '${s.docsOf(l)}'),
          if (s.versionOf(l) != null) ('Version', s.versionOf(l)!),
          ('Size', formatBytes(l.size)),
          if (s.modelOf(l) != null) ('Search model', s.modelOf(l)!),
          if (whole == true) ('Updates', 'Whole library only'),
          if (s.failureOf(l) != null) ('Problem', s.failureOf(l)!),
        ];
        return Scaffold(
          appBar: AppBar(leading: paneShowButton(context), 
            title: icons == null ? title : Row(children: [
              LetterIcon(title: s.titleOf(l), bytes: icons.bytesFor('library', l.folderName), tint: true),
              const SizedBox(width: 12),
              Expanded(child: title),
            ]),
            actions: [IconButton(key: const ValueKey('item-menu'), tooltip: 'More', icon: const Icon(Icons.more_horiz), onPressed: () => menu(context))],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              for (final r in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 120, child: Text(r.$1, style: TextStyle(fontSize: 14, color: k.secondary))),
                      Expanded(child: Text(r.$2, style: TextStyle(fontSize: 14, color: k.text))),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Text('Cache searches and cites this library when you ask.', style: TextStyle(fontSize: 13, color: k.secondary)),
              if (whole == true) ...[
                const SizedBox(height: 8),
                Text('Its entries do not say which document they came from, so a newer copy replaces the whole library.', style: TextStyle(fontSize: 13, color: k.secondary)),
              ],
            ],
          ),
        );
      },
    );
  }
}
