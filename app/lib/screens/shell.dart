import '../platform/app_recording_base.dart';
import 'dart:async';

import 'package:cache_search/cache_search.dart' show GeoPoint, MapPlace;
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../firstaid/cpr_prefs.dart';
import '../groups/groups_pages.dart' show GroupsScreen;
import '../firstaid/first_aid_screen.dart';
import '../car/car_voice_access.dart' show carVoiceShared;
import '../nav/notification_access.dart' show PlatformNotificationAccess;
import '../car/phone_drive.dart';
import '../browse/browse_screen.dart';
import '../browse/browse_state.dart';
import '../browse/library_passage_screen.dart';
import '../browse/catalogue_screen.dart' show AddToLibraryScreen;
import '../browse/place_about.dart';
import '../browse/reader_screen.dart';
import '../browse/zim_urls.dart';
import '../chat/ask_about.dart';
import '../chat/chat_controller.dart';
import '../chat/first_question_draft_io.dart' if (dart.library.js_interop) '../chat/first_question_draft_web.dart';
import '../chat/chat_location.dart';
import '../chat/prompt_read_ahead.dart';
import '../chat/ask_target.dart';
import '../chat/navigation_action.dart';
import '../discover/discover_device.dart';
import '../discover/discover_state.dart';
import '../discover/ui/discover_screen.dart';
import '../discover/ui/place_page.dart';
import '../guide/app_links.dart';
import '../guide/guide_book.dart';
import '../actions/setup_status.dart' show setupGuideTitle;
import '../guide/guide_reader.dart';
import '../regions/ui/region_actions.dart';
import '../pdf/index/pdf_index_app.dart';
import '../pdf/open_pdf.dart';
import '../pdf/pdf_address.dart' show isPdfAddress;
import '../pdf/index/pdf_index_ui.dart' show PdfSearchNote, showPdfPartSheet;
import '../pdf/pdf_settings.dart' show PdfReaderLinks;
import '../desktop/desktop.dart';
import '../desktop/desktop_shell.dart';
import '../desktop/linux_updates.dart';
import '../linux_ui.dart';
import '../layout/adaptive.dart';
import '../layout/layout_state.dart';
import '../layout/modules.dart';
import '../layout/modules_screen.dart';
import '../location/location_service.dart';
import '../tracks/track_recorder.dart';
import '../tracks/pace_counter.dart';
import '../maps/maps_state.dart';
import '../maps/user_layers.dart' show Repeater;
import '../models/search_model.dart' show SearchModel;
import '../models/model_downloads.dart' show ModelDownloads;
import '../nav/nav_state.dart';
import '../nav/elevation/route_elevation.dart';
import '../regions/regions_state.dart';
import '../regions/ui/regions_list_sheet.dart';
import '../search/app_search.dart';
import '../search/app_search_providers.dart';
import '../search/notebook_search_providers.dart';
import '../regions/ui/regions_screen.dart';
import '../settings/data_kinds.dart' show DataKind, ShareItem;
import '../notebook/sync/sync_engine.dart' show NotebookSync;
import '../settings/hub.dart';
import '../sources/sources_state.dart';
import '../sources/libraries_state.dart';
import '../update/app_update.dart' show ReleaseFileSource;
import '../update/update_ui.dart';
import '../video/video_state.dart';
import '../video/zim_video.dart' show openZimMediaInPlayer;
import '../roads/road_events_state.dart';
import '../weather/alert_notifier.dart';
import '../weather/background.dart' show kBackgroundEvery;
import '../weather/alert_watch.dart';
import 'ask_off.dart';
import 'ask_screen.dart';
import 'home_screen.dart';
import 'maps_screen.dart';
import 'models_screen.dart';
import 'download_confirm.dart' show openStorageForSpace;
import '../notebook/notebook_model.dart';
import 'notebooks/notebook_screen.dart';
import 'notebooks/notebooks_screen.dart';
import 'notebooks/quick_add_sheet.dart';
import 'notebooks/repeater_list_screen.dart';
import 'settings/about_pages.dart' show AboutPage;
import 'settings/appearance_page.dart';
import 'settings/assistant_page.dart';
import 'settings/maps_page.dart';
import 'settings/more_modules_page.dart' show AskModule;
import 'settings/notifications_page.dart';
import 'settings/own_source_pages.dart' show OwnSourceFormPage;
import '../sharing/file_inbox.dart';
import '../sharing/link_inbox.dart';
import '../sharing/open_in_cache.dart';
import '../sharing/link_url.dart';
import '../nav/open_maps.dart';
import 'settings/sharing_page.dart';
import 'settings/deps.dart';
import 'settings/storage_page.dart';
import 'settings/weather_page.dart';
import 'settings_screen.dart';
import 'setup_card.dart';
import 'videos/video_nav.dart';
import 'videos/videos_screen.dart';
import 'weather_screen.dart';
import 'weather_turn_on.dart';
import '../platform.dart' as plat;
import '../platform/app_log.dart' show logInfo;

/// The app's frame: Home first, up to three pinned modules, Modules last. The screens are built the first time they are
/// shown and then kept alive.
/// Tells the shell when a page (not a sheet or a pop-up) is opened over the app's screens, so a remembered jump to Maps ends when
/// something new is opened over the map. Give it to the app's [MaterialApp.navigatorObservers].
class PagePushWatcher extends NavigatorObserver with ChangeNotifier {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute && previousRoute != null) notifyListeners();
  }
}

/// The app's watcher (see [PagePushWatcher]).
final PagePushWatcher pagePushWatcher = PagePushWatcher();

/// Where the person was when a page sent them to the Maps tab: the screen they were on and the pages that were open over it (the
/// first is the lowest). Back on Maps returns to it.
class _JumpBack {
  const _JumpBack(this.module, this.onModules, this.pages);

  final ModuleId? module;
  final bool onModules;
  final List<MaterialPageRoute<dynamic>> pages;
}

class Shell extends StatefulWidget {
  const Shell({
    this.recording,
    this.tracks,
    this.paces,
    super.key,
    required this.app,
    required this.chat,
    required this.sources,
    required this.location,
    this.chatLocation,
    this.readAhead,
    required this.maps,
    required this.video,
    required this.browse,
    required this.nav,
    this.elevation,
    this.phoneDrive,
    required this.layout,
    required this.hub,
    this.notebooks,
    this.railPrefs,
    this.startFirstRunOnMaps = false,
    this.discoverFetch,
    this.onAskShown,
  });

  final AppRecording? recording;
  final TrackRecorder? tracks;
  final PaceCounter? paces;

  /// Ask became the screen shown (true) or stopped being it (false): the app lets the chat model go a while after Ask is left
  /// (AskIdleRelease).
  final void Function(bool shown)? onAskShown;

  /// Show the local region on Maps on the first launch of a new installation.
  final bool startFirstRunOnMaps;

  /// Reads the published Discover file (the app's fetch of kDiscoverUrl); null: only the copy in the app.
  final Future<String> Function()? discoverFetch;

  /// Where the rail's hidden-in-portrait choice is kept (the app's support folder when null).
  final RailPrefs? railPrefs;

  final AppState app;
  final ChatController chat;
  final SourcesState sources;
  final LocationService location;
  final ChatLocation? chatLocation;

  /// Reads the chat prompt's start ahead once Ask is shown with the model loaded; null in tests that do not need it.
  final PromptReadAhead? readAhead;
  final MapsState maps;
  final VideoState video;
  final BrowseState browse;
  final NavState nav;
  final RouteElevation? elevation;

  /// The car link of the Maps tab's drive screen (null: no car screen on this platform, Maps is always the map).
  final PhoneDrive? phoneDrive;
  final LayoutState layout;
  final SettingsHub hub;

  /// Notebooks (null: the module shows that it is not available).
  final NotebookDeps? notebooks;

  @override
  State<Shell> createState() => _ShellState();
}

/// A question asked while no model was loaded, waiting for it.
class _HeldAsk {
  _HeldAsk(this.text, this.seed, this.epoch, this.sawLoad, {this.baseCount = 0, this.modelFile});
  final String text;
  final AskAbout? seed;

  /// The chat it was held in ([ChatController.chatEpoch]).
  final int epoch;

  /// How many messages the chat had when it was held; any other change means the person sent something else.
  final int baseCount;

  /// First-use questions can only go to the chat model that was selected or approved.
  final String? modelFile;
  bool requestedLoad = false;

  /// A model load has been seen since it was held.
  bool sawLoad;
}

class _ShellState extends State<Shell> {
  /// The road events the map draws, read from what the road sources stored; null where there are no road sources.
  late final RoadEventsState? _roadEvents = widget.hub.weather.roads == null ? null : RoadEventsState.fromWeather(widget.hub.weather, widget.hub.weather.roads!);

  /// The module on screen; null with [_onModules] false is Home.
  ModuleId? _module;
  bool _offerFirstArea = false;
  bool _onModules = false;
  final Set<ModuleId> _built = {};

  /// Where a jump to the Maps tab came from; null when nothing is remembered. Cleared when the person leaves Maps another way,
  /// starts guidance, or opens a page over the map.
  _JumpBack? _jumpBack;

  /// A jump to Maps, or the return from it, is changing the screen (so [_changeModule] keeps [_jumpBack]).
  bool _jumping = false;
  StreamSubscription<NavEvent>? _navEvents;
  StreamSubscription<AlertFocus>? _alertTaps;
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(onResume: _onResume);

  /// Back in front with Ask shown: the chosen model, let go while Cache was in the back, loads again, under the same memory gate
  /// as opening Ask (not forced). Nothing else loads on resume.
  void _onResume() {
    // A browser tab back in front: another tab may have loaded or unloaded the model since.
    unawaited(widget.app.syncServerModel());
    if (_module == ModuleId.ask) unawaited(_wakeAsk());
  }

  /// Ask is shown: the chosen model loads if it was let go ([AppState.wake], under the memory gate), and with the model loaded
  /// the chat prompt's start is read ahead. The read never loads the model: after a wake that did not load it (no room) there is
  /// none. Not when Ask was left while the model loaded; leaving Ask later, with Cache in front, does not stop a read.
  Future<void> _wakeAsk() async {
    _openingRead = false; // a new opening of Ask: it may have its read ahead
    await widget.app.wake();
    _readAhead();
  }

  /// This opening of Ask has had its read ahead (or has none to have).
  bool _openingRead = false;
  int _seenGeneration = 0;

  /// Reads the prompt start ahead, once per opening of Ask, when Ask is shown and the model is loaded. When the model is still loading
  /// as Ask opens (the app start's load, which [AppState.wake] does not wait for) nothing is read yet, and [_onApp] asks again when
  /// the load completes, so a cold start with Ask open still gets its read.
  void _readAhead() {
    if (_openingRead || !mounted || _module != ModuleId.ask) return;
    final app = widget.app;
    if (app.active == null || app.loading != null) return;
    _openingRead = true;
    unawaited(widget.readAhead?.start());
  }

  int _seenChatEpoch = 0;

  /// A new chat was started with Ask shown: its prompt start is read ahead ([PromptReadAhead.newChat]). Looked at after the
  /// caller's own work, so a new chat that asks or opens something at once reads nothing here.
  void _onNewChat() {
    final chat = widget.chat;
    if (chat.chatEpoch == _seenChatEpoch) return;
    _seenChatEpoch = chat.chatEpoch;
    scheduleMicrotask(() {
      final app = widget.app;
      if (!mounted || _module != ModuleId.ask || app.active == null || app.loading != null) return;
      if (chat.busy || chat.messages.isNotEmpty) return;
      unawaited(widget.readAhead?.newChat());
    });
  }

  /// Ask is available: a chat model is on this device (AppState.askAvailable). Without one Cache is search only: Ask leaves the bar
  /// and the rail (its pin is kept and it takes its old place when a model comes), and every way into Ask is closed or explained.
  late bool _askOn = _askNow;

  /// Whether Ask is available now: a chat model on this device AND the Ask module switched on (Settings > More modules). With the
  /// module off every way into Ask is hidden: the bar, the rail, Modules, Home's search box handing a question to Ask, the guide's
  /// "Ask Cache instead" and Weather's "Ask about this". Search itself stays: it is core.
  bool get _askNow => widget.app.askAvailable && widget.layout.optionalOn(OptionalModule.ask);

  /// The Ask switch moved (Settings > More modules): the entry points follow it.
  void _onLayoutAsk() {
    if (!widget.layout.optionalOn(OptionalModule.ask) && _held != null) _dropHeld();
    final on = _askNow;
    if (on != _askOn && mounted) {
      setState(() => _askOn = on);
      askCacheInstead = on ? _askFromGuide : null;
    }
  }

  /// The models folder has been read and held no chat model: the next one to arrive turns Ask on, and says so.
  /// Set in initState (a lazy initializer would first run after the model had already arrived).
  bool _noModelSeen = false;

  _HeldAsk? _heldAsk;
  ModelDownloads? _questionDownloads;
  late final _firstQuestionDraft = FirstQuestionDraft(widget.app.settingsDirOverride);
  late final Future<void> _draftLoaded = _restoreFirstQuestion();
  final _restoredQuestion = ValueNotifier<String?>(null);
  String? _savedFirstQuestion;
  bool _draftRead = false;
  bool _editedBeforeRestore = false;

  Future<void> _restoreFirstQuestion() async {
    try {
      final saved = await _firstQuestionDraft.read();
      if (!mounted || saved == null || saved.isEmpty) return;
      _savedFirstQuestion = saved;
      if (_editedBeforeRestore) {
        _discardFirstQuestion();
      } else {
        _restoredQuestion.value = saved;
      }
    } catch (_) {
      logInfo('Ask: private draft storage is unavailable.');
    } finally {
      _draftRead = true;
    }
  }

  void _discardFirstQuestion() {
    if (!_draftRead) _editedBeforeRestore = true;
    final saved = _savedFirstQuestion;
    if (saved == null) return;
    try {
      _firstQuestionDraft.clear(saved);
      _savedFirstQuestion = null;
    } catch (_) {
      logInfo('Ask: could not clear the private draft.');
    }
  }

  void _firstQuestionEdited() {
    // Typing a replacement withdraws a still-pending first send.
    if (_held?.modelFile != null) _held = null;
    _discardFirstQuestion();
  }

  /// The held question's text, for Ask to show in the chat.
  final ValueNotifier<String?> _heldText = ValueNotifier(null);

  _HeldAsk? get _held => _heldAsk;
  set _held(_HeldAsk? h) {
    _questionDownloads?.removeListener(_onQuestionDownload);
    _questionDownloads = null;
    _heldAsk = h;
    _heldText.value = h?.text;
  }

  void _onQuestionDownload() {
    final h = _heldAsk;
    final file = h?.modelFile;
    final downloads = _questionDownloads;
    if (!mounted || h == null || file == null || downloads == null) return;
    if (widget.app.models.any((m) => m.fileName == file)) {
      downloads.removeListener(_onQuestionDownload);
      _questionDownloads = null;
      return;
    }
    final failure = downloads.failed[file];
    if (failure == null && !downloads.paused.contains(file) && downloads.hasPendingTransfer(file)) return;
    // A failed, paused or removed transfer cannot answer. Return the original query
    // to its editable field without sending it if another model arrives later.
    _held = null;
    _goHome(keepQuestion: true);
    _restoredQuestion.value = h.text;
    _say(failure ?? (downloads.paused.contains(file) ? 'Model download paused.' : 'Model download stopped.'));
  }

  /// A held question that is dropped (the load failed, another chat, another module, a newer question, something else sent first) goes
  /// back to Ask's field, unless the field already has text ([AskScreen] leaves that alone).
  final ValueNotifier<String?> _returnedText = ValueNotifier(null);

  void _dropHeld() {
    final h = _heldAsk;
    _held = null;
    if (h != null) _returnedText.value = h.text;
  }

  /// A question typed in Ask while a chosen model is not loaded: held (a newer one replaces it) and the model woken, under the
  /// memory gate (Send does not bypass it).
  void _holdTyped(String text) {
    final chat = widget.chat;
    _dropHeld();
    _held = _HeldAsk(text, null, chat.chatEpoch, widget.app.loading != null, baseCount: chat.messages.length);
    unawaited(widget.app.wake());
  }

  List<Listenable?> get _seedSources => [widget.app, widget.hub.groups?.groups, widget.video];

  /// The first start with module switches: an existing install keeps on the optional modules whose data is present or in use (Ask
  /// with a downloaded model, Groups with any group, Videos with an instance or a saved video); a fresh install starts them off.
  /// Waits until everything is known; until then every module counts as on, so nothing is hidden by a guess.
  void _seedModules() {
    final layout = widget.layout;
    if (!layout.ready || layout.modulesSeeded || !widget.app.started) return;
    final groups = widget.hub.groups?.groups;
    if (groups != null && !groups.loaded) return;
    if (!widget.video.ready) return;
    layout.seedModules(modulesInUse(
      modelOnDevice: widget.app.models.isNotEmpty,
      anyGroup: groups != null && groups.groups.isNotEmpty,
      videosInUse: widget.video.instances.isNotEmpty || widget.video.saved.isNotEmpty,
    ));
  }

  void _onApp() {
    final app = widget.app;
    final held = _held;
    if (held != null) {
      // A load began (the wake, or the person's Load): the question waits for it. One that ended with no model failed: drop it.
      if (app.loading != null && (held.modelFile == null || app.loading!.fileName == held.modelFile)) {
        held.sawLoad = true;
      } else if (held.sawLoad && app.loading == null && (app.active == null || (held.modelFile != null && app.active!.fileName != held.modelFile))) {
        _dropHeld();
      }
    }
    if (app.modelGeneration != _seenGeneration) {
      _seenGeneration = app.modelGeneration;
      _openingRead = false; // another model is loaded while Ask stays open: it gets its read ahead
    }
    _readAhead(); // Ask was opened while the model loaded: its read starts when the load is done
    final arrived = _noModelSeen && app.started && app.models.isNotEmpty;
    if (app.started) _noModelSeen = app.models.isEmpty;
    final on = _askNow;
    if (on != _askOn && mounted) {
      setState(() => _askOn = on);
      askCacheInstead = on ? _askFromGuide : null;
    }
    if (_held?.modelFile != null) {
      unawaited(_loadQuestionModel(_held!));
    } else if (arrived && mounted && widget.layout.optionalOn(OptionalModule.ask)) {
      _askIsOn();
    }
  }

  /// The first model has arrived: "Ask is on." with Open. Nothing moves by itself.
  void _askIsOn() {
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      key: const ValueKey('ask-is-on'),
      persist: false,
      content: const Text('Ask is on.'),
      action: SnackBarAction(label: 'Open', onPressed: _openAskNow),
    ));
  }

  /// "Open" on "Ask is on.": Ask, with the new model loading (nothing else is loaded).
  void _openAskNow() {
    final app = widget.app;
    if (app.active == null && app.loading == null) {
      final usable = [for (final e in app.models) if (!app.isUnsupported(e)) e];
      if (usable.isNotEmpty) unawaited(app.activate(usable.first));
    }
    Navigator.of(context).popUntil((r) => r.isFirst);
    _goModule(ModuleId.ask);
  }

  @override
  void initState() {
    unawaited(_cprPrefs.init());
    super.initState();
    unawaited(_draftLoaded);
    // The stored road events go to guidance, which matches them to the route and says closures, crashes and work ahead.
    _roadEvents?.addListener(_pushRoadEvents);
    // PDF indexing's messages ("Another device finished this. Using its index.").
    pdfIndexShared?.say = _sayIfMounted;
    _noModelSeen = widget.app.started && widget.app.models.isEmpty;
    _seenGeneration = widget.app.modelGeneration;
    widget.app.addListener(_onApp);
    widget.chat.addListener(_sendHeld);
    _seenChatEpoch = widget.chat.chatEpoch;
    widget.chat.addListener(_onNewChat);
    for (final l in _seedSources) {
      l?.addListener(_seedModules);
    }
    widget.layout.addListener(_seedModules);
    widget.layout.addListener(_onLayoutAsk);
    _seedModules();
    _lifecycle;
    _navEvents = widget.nav.events.listen((e) {
      if (e is AddToHomeRequested && mounted) addToHome(context, widget.layout, Shortcut.place(e.place));
      // Maps asked for (a place's Directions, the assistant's route): the Maps tab, over any screen opened above the tabs (a
      // notebook and its place), so the phone shows the route preview with Start whether or not a car is connected.
      if (e is MapRequested && mounted) {
        _jumpToMaps();
      }
    });
    // An alert pop-up tapped while the app runs, or the one that started it: open the Weather screen on that alert.
    _alertTaps = LocalAlertNotifier.instance.taps.listen(_openAlert);
    LocalAlertNotifier.instance.launchFocus().then((f) {
      if (f != null && mounted) _openAlert(f);
    }).catchError((_) {});
    _mapsAsks = widget.maps.asks;
    widget.maps.addListener(_onMaps);
    widget.nav.addListener(_onNavForJumpBack);
    pagePushWatcher.addListener(_onPagePushed);
    openAppPlace = _goToPlace;
    appPlaceScreen = _placeScreen;
    askCacheInstead = _askOn ? _askFromGuide : null;
    // The PDF reader's "Open Library" (its file is gone from a library): the Library, over everything.
    PdfReaderLinks.openLibrary = (context) {
      Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
      _goModule(ModuleId.library);
    };
    // A link to a ZIM's video entry in the reader plays in the app's player.
    openZimMediaInPlayer = (address) {
      if (!mounted) return;
      unawaited(playZimVideo(context, widget.video, _zimVideos, address: address).catchError((Object _) => _say("This video can't be played.")));
    };
    // "Free up space" in any download pop-up opens Settings > Storage.
    openStorageForSpace = (context) =>
        Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => StoragePage(deps: _settingsDeps)));
    openRecentlyDeleted = (context, key) =>
        Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => StoragePage(deps: _settingsDeps, itemKey: key)));
    // Is a newer build out for this phone (cached.info's release file)? iPhone: TestFlight; Android: the Play Store app.
    currentAppUpdates = _updates;
    unawaited(_updates?.check());
    WidgetsBinding.instance.addPostFrameCallback((_) => _whatsNew());
    _railPrefs.hidden().then((h) {
      if (mounted && h != _railHidden) setState(() => _railHidden = h);
    });
    DiscoverState.shared = _discover;
    discoverLinks = _discoverLinks;
    unawaited(_startDiscover());
    // The shell exists only after unlock. Let it claim group invites before Sharing handles device links.
    linkInbox.addListener(_openIncomingLink);
    fileInbox.addListener(_openIncomingFiles);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openIncomingFiles());
    widget.hub.openShareItem = _shareItemOpener;
    WidgetsBinding.instance.addPostFrameCallback((_) => _openIncomingLink());
    // A tap on a guidance notification (Android): the Maps tab, with guidance on it.
    openMapsInbox.addListener(_openMapsFromNotification);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openMapsFromNotification());
  }

  /// A guidance notification was tapped: the pages over the tabs close and the Maps tab shows.
  void _openMapsFromNotification() {
    if (!mounted || !openMapsInbox.take()) return;
    final geo = openMapsInbox.takeGeo();
    _jumpBack = null;
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
    // A `geo:` link picked from "Open with" (no car connected): its search, or its point, on the Maps tab. While a route is shown or
    // followed the tab opens as it is.
    final nav = widget.nav;
    if (geo != null && nav.phase == NavPhase.browsing) {
      if (geo.query != null) {
        nav.openSearch();
        nav.onQueryChanged(geo.query!);
      } else if (geo.lat != null && geo.lon != null) {
        nav.showOnMap(GeoPoint(geo.lat!, geo.lon!));
      }
    }
    // A tap from outside the app remembers no way back.
    _jumpToMaps(closePages: false, remember: false);
  }

  bool _linkPageUp = false;
  bool _invitePageUp = false;

  /// A row of Sharing and sync opens its item where the app has a page for it: a notebook opens its own screen. (Map layers,
  /// libraries and ZIMs have no page of their own to go to, so their rows keep toggling.)
  VoidCallback? _shareItemOpener(BuildContext context, DataKind kind, ShareItem item) {
    final deps = _notebookDeps;
    if (kind.id != 'notebooks' || deps == null) return null;
    final book = deps.notebook.notebooks.where((n) => NotebookSync.folderNameOf(n) == item.path).firstOrNull;
    if (book == null) return null;
    return () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: deps, notebookId: book.id)));
  }

  bool _openingFiles = false;

  /// Files other apps opened in Cache (GPX, KML, Markdown), one after the other: each is imported with the importers the app has,
  /// and its snackbar offers Show and Undo. The shell exists only after unlock, so a file waits for the unlock.
  Future<void> _openIncomingFiles() async {
    if (_openingFiles || !mounted) return;
    _openingFiles = true;
    try {
      while (mounted) {
        final file = fileInbox.take();
        if (file == null) break;
        final deps = widget.notebooks;
        if (deps == null) {
          _say(kCantOpenFile);
          continue;
        }
        await openIncomingFile(
          context,
          file,
          nb: deps.notebook,
          now: deps.now,
          onShowList: _openNotebookOverMap,
          onOpenTrack: _openEntry,
          onOpenEntry: _openEntry,
        );
      }
    } finally {
      _openingFiles = false;
    }
  }

  void _openIncomingLink() {
    final pending = linkInbox.pending;
    if (!mounted || pending == null || _invitePageUp) return;
    final GroupInviteLink? invite;
    try {
      invite = groupInviteFrom(pending);
    } on BadLinkCode catch (error) {
      linkInbox.take();
      _say(error.message);
      return;
    }
    if (invite != null) {
      linkInbox.take();
      final env = widget.hub.groups;
      if (env == null) {
        _say('Groups is unavailable on this device.');
        return;
      }
      _invitePageUp = true;
      unawaited(openGroupJoin(context, env, widget.layout, invite: invite).whenComplete(() {
        _invitePageUp = false;
        _openIncomingLink();
      }));
      return;
    }
    final sharing = widget.hub.sharing;
    if (sharing == null || _linkPageUp || linkInbox.pageOpen) return;
    _linkPageUp = true;
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => SharingPage(sharing: sharing, settingsSync: widget.hub.settingsSync, onOpenItem: widget.hub.openShareItem, groups: widget.hub.groups)))
        .whenComplete(() => _linkPageUp = false);
  }

  /// Discover: what activities added, and whether first run is done. A device with a model, a library or a region on it already
  /// was set up before Discover came: its first run counts as done (no wizard).
  late final DiscoverState _discover = DiscoverState(
    settingsDirOverride: widget.app.settingsDirOverride,
    device: AppDiscoverDevice(
      browse: widget.browse,
      settings: widget.hub.settings,
      weather: widget.hub.weather,
      layout: widget.layout,
      regions: widget.hub.regions,
      notebooks: widget.notebooks?.notebook,
      location: widget.location,
      indexing: widget.hub.indexing,
    ),
    fetch: widget.discoverFetch,
  );

  Future<void> _startDiscover() async {
    final app = widget.app;
    if (!app.started) {
      final started = Completer<void>();
      void on() {
        if (app.started && !started.isCompleted) started.complete();
      }

      app.addListener(on);
      await started.future;
      app.removeListener(on);
    }
    final libs = widget.browse.libraries;
    final setUpBefore = app.models.isNotEmpty ||
        widget.sources.zims.isNotEmpty ||
        (widget.hub.regions?.local.isNotEmpty ?? false) ||
        (libs != null && libs.libraries.any((l) => !libs.isGuide(l)));
    await _discover.init(setUpBefore: setUpBefore);
    if (widget.startFirstRunOnMaps && !_discover.firstRunDone && mounted) {
      // A deep link or a tab the person has already opened takes precedence.
      if (linkInbox.pending == null && _module == null && !_onModules && ModalRoute.of(context)?.isCurrent == true) {
        _offerFirstArea = true;
        _goModule(ModuleId.maps);
      }
      await _discover.setFirstRunDone();
    }
  }

  /// Where Discover's links go.
  DiscoverLinks get _discoverLinks => DiscoverLinks(
    allLibraries: (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => AddToLibraryScreen(browse: widget.browse))),
    allMaps: widget.hub.regions == null ? null : (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => RegionsScreen(regions: widget.hub.regions!, sharing: widget.hub.sharing))),
    ownSource: (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => OwnSourceFormPage(deps: _settingsDeps))),
    linkDevice: widget.hub.sharing == null
        ? null
        : (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => SharingPage(sharing: widget.hub.sharing!, settingsSync: widget.hub.settingsSync, onOpenItem: widget.hub.openShareItem, groups: widget.hub.groups))),
    searchLibraries: (c, q) {
      unawaited(widget.browse.setFilter(query: q));
      Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => AddToLibraryScreen(browse: widget.browse)));
    },
    askLocation: (c) async {
      await widget.location.request(explain: () async => true);
    },
    choosePlace: widget.hub.regions == null
        ? null
        : (c) => Navigator.of(c).push<DiscoverPlace>(MaterialPageRoute<DiscoverPlace>(builder: (_) => PlacePage(catalogue: widget.hub.regions!.catalogue, position: widget.location.fix == null ? null : (lat: widget.location.fix!.lat, lon: widget.location.fix!.lon)))),
  );

  late final AppUpdates? _updates = plat.isIOS || plat.isAndroid
      ? AppUpdates(source: ReleaseFileSource(installedBuild: installedBuild, diagnostics: () => widget.recording?.currentRecorder), openUrl: widget.hub.openUrl, android: plat.isAndroid, dismissed: DismissedUpdate())
      // Cache on Linux: a newer release is a new tarball for the server, which the banner on Home explains.
      : linuxUi
      ? linuxAppUpdates(openUrl: widget.hub.openUrl, diagnostics: () => widget.recording?.currentRecorder)
      : null;

  bool _whatsNewAsked = false;

  /// The rail (a tablet held sideways) is hidden: the person's choice on this device.
  bool _railHidden = false;
  late final RailPrefs _railPrefs = widget.railPrefs ?? RailPrefs();

  void _setRailHidden(bool hidden) {
    setState(() => _railHidden = hidden);
    _railPrefs.setHidden(hidden);
  }

  /// "What's new" once after an update, on Home only, never over another screen or pop-up (it waits until Home is back).
  Future<void> _whatsNew() async {
    if (_whatsNewAsked || !mounted || linkInbox.pending != null) return;
    final guard = whatsNewGuard(moduleOpen: _module != null, onModules: _onModules, homeIsCurrent: ModalRoute.of(context)?.isCurrent ?? true);
    if (guard != null) {
      logInfo('whats-new: guard: $guard');
      return;
    }
    _whatsNewAsked = true;
    // The shell is built before the models folder is read: wait for the start, or every phone looks like a first install.
    await whenStarted(widget.app, () => widget.app.started);
    if (!mounted || ModalRoute.of(context)?.isCurrent != true || linkInbox.pending != null) return;
    await maybeShowWhatsNew(context, seen: WhatsNewSeen(), firstInstall: widget.app.models.isEmpty);
  }

  void _openAlert(AlertFocus f) {
    widget.hub.weather.focus.value = f;
    _goModule(ModuleId.weather);
  }

  /// "Draw your own area instead" in the Regions sheet asks the map for a drawn area; from Home (Set up Cache's "Get your area")
  /// the map is not on screen, so the request went nowhere: the Maps tab is opened for it.
  void _onMaps() {
    if (widget.maps.drawRequest && _module != ModuleId.maps && mounted) _goModule(ModuleId.maps);
    // An area or a layer asked for from off the map (a region's Show on map, a layer of "Get more layers"): the pages over the tabs
    // close and the Maps tab shows it.
    if (widget.maps.asks != _mapsAsks && mounted) {
      _mapsAsks = widget.maps.asks;
      _jumpToMaps();
    }
  }

  /// The last of [MapsState.asks] answered (those from before this shell are not).
  int _mapsAsks = 0;

  void _pushRoadEvents() => widget.nav.setRoadEvents(_roadEvents?.events ?? const []);

  @override
  void dispose() {
    _cprPrefs.dispose();
    _roadEvents?.removeListener(_pushRoadEvents);
    _roadEvents?.dispose();
    if (pdfIndexShared?.say == _sayIfMounted) pdfIndexShared?.say = null;
    linkInbox.removeListener(_openIncomingLink);
    fileInbox.removeListener(_openIncomingFiles);
    openMapsInbox.removeListener(_openMapsFromNotification);
    if (widget.hub.openShareItem == _shareItemOpener) widget.hub.openShareItem = null;
    widget.maps.removeListener(_onMaps);
    widget.nav.removeListener(_onNavForJumpBack);
    pagePushWatcher.removeListener(_onPagePushed);
    widget.app.removeListener(_onApp);
    widget.chat.removeListener(_sendHeld);
    widget.chat.removeListener(_onNewChat);
    for (final l in _seedSources) {
      l?.removeListener(_seedModules);
    }
    widget.layout.removeListener(_seedModules);
    widget.layout.removeListener(_onLayoutAsk);
    if (openAppPlace == _goToPlace) openAppPlace = null;
    if (appPlaceScreen == _placeScreen) appPlaceScreen = null;
    if (askCacheInstead == _askFromGuide) askCacheInstead = null;
    if (DiscoverState.shared == _discover) DiscoverState.shared = null;
    _navEvents?.cancel();
    _alertTaps?.cancel();
    _lifecycle.dispose();
    _questionDownloads?.removeListener(_onQuestionDownload);
    _homeQuery.dispose();
    _restoredQuestion.dispose();
    _heldText.dispose();
    _returnedText.dispose();
    super.dispose();
  }

  /// Tells the app when Ask stops or starts being the screen shown ([Shell.onAskShown]), around a change of [_module].
  void _changeModule(void Function() change, {bool keepQuestion = false}) {
    final before = _module == ModuleId.ask;
    final from = _module;
    setState(() {
      change();
      if (_module != from) {
        if (from == ModuleId.ask && !keepQuestion) _discardFirstQuestion();
        _dropHeld(); // leaving Ask: coming back must not send a stale question
      }
      // Leaving Maps any other way (a tab, Home, Modules) forgets where a jump came from.
      if (!_jumping && _module != ModuleId.maps) _jumpBack = null;
    });
    final after = _module == ModuleId.ask;
    if (before != after) widget.onAskShown?.call(after);
  }

  void _goHome({bool keepQuestion = false}) {
    // Home is shown again: its weather card's update, if due, runs (the kept page does not build the card again).
    unawaited(widget.hub.weather.updateIfDue(kBackgroundEvery));
    _changeModule(() {
      _module = null;
      _onModules = false;
    }, keepQuestion: keepQuestion);
    WidgetsBinding.instance.addPostFrameCallback((_) => _whatsNew());
  }

  void _goModules() => _changeModule(() {
        _module = null;
        _onModules = true;
      });

  void _goModule(ModuleId m) {
    // The Weather screen is shown again (kept in the stack): an update that is due runs.
    if (m == ModuleId.weather) unawaited(widget.hub.weather.updateIfDue(kBackgroundEvery));
    // Ask opens: the chosen model, let go to leave memory free, loads again.
    if (m == ModuleId.ask) unawaited(_wakeAsk());
    // Ask is shown (with a chat model to ask): its search tool will want the search model, which loads now, not at app start.
    if (m == ModuleId.ask && _askOn) SearchModel.aboutToSearch();
    _changeModule(() {
      _module = m;
      _onModules = false;
      _built.add(m);
    });
  }

  /// Closes every page over the tabs and returns them, lowest first (only those a page route can open again).
  List<MaterialPageRoute<dynamic>> _closePagesOverTabs() {
    final seen = <Route<dynamic>>[];
    Navigator.of(context, rootNavigator: true).popUntil((r) {
      if (!r.isFirst) seen.add(r);
      return r.isFirst;
    });
    return [for (final r in seen.reversed) if (r is MaterialPageRoute) r];
  }

  /// A page or a link sends the person to the Maps tab: it remembers the screen they were on and the pages open over it, so Back on
  /// Maps returns there (see [_backFromMaps]). [closePages]: the pages over the tabs close first, as they always did. [remember]
  /// false (a notification's tap): nothing is remembered and Back is as it was. A jump from Maps itself with nothing over it
  /// remembers nothing.
  void _jumpToMaps({bool closePages = true, bool remember = true}) {
    final pages = closePages ? _closePagesOverTabs() : const <MaterialPageRoute<dynamic>>[];
    if (!remember) {
      _jumpBack = null;
    } else if (pages.isNotEmpty || _onModules || _module != ModuleId.maps) {
      _jumpBack = _JumpBack(_module, _onModules, pages);
    }
    _jumping = true;
    try {
      _goModule(ModuleId.maps);
    } finally {
      _jumping = false;
    }
  }

  /// Back on the Maps tab after a jump: the screen the person was on, with the pages that were open over it opened again in the same
  /// order. (They are built again from the same builders: a page's own state, a scroll position, is not kept.)
  void _backFromMaps() {
    final back = _jumpBack;
    if (back == null || !mounted) return;
    _jumping = true;
    try {
      setState(() => _jumpBack = null);
      final m = back.module;
      if (m != null) {
        _goModule(m);
      } else {
        _changeModule(() {
          _module = null;
          _onModules = back.onModules;
        });
      }
    } finally {
      _jumping = false;
    }
    final navigator = Navigator.of(context);
    for (final p in back.pages) {
      unawaited(navigator.push(MaterialPageRoute<void>(builder: p.builder, settings: p.settings, maintainState: p.maintainState, fullscreenDialog: p.fullscreenDialog)));
    }
  }

  /// Guidance started: Back no longer returns to where a jump came from.
  void _onNavForJumpBack() {
    if (_jumpBack != null && widget.nav.guiding) setState(() => _jumpBack = null);
  }

  /// A page opened over the screens: a jump's way back is forgotten.
  void _onPagePushed() {
    if (_jumpBack != null && mounted) setState(() => _jumpBack = null);
  }

  void _openNavigation(NavigationAction action) {
    final route = action.route;
    if (route == null) {
      _say('Navigation unavailable: this route snapshot is no longer available.');
      return;
    }
    if (widget.nav.guiding) {
      _say('Finish or end the route first');
      return;
    }
    if (widget.nav.previewSnapshot(route)) _jumpToMaps(closePages: false);
  }

  /// A search another screen asked Home for (a step line in Ask): Home's box takes it.
  final ValueNotifier<String?> _homeQuery = ValueNotifier<String?>(null);

  /// What a tap in Ask points at when it is not a page, passage or video: each kind goes to the route the rest of the app already
  /// has for it (Maps' selection, Notebooks' entry, the Weather screen's focus, Home's search).
  Future<void> _openTarget(AskTarget target) async {
    switch (target) {
      case AskPlace():
        await _showPlace(target);
      case AskLayerPoint():
        await _showLayerPoint(target);
      case AskRepeaterPoint():
        await _showListRepeater(target.address);
      case AskNotebookEntry():
        await _showNotebookEntry(target.entryId);
      case AskNotebook():
        await _showNotebook(target.notebookId);
      case AskLive():
        _showLive(target.address);
      case AskHomeSearch():
        _homeQuery.value = target.query;
        _goHome();
      case AskMapSearch():
        if (widget.nav.phase != NavPhase.browsing) {
          _say('Finish or end the route first');
          return;
        }
        widget.nav.openSearch();
        widget.nav.onQueryChanged(target.query);
        _jumpToMaps(closePages: false);
    }
  }

  /// A place of a citation or card: Maps with it selected, as a Home search result opens it. A place the app already has the
  /// position of (a card's) needs no lookup; a `loc:` address carries its own; a `place:`, `town:` or `addr:` one is found in the
  /// map data by its name, and it is the result with that same id that opens (never another place of the same name).
  Future<void> _showPlace(AskPlace p) async {
    if (widget.nav.phase != NavPhase.browsing) {
      _say('Finish or end the route first');
      return;
    }
    MapPlace? place;
    final ll = p.address.startsWith('loc:') ? p.address.substring(4).split(',') : const <String>[];
    final (lat, lon) = (p.lat ?? (ll.length == 2 ? double.tryParse(ll[0]) : null), p.lon ?? (ll.length == 2 ? double.tryParse(ll[1]) : null));
    if (lat != null && lon != null) {
      place = p.address.startsWith('loc:') && p.title.isEmpty
          ? MapPlace.pin(lat, lon)
          : MapPlace(id: p.address, type: 'place', name: p.title.isEmpty ? 'Place' : p.title, kind: 'Place', lat: lat, lon: lon);
    } else {
      if (!widget.nav.backend.available) {
        // The way out is the regions download (the Setup card's "Get your area"): its sheet for where the phone is.
        final m = ScaffoldMessenger.of(context);
        m.hideCurrentSnackBar();
        m.showSnackBar(SnackBar(
          content: const Text('The map data for places is not on this device'),
          action: SnackBarAction(label: 'Download places', onPressed: () => mounted ? _getArea(context) : null),
        ));
        return;
      }
      try {
        final found = await widget.nav.backend.search(p.title, near: _here, limit: 20, meaning: false);
        place = found.results.where((r) => r.id == p.address).firstOrNull;
      } catch (_) {
        place = null;
      }
      if (!mounted) return;
      if (place == null) {
        _say('That place is not in the map data on this device');
        return;
      }
    }
    widget.nav.select(place);
    _jumpToMaps(closePages: false);
  }

  /// A point of an imported map layer: the layer is switched on and Maps selects the point.
  Future<void> _showLayerPoint(AskLayerPoint p) async {
    final layers = widget.notebooks?.userLayers;
    final parts = listItemParts(p.address);
    final point = layers == null || parts == null ? null : await layers.layerPoint(parts.list, parts.ord);
    if (!mounted) return;
    if (layers == null || point == null) {
      _say('That point is not on the map any more');
      return;
    }
    if (widget.nav.phase != NavPhase.browsing) {
      _say('Finish or end the route first');
      return;
    }
    if (!point.layer.visible) await layers.setVisible(point.layer, true);
    if (!mounted) return;
    widget.nav.select(MapPlace(id: p.address, type: 'place', name: point.name, kind: point.layer.name, lat: point.lat, lon: point.lon));
    _jumpToMaps(closePages: false);
  }

  /// A repeater of an imported list: Maps on it, with its card (the list is switched on).
  Future<void> _showListRepeater(String address) async {
    final layers = widget.notebooks?.userLayers;
    final parts = listItemParts(address);
    final source = layers == null || parts == null ? null : await layers.repeaterSource(parts.list);
    final r = source?.rows.where((x) => x.item == parts!.ord).firstOrNull;
    if (!mounted) return;
    if (layers == null || source == null || r == null || r.lat == null || r.lon == null) {
      _say('That repeater is not on the map any more');
      return;
    }
    if (!source.list.visible) await layers.setVisible(source.list, true);
    if (!mounted) return;
    _showRepeater(r);
  }

  /// A Notebooks entry: its editor, as a list's row opens it.
  Future<void> _showNotebookEntry(String id) async {
    final deps = widget.notebooks;
    NbEntry? e;
    try {
      e = deps == null ? null : await deps.notebook.entry(id);
    } catch (_) {
      e = null;
    }
    if (!mounted) return;
    if (e == null) {
      _say('That entry is gone');
      return;
    }
    _openEntry(e);
  }

  /// A notebook, on top of what is shown (Back returns to the answer).
  Future<void> _showNotebook(String id) async {
    final deps = widget.notebooks;
    if (deps == null) return;
    await deps.notebook.start();
    if (!mounted) return;
    if (deps.notebook.notebook(id) == null) {
      _say('That notebook is gone');
      return;
    }
    unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: deps, notebookId: id))));
  }

  /// Live data: the Weather screen on the place and item (the focus route a pop-up uses). With the place no longer watched, the
  /// Weather screen opens as it is.
  void _showLive(String address) {
    final parts = liveParts(address);
    final place = parts == null ? null : widget.hub.weather.watchedPlacesNow().where((w) => w.key == parts.placeKey).firstOrNull;
    if (place == null) {
      _goModule(ModuleId.weather);
      return;
    }
    _openAlert(AlertFocus(placeId: place.id, address: address));
  }

  void _openSource(String address, [String? quote]) {
    // A citation of the guide opens the guide's reader at that section.
    if (address.startsWith('lib:$kGuideLibrary/')) {
      unawaited(_openGuideAt(address));
      return;
    }
    // A citation of the phone's setup (app.setup_status) opens the guide section that part of the setup names. It went to the
    // Library before, which has no such address, so the chip did nothing.
    final setupGuide = setupGuideTitle(address);
    if (setupGuide != null) {
      unawaited(openGuide(context, title: setupGuide));
      return;
    }
    // Any other source opens as a page pushed over the shell, so Back returns to Ask at the same answer (it used to switch to the
    // Library tab and open in the Library's own stack, where Back ended on the Library's first page).
    if (address.startsWith('lib:')) {
      unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LibraryPassageScreen(sources: widget.sources, address: address))));
      return;
    }
    final id = zimIdOfAddress(address);
    final z = id == null ? null : widget.sources.zimById(id);
    if (z == null) {
      _say('That source is not on this device any more.');
      return;
    }
    // A PDF entry opens at its page, with the quote marked.
    if (isPdfAddress(address)) {
      unawaited(openZimPdf(context, widget.sources, address, quote: quote));
      return;
    }
    // An article, or an EPUB chapter at the cited block, with the quote's first words marked.
    unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ZimReaderScreen(sources: widget.sources, zim: z, address: address, quote: quote, layout: widget.layout),
    )));
  }

  Future<void> _openGuideAt(String address) async {
    final book = await GuideBook.load();
    if (!mounted) return;
    await openGuide(context, title: book.byAddress(address)?.title, book: book);
  }

  /// The screen a guide link (cache://) opens over the reader; null for a place this phone does not have.
  Widget? _placeScreen(AppPlace p) {
    final regions = widget.hub.regions;
    final nb = widget.notebooks;
    final d = _settingsDeps;
    return switch (p) {
      AppPlace.home => _home(),
      // With no model, a link to Ask opens the note Modules shows (Choose a model / Close): a tapped link is never silent.
      AppPlace.ask => !widget.layout.optionalOn(OptionalModule.ask)
          ? null
          : _askOn
          ? _moduleScreen(ModuleId.ask)

          : Builder(
              builder: (c) => AskOffPage(
                app: widget.app,
                chat: widget.chat,
                onChooseModel: () => openModels(c, widget.app),
                onClose: () => Navigator.of(c).pop(),
              ),
            ),
      AppPlace.maps => _moduleScreen(ModuleId.maps),
      AppPlace.regions => regions == null ? null : RegionsScreen(regions: regions, sharing: widget.hub.sharing),
      AppPlace.library => _moduleScreen(ModuleId.library),
      AppPlace.addToLibrary => AddToLibraryScreen(browse: widget.browse),
      AppPlace.notebooks => nb == null ? null : _coreFeature('Notebooks', () => NotebooksScreen(deps: nb)),
      AppPlace.placesNotebook => switch ((nb, nb?.notebook.notebooks.where((n) => n.isPlaces).firstOrNull)) {
          (final deps?, final n?) => NotebookScreen(deps: deps, notebookId: n.id),
          _ => null,
        },
      AppPlace.settings => SettingsScreen(deps: d),
      AppPlace.assistantSettings => AssistantPage(deps: d),
      AppPlace.mapsSettings => MapsPage(deps: d),
      AppPlace.weatherSettings => WeatherPage(deps: d),
      AppPlace.notifications => NotificationsPage(deps: d),
      AppPlace.storage => StoragePage(deps: d),
      AppPlace.sharing => widget.hub.sharing == null ? null : SharingPage(sharing: widget.hub.sharing!, settingsSync: widget.hub.settingsSync, onOpenItem: widget.hub.openShareItem, groups: widget.hub.groups),
      AppPlace.appearance => AppearancePage(app: widget.app),
      AppPlace.credits => const AboutPage(),
      AppPlace.models => ModelsScreen(app: widget.app, sharing: widget.hub.sharing),
      AppPlace.drawArea => null,
    };
  }

  /// A guide link that does not open over the reader: drawing an area happens on the map.
  void _goToPlace(AppPlace p) {
    if (p != AppPlace.drawArea) return;
    _goModule(ModuleId.maps);
    widget.maps.requestDraw();
  }

  /// A video citation: the player at the cited moment (the saved copy when there is one).
  void _openVideo(String link, double time, String? lang) =>
      openVideoCitation(context, widget.video, video: link, offsetS: time, lang: lang, zims: _zimVideos, openInReader: _openSource);

  /// A ZIM's videos for the player: read with the reader's own entry read; named by the ZIM's title.
  late final ZimVideoReader _zimVideos = ZimVideoReader(
    read: widget.sources.zimGet,
    titleOf: (id) {
      final z = widget.sources.zimById(id);
      return z == null ? 'the Library' : widget.sources.titleOf(z);
    },
  );

  SettingsDeps get _settingsDeps => SettingsDeps(
    paces: widget.paces,
    recording: widget.recording,    app: widget.app,
    chat: widget.chat,
    sources: widget.sources,
    maps: widget.maps,
    video: widget.video,
    browse: widget.browse,
    location: widget.location,
    hub: widget.hub,
    onOpenAsk: _openAskFromSettings,
    carVoice: carVoiceShared,
    notificationAccess: plat.isIOS ? PlatformNotificationAccess() : null,
    layout: widget.layout,
  );

  /// "Set up Cache" on Home: each line opens the screen the feature uses everywhere.
  late final SetupCache _setup = SetupCache(
    app: widget.app,
    weather: widget.hub.weather,
    sources: widget.sources,
    regions: widget.hub.regions,
    browse: widget.browse,
    chooseModel: (context) => openModels(context, widget.app),
    getArea: _getArea,
    turnOnWeather: (context) => turnOnWeather(context, _weatherTurnOn),
    addLibrary: (context) => showAddToLibrary(context, widget.browse),
    openGuide: (context, title) => openGuide(context, title: title),
    openWeatherSettings: (_) => _openWeatherSettings(),
  );

  /// "Get your area": the Regions sheet for where the phone is; without a position, the regions to search.
  void _getArea(BuildContext context) {
    final regions = widget.hub.regions;
    if (regions == null) {
      _say('Regions are not available on this device');
      return;
    }
    // A download that stopped (on iPhone, Cache was closed or put away while it ran) is carried on, not offered again.
    if (_setup.stoppedRegion case final stopped?) {
      unawaited(_carryOn(regions, stopped));
      return;
    }
    final here = _here;
    if (here != null) {
      showRegionsSheet(context, regions, lat: here.lat, lon: here.lon);
    } else {
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RegionsScreen(regions: regions, initialTab: 0, sharing: widget.hub.sharing)));
    }
  }

  Future<void> _carryOn(RegionsState regions, LocalRegion l) =>
      carryOnNow(ScaffoldMessenger.of(context), regions, l.id, name: l.name, again: l.phase == RegionPhase.failed);

  /// Home's search across Cache: one provider per module (Notebooks add theirs here).
  late final AppSearch _search = AppSearch([
    FirstAidSearchProvider((guide) => _firstAid.openGuide(context, guide)),
    // Places first: a server answers one core call at a time, and a library's meaning search can take seconds, so the place
    // search (milliseconds) goes ahead of it.
    PlacesSearchProvider(
      diagnostics: () => widget.recording?.currentRecorder,      backend: widget.nav.backend,
      canRead: () => widget.nav.coreStatus == null,
      near: () => _here,
      distance: widget.nav.fmt.distance,
      open: (p) {
        if (widget.nav.phase != NavPhase.browsing) {
          _say('Finish or end the route first');
          return;
        }
        widget.nav.select(p);
        _jumpToMaps(closePages: false);
      },
    ),
    LibrarySearchProvider(
      sources: widget.sources,
      openZim: (z) async {
        final id = widget.sources.idOf(z);
        if (id != null) _openSource(await widget.sources.zimMainPage(id));
      },
      openAddress: _openSource,
      // Words said in a video and passages of EPUB books open as their citations in Ask do.
      openVideo: _openVideo,
      openPassage: _openSource,
    ),
    LayersSearchProvider(
      maps: widget.maps,
      open: (l) {
        widget.maps.setOn(l.id, true);
        _jumpToMaps(closePages: false);
      },
    ),
    if (widget.notebooks case final nb?) ...[
      NotebooksSearchProvider(
        notebook: nb.notebook,
        openNotebook: (n) {
          _goModule(ModuleId.notebooks);
          Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: nb, notebookId: n.id)));
        },
        openEntry: (n, e) => openNotebookEntry(context, nb, n, e),
      ),
      NotebookPlacesSearchProvider(
        notebook: nb.notebook,
        here: () => switch (widget.location.fix) {
          final f? => (lat: f.lat, lon: f.lon),
          null => null,
        },
        distance: widget.nav.fmt.distance,
        open: (n, e) => openNotebookEntry(context, nb, n, e),
        savedByName: true,
      ),
    ],
  ], diagnostics: () => widget.recording?.currentRecorder);

  /// "Ask Cache instead" under a guide search that found nothing: the guide closes and Ask asks what was searched for.
  void _askFromGuide(String text) {
    Navigator.of(context).popUntil((r) => r.isFirst);
    askFromHome(text);
  }

  /// Enter in Home's search: a new chat that asks exactly what was typed.
  @visibleForTesting
  void askFromHome(String text) {
    if (!_askOn) return;
    if (_savedFirstQuestion == text) {
      final app = widget.app;
      final models = app.models.where((m) => !app.isUnsupported(m));
      final model = models.where((m) => m.fileName == app.chosenModelFile).firstOrNull ?? models.firstOrNull;
      if (model != null) {
        _askInNewChat(text, modelFile: model.fileName);
        return;
      }
    }
    _askInNewChat(text);
  }

  Future<bool> _setUpAskFromHome(String text) async {
    await _draftLoaded;
    if (!mounted) return false;
    final file = await AskModule(deps: _settingsDeps).modelForQuestion(context);
    if (!mounted || file == null || _module != null || _onModules) return false;
    try {
      _firstQuestionDraft.save(text);
      _savedFirstQuestion = text;
    } catch (_) {
      _say('Your question can only be kept while Cache is open.');
    }
    widget.layout.setOptionalOn(OptionalModule.ask, true);
    _askInNewChat(text, modelFile: file);
    return _module == ModuleId.ask;
  }

  /// Once the approved file is present, use the usual memory gate before sending.
  Future<void> _loadQuestionModel(_HeldAsk h) async {
    final file = h.modelFile;
    final app = widget.app;
    if (h.requestedLoad || file == null || app.loading != null || !app.models.any((e) => e.fileName == file)) return;
    h.requestedLoad = true;
    try {
      final selected = await app.useModelFile(file);
      if (!mounted || !identical(_held, h)) return;
      if (selected) await app.wake();
      if (!mounted || !identical(_held, h)) return;
      if (!selected || (!app.heldForMemory && app.active?.fileName != file && app.loading == null)) {
        _dropHeld();
        _say('The selected model could not be loaded. Your question is in Ask.');
        return;
      }
      _sendHeld();
    } catch (_) {
      if (mounted && identical(_held, h)) {
        _dropHeld();
        _say('The selected model could not be loaded. Your question is in Ask.');
      }
    }
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => SettingsScreen(deps: _settingsDeps)),
    );
  }

  /// A saved conversation was chosen in Settings: leave Settings and show Ask.
  void _openAskFromSettings() {
    Navigator.of(context).popUntil((r) => r.isFirst);
    _goModule(ModuleId.ask);
  }

  /// "Ask about this" on the Weather screen: a new chat that asks the question straight away, seeded with the item's live data.
  @visibleForTesting
  void askAbout(AskAbout about) {
    if (!_askOn) return;
    _askInNewChat(about.question, seed: about);
  }

  /// A new chat that asks [text] (with [seed], Ask about this) straight away. With no model loaded the chat cannot take it (a model
  /// file may be on the device while the model rests until Ask opens or Load is pressed), so it is held and sent once the model
  /// is loaded ([_sendHeld]). Opening Ask wakes the model. One request is held at most; a newer one replaces it.
  void _askInNewChat(String text, {AskAbout? seed, String? modelFile}) {
    final chat = widget.chat;
    _dropHeld();
    chat.newChat();
    _goModule(ModuleId.ask);
    if (chat.canSend && (modelFile == null || widget.app.active?.fileName == modelFile)) {
      if (_savedFirstQuestion == text) _discardFirstQuestion();
      unawaited(chat.send(text, seed: seed));
      return;
    }
    final h = _HeldAsk(text, seed, chat.chatEpoch, widget.app.loading != null, modelFile: modelFile);
    _held = h;
    if (modelFile != null) {
      if (widget.app.models.any((m) => m.fileName == modelFile)) {
        unawaited(_loadQuestionModel(h));
      } else {
        _questionDownloads = ModelDownloads.shared;
        _questionDownloads?.addListener(_onQuestionDownload);
        _onQuestionDownload();
      }
    }
  }

  /// The chat changed while a question is held: sent when the model is there; dropped when the person sent something else first
  /// or started another chat.
  void _sendHeld() {
    final h = _held;
    if (h == null) return;
    final chat = widget.chat;
    if (chat.chatEpoch != h.epoch || chat.messages.length != h.baseCount) {
      _dropHeld();
    } else if (chat.canSend && (h.modelFile == null || widget.app.active?.fileName == h.modelFile)) {
      _held = null;
      if (_savedFirstQuestion == h.text) _discardFirstQuestion();
      unawaited(chat.send(h.text, seed: h.seed));
    }
  }

  /// The gear in Ask's top bar: Ask settings.
  void _openAskSettings() {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => AssistantPage(deps: _settingsDeps)));
  }

  /// The gear on the map: Maps settings.
  void _openMapsSettings() {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => MapsPage(deps: _settingsDeps)));
  }

  void _openWeatherSettings() {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => WeatherPage(deps: _settingsDeps)));
  }

  void _sayIfMounted(String text) {
    if (mounted) _say(text);
  }

  void _say(String text) {
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(content: Text(text)));
  }

  /// A Home shortcut was tapped: open what it points at.
  void _openShortcut(Shortcut s) {
    switch (s.kind) {
      case ShortcutKind.module:
        final m = s.module;
        if (m != null) _goModule(m);
      case ShortcutKind.place:
        final p = s.place;
        if (p == null) return;
        if (widget.nav.phase != NavPhase.browsing) {
          _say('Finish or end the route first');
          return;
        }
        widget.nav.select(p);
        _jumpToMaps(closePages: false);
      case ShortcutKind.page:
        if (widget.sources.coreOpening || widget.sources.unavailable != null) {
          _goModule(ModuleId.library);
          return;
        }
        final address = s.address;
        final id = address == null ? null : zimIdOfAddress(address);
        final z = id == null ? null : widget.sources.zimById(id);
        if (address == null || z == null) {
          _say('That page is not on this device any more');
          return;
        }
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ZimReaderScreen(sources: widget.sources, zim: z, address: address, layout: widget.layout),
          ),
        );
      case ShortcutKind.chat:
        final id = s.chatId;
        if (id == null || widget.chat.store?.get(id) == null) {
          _say('That chat is gone');
          return;
        }
        widget.chat.openConversation(id);
        _goModule(ModuleId.ask);
      case ShortcutKind.notebook:
        _openNotebook(s);
    }
  }

  /// A notebook pin's Open: the entry in its editor (a log entry in its quick add sheet).
  void _openEntry(NbEntry e) {
    final deps = widget.notebooks;
    final book = deps?.notebook.notebook(e.notebookId);
    if (deps == null || book == null) return;
    openNotebookEntry(context, deps, book, e);
  }

  /// The map's ring menu: a new entry of [book] at a held spot.
  void _newEntryAt(Notebook book, NbPlace at) {
    final deps = widget.notebooks;
    if (deps != null) newNotebookEntryAt(context, deps, book, at);
  }

  /// A notebook's Home card: a log's opens its quick add over Home (tap, Save); any other opens the notebook. A notebook that
  /// was deleted drops its card.
  Future<void> _openNotebook(Shortcut s) async {
    final deps = widget.notebooks;
    final id = s.notebookId;
    if (deps == null || id == null) return;
    if (deps.notebook.loading || deps.notebook.error != null) {
      _goModule(ModuleId.notebooks);
      return;
    }
    await deps.notebook.start();
    final n = deps.notebook.notebook(id);
    if (!mounted) return;
    if (n == null) {
      widget.layout.removeShortcut(s);
      _say('That notebook is gone');
      return;
    }
    if (n.template == 'journal' && s.data['newEntry'] == true) {
      newNotebookEntryAt(context, deps, n);
      return;
    }
    if (n.isLog && s.data['log'] == true) {
      showQuickAdd(context, notebook: deps.notebook, log: n, places: deps.places, now: deps.now);
      return;
    }
    _goModule(ModuleId.notebooks);
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: deps, notebookId: id)));
  }

  /// "Turn on weather": the location, and the map's place search and saved places for "Choose a place instead".
  WeatherTurnOn get _weatherTurnOn => WeatherTurnOn(
    weather: widget.hub.weather,
    location: widget.location,
    searchPlaces: widget.nav.backend.available ? (q) async => (await widget.nav.backend.search(q, near: _here)).results : null,
    savePlace: (p) => widget.nav.backend.savePlace(name: p.name, lat: p.lat, lon: p.lon, label: p.address.isEmpty ? null : p.address),
  );

  GeoPoint? get _here => switch (widget.location.fix) {
    final f? => GeoPoint(f.lat, f.lon),
    null => null,
  };

  /// The Notebooks' deps with the repeater lists' map actions (a row opens Maps on its repeater).
  late final NotebookDeps? _notebookDeps = widget.notebooks?.withRepeaterActions(onShow: _showRepeater, onDirections: _repeaterDirections, onShowEntry: _showRepeaterEntry, fmt: widget.nav.fmt);

  /// A repeater list's row: Maps, on the repeater, with its card.
  void _showRepeater(Repeater r) {
    widget.notebooks?.userLayers?.showRepeater(r);
    _jumpToMaps();
  }

  /// "Show on map" on a repeater notebook's page: Maps, on the repeater, with its card (the same card a list's repeater had).
  void _showRepeaterEntry(NbEntry e, Notebook book) {
    if (e.place != null) _showRepeater(Repeater.fromNotebook(e, book));
  }

  /// Directions to a repeater (its row's menu): the way there on the map, as from its card.
  void _repeaterDirections(Repeater r) {
    if (!r.located) return;
    if (widget.nav.phase != NavPhase.browsing) {
      _say('Finish or end the route first');
      return;
    }
    _jumpToMaps();
    widget.nav.openDirections(MapPlace.pin(r.lat!, r.lon!, name: r.name));
  }

  /// "Open in notebook" on a repeater's card: its list notebook, at its row.
  void _openRepeaterList(Repeater r) {
    final deps = _notebookDeps;
    if (deps == null) return;
    if (deps.notebook.notebook(r.listId) != null) {
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: deps, notebookId: r.listId)));
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RepeaterListScreen(deps: deps, listId: r.listId, focusItem: r.item)));
  }

  /// A notebook from the map's layer sheet ("My layers", Show after Add from a file): the notebook over the map (Back returns).
  void _openNotebookOverMap(String id) {
    final deps = _notebookDeps;
    if (deps == null || !mounted) return;
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookScreen(deps: deps, notebookId: id)));
  }

  /// A repeater list from the map's layer sheet: the list over the map (Back returns).
  void _openListOverMap(String id) {
    final deps = _notebookDeps;
    if (deps == null || !mounted) return;
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RepeaterListScreen(deps: deps, listId: id)));
  }

  /// "Read about it" on a place card: the place's article in the phone's Wikipedia, in the Library's reader.
  late final PlaceAbout _about = LibraryPlaceAbout(
    sources: widget.sources,
    openReader: (z, address) => Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ZimReaderScreen(sources: widget.sources, zim: z, address: address, layout: widget.layout)),
    ),
    onGetWikipedia: () => showAddToLibrary(context, widget.browse),
    onOpenLibrary: () => _goModule(ModuleId.library),
  );

  /// What the CPR metronome remembers (its tick and buzz switches).
  final CprPrefs _cprPrefs = CprPrefs();

  FirstAidScreen get _firstAid => FirstAidScreen(prefs: _cprPrefs, diagnostics: () => widget.recording?.currentRecorder);

  Widget _coreFeature(String title, Widget Function() ready, {LibrariesState? libraries}) => ListenableBuilder(
    listenable: Listenable.merge([widget.sources, ?libraries]),
    builder: (context, _) {
      final sources = widget.sources;
      final opening = sources.coreOpening || libraries?.loading == true;
      final error = sources.unavailable != null ? '$title could not open' : libraries?.startupError;
      if (!opening && error == null) return ready();
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(opening ? 'Loading ${title.toLowerCase()}…' : error!),
              if (!opening && sources.unavailable != null)
                TextButton(onPressed: sources.retryCore, child: const Text('Try again')),
            ],
          ),
        ),
      );
    },
  );

  Widget _moduleScreen(ModuleId m) => switch (m) {
        ModuleId.ask => AskGate(
            app: widget.app,
            chat: widget.chat,
            heldQuestion: _heldText,
            onChooseModel: () => openModels(context, widget.app),
            onLeave: _goHome,
            ask: ({required bool readOnly, VoidCallback? onBack}) => AskScreen(app: widget.app, chat: widget.chat, location: widget.location, chatLocation: widget.chatLocation, onOpenSource: _openSource, onOpenPassage: _openSource, onOpenVideo: _openVideo, onOpenNavigation: _openNavigation, onOpenTarget: _openTarget, layout: widget.layout, readOnly: readOnly, onBack: onBack, held: _heldText, returned: _returnedText, onEditQuestion: _firstQuestionEdited, onHold: _holdTyped, onOpenSettings: _openAskSettings),
          ),
        ModuleId.library => _coreFeature('Library', () => BrowseScreen.inHub(browse: widget.browse, active: _module == ModuleId.library, layout: widget.layout, app: widget.app, hub: widget.hub), libraries: widget.browse.libraries),
        ModuleId.maps => MapsScreen(tracks: widget.tracks, paces: widget.paces, offerFirstArea: _offerFirstArea, location: widget.location, maps: widget.maps, nav: widget.nav, elevation: widget.elevation, drive: widget.phoneDrive, active: !_onModules && _module == ModuleId.maps, themeId: widget.app.theme, regions: widget.hub.regions, notebooks: widget.notebooks?.notebook, onOpenEntry: _openEntry, onNewEntryAt: _newEntryAt, userLayers: widget.notebooks?.userLayers, onOpenRepeaterList: _openRepeaterList, onOpenNotebook: _openNotebookOverMap, onOpenList: _openListOverMap, about: _about, onBackToJump: _jumpBack == null ? null : _backFromMaps, roadEvents: _roadEvents, groupsMap: widget.hub.groupsMap, onOpenSettings: _openMapsSettings),
        ModuleId.videos => VideosScreen(video: widget.video, zims: _zimVideos, sharing: widget.hub.sharing),
        ModuleId.groups => GroupsScreen(
          env: widget.hub.groups,
          openJoin: widget.hub.groups == null ? null : (context) => openGroupJoin(context, widget.hub.groups!, widget.layout),
        ),
        // "Ask about this" is not drawn with no model (hidden, not greyed: Modules is the one place that explains).
        ModuleId.weather => WeatherScreen(weather: widget.hub.weather, active: !_onModules && _module == ModuleId.weather, onAsk: _askOn ? askAbout : null, onOpenSettings: _openWeatherSettings, turnOn: _weatherTurnOn),
        ModuleId.discover => DiscoverScreen(discover: _discover),
        ModuleId.notebooks => widget.notebooks == null ? const Scaffold(body: Center(child: Text('Notebooks are not available on this device'))) : _coreFeature('Notebooks', () => NotebooksScreen(deps: _notebookDeps!)),
        ModuleId.firstAid => _firstAid,
        ModuleId.settings => SettingsScreen(deps: _settingsDeps),
      };

  Widget _home() => HomeScreen(
    layout: widget.layout,
    weather: widget.hub.weather,
    onOpenWeather: () => _goModule(ModuleId.weather),
    onOpenAlert: _openAlert,
    turnOn: _weatherTurnOn,
    setup: _setup,
    search: _search,
    searchSources: widget.sources,
    searchFor: _homeQuery,
    restoredQuestion: _restoredQuestion,
    onEditQuestion: _firstQuestionEdited,
    searchFootnote: pdfIndexShared == null
        ? null
        : PdfSearchNote(
            state: pdfIndexShared!,
            open: (z) => unawaited(showPdfPartSheet(context, pdfIndexShared!, z)),
          ),
    onAsk: askFromHome,
    askOn: _askOn,
    onSetUpAsk: _setUpAskFromHome,
    onOpenSettings: _openSettings,
    onOpenShortcut: _openShortcut,
    updates: _updates,
    onOpenWeatherSettings: _openWeatherSettings,
    discover: _discover,
    onOpenDiscover: () => openDiscover(context, _discover),
    carVoice: carVoiceShared,
  );

  @override
  Widget build(BuildContext context) {
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final layout = widget.layout;
    return ListenableBuilder(
      listenable: layout,
      builder: (context, _) {
        // With no model Ask is left out of the bar and the rail (its pin is kept), with no gap.
        final pinned = [for (final m in layout.pinned) if (m != ModuleId.ask || _askOn) m];
        // The bar: Home, the pinned modules, Modules. A module that is open but not pinned shows under Modules.
        final int selected;
        if (_onModules) {
          selected = pinned.length + 1;
        } else if (_module == null) {
          selected = 0;
        } else {
          final i = pinned.indexOf(_module!);
          selected = i < 0 ? pinned.length + 1 : i + 1;
        }
        final show = _onModules ? 1 : (_module == null ? 0 : 2 + ModuleId.values.indexOf(_module!));
        void go(int i) {
          if (i == 0) {
            _goHome();
          } else if (i == pinned.length + 1) {
            _goModules();
          } else {
            _goModule(pinned[i - 1]);
          }
        }

        final stack = IndexedStack(
          index: show,
          children: [
            _home(),
            ModulesScreen(layout: layout, app: widget.app, onOpen: _goModule, groups: widget.hub.groups),
            for (final m in ModuleId.values) _built.contains(m) ? _moduleScreen(m) : const SizedBox.shrink(),
          ],
        );
        // A regular window (640 wide and up, iPad and Android tablets, either way round): the same destinations in a rail on the
        // left, in the bar's order; a stable frame that stays with the keyboard open.
        // A tablet held sideways: the main destinations in a rail at the side, which slides away to give the page the whole
        // width (a menu button at the top left brings it back). Upright, the bottom bar, as on a phone.
        // A short window (a phone held sideways, 390 high) keeps the rail, which scrolls when its destinations do not fit.
        // Cache on Linux in a window 1024 wide or more: the desktop sidebar, whichever way round the window is.
        if (isLinuxDesktop(context)) {
          return ListenableBuilder(
            listenable: widget.app,
            builder: (context, _) => DesktopShell(
              atHome: !_onModules && _module == null,
              module: _onModules ? null : _module,
              askOn: _askOn,
              askDetail: _askOn ? null : askOffDetail(widget.app),
              hidden: {for (final m in ModuleId.values) if (!layout.moduleOn(m)) m},
              onHome: _goHome,
              onJoinGroup: widget.hub.groups == null ? null : () => openGroupJoin(context, widget.hub.groups!, layout),
              onModule: _goModule,
              onModuleOptions: (c, m) => ModulesScreen(layout: layout, app: widget.app, onOpen: _goModule).moduleOptions(c, m),
              child: stack,
            ),
          );
        }
        if (hasRailWidth(context) && !isPortrait(context)) {
          final hidden = _railHidden;
          final reduce = MediaQuery.disableAnimationsOf(context);
          final rail = SafeArea(
            right: false,
            child: LayoutBuilder(
              builder: (context, c) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: c.maxHeight),
                  child: IntrinsicHeight(
                    child: NavigationRail(
                    key: const ValueKey('nav-rail'),
                    minWidth: kRailWidth,
                    labelType: NavigationRailLabelType.all,
                    selectedIndex: selected,
                    onDestinationSelected: go,
                    destinations: [
                      const NavigationRailDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: Text('Home')),
                      for (final m in pinned) NavigationRailDestination(icon: Icon(m.icon), selectedIcon: Icon(m.selectedIcon), label: Text(m.label)),
                      const NavigationRailDestination(icon: Icon(Icons.apps_outlined), selectedIcon: Icon(Icons.apps), label: Text('Modules')),
                    ],
                    leading: IconButton(
                      key: const ValueKey('rail-hide'),
                      tooltip: 'Hide menu',
                      icon: const Icon(Icons.menu_open),
                      onPressed: () => _setRailHidden(true),
                    ),
                  ),
                  ),
                ),
              ),
            ),
          );
          return Scaffold(
            body: Row(
              children: [
                ClipRect(
                  child: AnimatedAlign(
                    duration: reduce ? Duration.zero : const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.centerRight,
                    widthFactor: hidden ? 0 : 1,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [rail, VerticalDivider(width: 1, thickness: 1, color: Theme.of(context).dividerColor.withValues(alpha: 0.3))],
                    ),
                  ),
                ),
                Expanded(
                  child: hidden
                      ? Stack(
                          children: [
                            // The pages' top bars make room for the menu button at the top left.
                            MediaQuery(
                              data: MediaQuery.of(context).copyWith(
                                padding: MediaQuery.paddingOf(context).copyWith(left: MediaQuery.paddingOf(context).left + 52),
                                viewPadding: MediaQuery.viewPaddingOf(context).copyWith(left: MediaQuery.viewPaddingOf(context).left + 52),
                              ),
                              child: stack,
                            ),
                            Positioned(
                              left: 4,
                              top: MediaQuery.paddingOf(context).top + 4,
                              child: Material(
                                color: Theme.of(context).colorScheme.surface,
                                shape: CircleBorder(side: BorderSide(color: Theme.of(context).dividerColor.withValues(alpha: 0.4))),
                                child: IconButton(
                                  key: const ValueKey('rail-show'),
                                  tooltip: 'Show menu',
                                  icon: const Icon(Icons.menu),
                                  onPressed: () => _setRailHidden(false),
                                ),
                              ),
                            ),
                          ],
                        )
                      : stack,
                ),
              ],
            ),
          );
        }
        return Scaffold(
          body: stack,
          bottomNavigationBar: keyboardOpen
              ? null
              : NavigationBar(
                  selectedIndex: selected,
                  onDestinationSelected: go,
                  destinations: [
                    const NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: 'Home'),
                    for (final m in pinned) NavigationDestination(icon: Icon(m.icon), selectedIcon: Icon(m.selectedIcon), label: m.label),
                    const NavigationDestination(icon: Icon(Icons.apps_outlined), selectedIcon: Icon(Icons.apps), label: 'Modules'),
                  ],
                ),
        );
      },
    );
  }
}
