import 'dart:async';

import 'package:flutter/material.dart';

import '../weather/first_forecast_timing.dart';

import '../brand.dart';
import '../sources/sources_state.dart';
import '../car/car_voice_access.dart';
import '../car/car_voice_card.dart';
import '../desktop/desktop.dart';
import '../desktop/shortcuts.dart' show homeSearchRequests;
import '../discover/discover_state.dart';
import '../discover/ui/home_card.dart';
import '../discover/ui/kit.dart' show DTile;
import '../layout/edit_home_screen.dart';
import '../layout/layout_state.dart';
import '../layout/modules.dart' show ModuleId, OptionalModule;
import '../models/search_model.dart' show SearchModel;
import '../platform.dart' as plat;
import '../search/app_search.dart';
import 'hold.dart';
import 'settings/widgets.dart' show GroupLabel;
import '../theme.dart';
import '../update/update_ui.dart';
import '../weather/background.dart' show kBackgroundEvery;
import '../weather/alert_policy.dart' show AlertFocus;
import '../weather/weather_state.dart';
import '../weather/words.dart' show lineStart, unbroken;
import 'setup_card.dart';
import 'weather_turn_on.dart';
import '../layout/adaptive.dart' show showFittedSheet, ContentWidth, isShort, kRegularWidth;

/// Home: the blocks the person chose, in the order they chose (Set up Cache while it is not done, the search box, Weather and alerts,
/// Shortcuts by default), a gear for Settings at the top right, and "Edit Home" at the bottom. The search box searches all of Cache;
/// Enter searches and only the labelled Ask action sends a question. First use can approve a model here.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.layout,
    required this.onAsk,
    required this.onOpenSettings,
    required this.onOpenShortcut,
    this.search,
    this.searchSources,
    this.searchFootnote,
    this.weather,
    this.onOpenWeather,
    this.onOpenAlert,
    this.turnOn,
    this.setup,
    this.updates,
    this.onOpenWeatherSettings,
    this.askOn = true,
    this.onSetUpAsk,
    this.discover,
    this.onOpenDiscover,
    this.searchFor,
    this.restoredQuestion,
    this.onEditQuestion,
    this.carVoice,
  });

  /// Voice search from the car: its one-time card is shown at the top of Home while [CarVoiceAccess.showCard]; null leaves it out.
  final CarVoiceAccess? carVoice;

  /// A search asked for from elsewhere (a step line in Ask): the box takes the words and searches them once, then the value goes
  /// back to null.
  final ValueNotifier<String?>? searchFor;

  /// Restore unsent words without submitting them to search or to Ask.
  final ValueNotifier<String?>? restoredQuestion;
  final VoidCallback? onEditQuestion;

  /// Discover: once its first run is done, its card takes the Set up card's place (the same Home block); null keeps Set up Cache.
  final DiscoverState? discover;

  /// Opens Discover from its card.
  final VoidCallback? onOpenDiscover;

  /// Ask is available (a chat model is on this device). False: search only.
  final bool askOn;

  /// Returns true once the question has reached Ask. Cancelling leaves the search intact.
  final Future<bool> Function(String text)? onSetUpAsk;

  /// "Turn on" on the Weather card when every source is off: Settings > Weather and alerts.
  final VoidCallback? onOpenWeatherSettings;

  /// The iPhone's "New version available" banner at the top; null leaves it out.
  final AppUpdates? updates;

  /// The "Set up Cache" block; null leaves it out.
  final SetupCache? setup;

  /// "Turn on weather" on the Weather and alerts card while weather is not set up (and Set up Cache is not showing it).
  final WeatherTurnOn? turnOn;

  /// Feeds the Weather and alerts card; without it the card says "Not set up yet".
  final WeatherState? weather;
  final VoidCallback? onOpenWeather;
  final ValueChanged<AlertFocus>? onOpenAlert;

  /// Searches every module as the person types; null searches nothing (the Ask row stays).
  final AppSearch? search;
  final SourcesState? searchSources;

  /// One quiet line at the very bottom of the results, under the list, never above it (libraries whose PDFs are not searchable
  /// yet); null shows none.
  final Widget? searchFootnote;

  final LayoutState layout;

  /// Starts a new chat with exactly what was typed.
  final void Function(String text) onAsk;
  final VoidCallback onOpenSettings;
  final void Function(Shortcut) onOpenShortcut;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  Timer? _debounce;
  List<AppSearchResult>? _results;
  int _generation = 0;

  /// True while a module is still searching: Home then shows what has arrived, with a thin bar, and not "Nothing found".
  bool _searching = false;
  String? _searchStatus;

  LayoutState get layout => widget.layout;

  @override
  void initState() {
    super.initState();
    _searchStatus = _currentSearchStatus;
    widget.searchSources?.addListener(_searchAvailability);
    homeSearchRequests.addListener(_focusSearch);
    widget.searchFor?.addListener(_searchForRequested);
    widget.restoredQuestion?.addListener(_restoreQuestion);
    if (widget.restoredQuestion?.value != null) WidgetsBinding.instance.addPostFrameCallback((_) => _restoreQuestion());
    if (widget.searchFor?.value != null) WidgetsBinding.instance.addPostFrameCallback((_) => _searchForRequested());
    // The cursor is in the search box: the search model loads ahead of the first search.
    _focus.addListener(() {
      if (_focus.hasFocus) SearchModel.aboutToSearch();
    });
  }

  String? get _currentSearchStatus {
    final sources = widget.searchSources;
    if (sources?.coreOpening == true) return 'Loading places and library search…';
    if (sources?.unavailable != null) return 'Places and library search could not open';
    return null;
  }

  void _searchAvailability() {
    final status = _currentSearchStatus;
    if (status == _searchStatus) return;
    final text = _query.text;
    setState(() => _searchStatus = status);
    if (text.trim().isNotEmpty) _changed(text);
  }

  /// The "/" key on the Linux desktop: the search box has the focus once Home is the page shown.
  void _focusSearch() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) _focus.requestFocus();
  });

  /// The words another screen asked Home to search: typed into the box and searched now.
  void _searchForRequested() {
    final text = widget.searchFor?.value;
    if (text == null || !mounted) return;
    widget.searchFor!.value = null;
    _query.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _submit(text);
  }

  void _restoreQuestion() {
    final text = widget.restoredQuestion?.value;
    if (!mounted || text == null) return;
    widget.restoredQuestion!.value = null;
    if (_query.text.isNotEmpty && _query.text != text) return;
    _debounce?.cancel();
    setState(() {
      _generation++;
      _searching = false;
      _results = null;
      _query.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    });
  }

  @override
  void dispose() {
    widget.searchSources?.removeListener(_searchAvailability);
    widget.searchFor?.removeListener(_searchForRequested);
    widget.restoredQuestion?.removeListener(_restoreQuestion);
    homeSearchRequests.removeListener(_focusSearch);
    _debounce?.cancel();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _editHome(BuildContext context) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => EditHomeScreen(layout: layout)));
  }

  void _changed(String text) {
    _debounce?.cancel();
    final gen = ++_generation;
    setState(() {
      _results = null;
      _searching = false;
    });
    if (text.trim().isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 250), () => _run(text, gen));
  }

  /// One search: each module's results show as they arrive (a slow module does not hide a fast one's); the search is over when
  /// every module has answered or run out of time.
  Future<void> _run(String text, int gen) async {
    final search = widget.search;
    if (search == null) {
      setState(() => _results = const []);
      return;
    }
    setState(() => _searching = true);
    final found = await search.search(text, onPartial: (soFar) {
      if (mounted && gen == _generation) setState(() => _results = soFar);
    });
    if (mounted && gen == _generation) {
      setState(() {
        _results = found;
        _searching = false;
      });
    }
  }

  void _clear({bool discardDraft = true}) {
    if (discardDraft) widget.onEditQuestion?.call();
    _query.clear();
    _focus.unfocus();
    _changed('');
  }

  /// Enter in the search box: the search runs now (not after the typing pause) and the keyboard closes; the text and the results
  /// stay.
  void _submit(String text) {
    _focus.unfocus();
    _debounce?.cancel();
    final gen = ++_generation;
    if (text.trim().isEmpty) {
      setState(() {
        _results = null;
        _searching = false;
      });
      return;
    }
    unawaited(_run(text, gen));
  }

  void _ask() {
    final text = _query.text.trim();
    if (text.isEmpty || !widget.askOn) return;
    _clear(discardDraft: false);
    widget.onAsk(text);
  }

  bool _choosingModel = false;

  Future<void> _setUpAsk() async {
    final text = _query.text.trim();
    final start = widget.onSetUpAsk;
    if (_choosingModel || text.isEmpty || start == null) return;
    setState(() => _choosingModel = true);
    try {
      final accepted = await start(text);
      if (mounted && accepted && _query.text.trim() == text) _clear(discardDraft: false);
    } finally {
      if (mounted) setState(() => _choosingModel = false);
    }
  }

  void _open(AppSearchResult r) {
    _clear();
    r.open();
  }

  /// Discover's card is in the Set up card's place.
  final _askKey = GlobalKey(debugLabel: 'home-ask');

  bool get _discoverCard => widget.discover?.firstRunDone ?? false;

  /// "Hide" on Set up Cache (or Discover, in its place): the block is switched off (Edit Home switches it on again), with Undo.
  void _hideSetup() {
    widget.layout.setBlockOn(HomeBlock.setup, false);
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      key: const ValueKey('setup-hidden'),
      content: Text('${_discoverCard ? 'Discover' : 'Set up Cache'} hidden. Bring it back in Edit Home.'),
      action: SnackBarAction(label: 'Undo', onPressed: () => widget.layout.setBlockOn(HomeBlock.setup, true)),
    ));
  }

  /// The one-time card that asks whether to allow voice search from the car (iPhone, after a car was connected). Nothing when it
  /// is not due; null [HomeScreen.carVoice] draws nothing at all.
  Widget _carVoiceCard({required bool typing}) {
    final access = widget.carVoice;
    if (access == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: access,
      builder: (context, _) => typing || !access.showCard
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: CarVoiceCard(onAllow: () => unawaited(access.allowFromCard()), onNotNow: access.dismissCard),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final typing = _query.text.trim().isNotEmpty;
    final desktop = DesktopMetrics.of(context);
    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        // The wide desktop's sidebar carries the wordmark, so the bar says where we are; the rail has none, so the bar keeps it.
        title: isLinuxWide(context) ? const Text('Home') : const BrandWordmark(height: 30),
        // On the Linux desktop Settings has its place in the sidebar, and Edit Home is the page's one action, here.
        actions: [
          if (desktop != null)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: TextButton(
                key: const ValueKey('edit-home'),
                onPressed: () => _editHome(context),
                child: const Text('Edit Home', style: TextStyle(fontSize: 15)),
              ),
            ),
          if (desktop == null)
            IconButton(
              key: const ValueKey('home-settings'),
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined),
              onPressed: widget.onOpenSettings,
            ),
        ],
      ),
      body: ListenableBuilder(
        listenable: layout,
        builder: (context, _) {
          final blocks = layout.visibleBlocks;
          final setupShown = widget.setup != null && blocks.contains(HomeBlock.setup) && !_discoverCard;
          Widget block(HomeBlock b) => switch (b) {
            HomeBlock.setup => widget.discover == null
                ? (widget.setup == null ? const SizedBox.shrink() : SetupCard(setup: widget.setup!, onHide: _hideSetup))
                : ListenableBuilder(
                    listenable: widget.discover!,
                    builder: (context, _) => _discoverCard
                        ? DiscoverCard(discover: widget.discover!, onOpen: widget.onOpenDiscover ?? () {}, onHide: _hideSetup)
                        : widget.setup == null
                        ? const SizedBox.shrink()
                        : SetupCard(setup: widget.setup!, onHide: _hideSetup),
                  ),
            // The search box keeps its state (focus, keyboard) when the page goes from two columns to one as typing starts.
            HomeBlock.ask => KeyedSubtree(
              key: _askKey,
              child: Padding(key: const ValueKey('home-ask-block'), padding: const EdgeInsets.only(bottom: 12), child: _searchBox(k)),
            ),
            HomeBlock.weather => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _WeatherCard(weather: widget.weather, onTap: widget.onOpenWeather, onOpenAlert: widget.onOpenAlert, turnOn: setupShown ? null : widget.turnOn, onOpenSettings: widget.onOpenWeatherSettings),
            ),
            HomeBlock.shortcuts => Padding(padding: const EdgeInsets.only(bottom: 12), child: _shortcuts(context, k)),
          };
          final editHome = Align(
            alignment: Alignment.center,
            child: TextButton(
              key: const ValueKey('edit-home'),
              onPressed: () => _editHome(context),
              child: const Text('Edit Home', style: TextStyle(fontSize: 15)),
            ),
          );
          return LayoutBuilder(builder: (context, cts) {
            // The desktop dashboard: left-aligned under the bar, at most 1040 wide, on the page gutter.
            final padding = desktop != null
                ? EdgeInsets.fromLTRB(desktop.gutter, 24, (cts.maxWidth - desktop.gutter - 1040).clamp(desktop.gutter, double.infinity).toDouble(), 24)
                : ContentWidth.padFor(cts.maxWidth, min: 16).copyWith(top: 8, bottom: 24);
            // A short, wide window (a phone held sideways): two columns, so the first screen shows the search box and the weather
            // on the left and the Set up card and the shortcuts on the right, instead of one column a few rows of which show.
            if (!typing && (desktop != null || (isShort(context) && cts.maxWidth - padding.horizontal >= kHomeTwoColumnMinWidth))) {
              const right = {HomeBlock.setup, HomeBlock.shortcuts};
              return ListView(
                key: const ValueKey('home-two-columns'),
                padding: padding,
                children: [
                  _carVoiceCard(typing: false),
                  if (widget.updates != null) UpdateBanner(updates: widget.updates!),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: desktop != null ? 3 : 1, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [for (final b in blocks) if (!right.contains(b)) block(b)])),
                      SizedBox(width: desktop != null ? 24 : 16),
                      Expanded(flex: desktop != null ? 2 : 1, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [for (final b in blocks) if (right.contains(b)) block(b)])),
                    ],
                  ),
                  if (desktop == null) editHome,
                ],
              );
            }
            return ListView(
              padding: padding,
              children: [
                // The voice search card from the car: the first thing on Home, and a slot that stays while typing (empty) for the
                // same reason as the banner's.
                _carVoiceCard(typing: typing),
                // The banner's slot stays while typing (empty), so the children below keep their places: dropping it shifted the
                // search box one place up, which made a new text field and closed the keyboard at the first letter typed.
                if (widget.updates != null) typing ? const SizedBox.shrink() : UpdateBanner(updates: widget.updates!),
                for (final b in blocks)
                  if (typing && b != HomeBlock.ask) const SizedBox.shrink() else block(b),
                if (typing) _resultList(k),
                if (!typing && desktop == null) editHome,
              ],
            );
          });
        },
      ),
    );
  }

  Widget _searchBox(CacheTokens k) => TextField(
    key: const ValueKey('home-search'),
    controller: _query,
    focusNode: _focus,
    onChanged: (text) {
      widget.onEditQuestion?.call();
      _changed(text);
    },
    // Enter searches (owner, 2026-11-13): the results, which show as you type, are found at once and the keyboard closes so all
    // of them can be seen. It never asks Cache: asking is the "Ask Cache" row of the results, or Ask itself.
    onSubmitted: _submit,
    textInputAction: TextInputAction.search,
    style: TextStyle(fontSize: 15, color: k.text),
    decoration: InputDecoration(
      hintText: widget.askOn ? 'Search Cache or ask anything' : 'Search Cache',
      hintStyle: TextStyle(color: k.secondary),
      prefixIcon: Icon(Icons.search, color: k.secondary),
      suffixIcon: _query.text.isEmpty ? null : IconButton(tooltip: 'Clear', icon: const Icon(Icons.close), onPressed: _clear),
      filled: true,
      fillColor: k.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(kControlRadius), borderSide: BorderSide.none),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(kControlRadius), borderSide: BorderSide(color: k.accent, width: 1.5)),
    ),
  );

  /// The results: "Ask Cache: " and exactly what was typed first, then what every module found, best first, or "Nothing found".
  Widget _resultList(CacheTokens k) {
    final text = _query.text.trim();
    final results = _results;
    Widget row({Key? key, required IconData icon, required Widget title, String? second, Widget? trailing, VoidCallback? onTap}) => Material(
      key: key,
      color: k.surface,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(icon, size: 20, color: k.secondary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      title,
                      if (second != null && second.isNotEmpty)
                        Text(second, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: k.secondary)),
                    ],
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
        ),
      ),
    );
    final list = ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.askOn)
            row(
              key: const ValueKey('search-ask'),
              icon: Icons.subdirectory_arrow_left,
              title: Text.rich(
                TextSpan(children: [
                  TextSpan(text: 'Ask Cache:', style: TextStyle(color: k.accent)),
                  TextSpan(text: ' $text', style: TextStyle(color: k.accent, fontStyle: FontStyle.italic)),
                ]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14),
              ),
              onTap: _ask,
            ),
          if (!widget.askOn && widget.onSetUpAsk != null)
            row(
              key: const ValueKey('search-setup-ask'),
              icon: Icons.chat_bubble_outline,
              title: Text(plat.isWeb ? 'Ask on this server' : 'Ask on this device', style: TextStyle(color: k.accent)),
              onTap: _choosingModel ? null : _setUpAsk,
            ),
          if (_searchStatus case final status?)
            row(key: const ValueKey('home-search-startup'), icon: Icons.search, title: Text(status))
          else if (_searching && (results == null || results.isEmpty))
            const SizedBox.shrink()
          else if (results != null && results.isEmpty)
            row(
              key: const ValueKey('search-nothing'),
              icon: Icons.search_off,
              title: Text(widget.askOn ? 'Nothing found' : 'Nothing found on this device.', style: TextStyle(fontSize: 14, color: k.secondary)),
            ),
          for (final r in results ?? const <AppSearchResult>[]) ...[
            const SizedBox(height: 1),
            row(
              icon: r.icon,
              title: Text(r.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: k.text)),
              second: [r.module, if (r.detail.isNotEmpty) r.detail].join(' · '),
              onTap: () => _open(r),
            ),
          ],
          if (_searching)
            LinearProgressIndicator(key: const ValueKey('search-searching'), minHeight: 2, color: k.accent, backgroundColor: k.surface),
        ],
      ),
    );
    final note = widget.searchFootnote;
    if (note == null || results == null || _searchStatus != null) return list;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [list, note]);
  }

  Widget _shortcuts(BuildContext context, CacheTokens k) {
    // A shortcut to the Ask module is not drawn while there is no model (a chat's shortcut stays: it opens read-only).
    // A module that is switched off (Settings > More modules) shows no shortcut; neither does a chat while Ask is off.
    final items = [
      for (final s in layout.shortcuts)
        if ((widget.askOn || s.module != ModuleId.ask) && (s.module == null || layout.moduleOn(s.module!)) && (s.kind != ShortcutKind.chat || layout.optionalOn(OptionalModule.ask))) s,
    ];
    final size = MediaQuery.sizeOf(context);
    final tall = size.width >= kRegularWidth && size.height >= kHomeTallHeight;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const GroupLabel('Shortcuts'),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              'Nothing here yet. Use "Add to Home" on a module, a place on the map, a Library page, a chat or a notebook.',
              style: TextStyle(fontSize: 13, color: k.secondary),
            ),
          )
        else
          GridView(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            // Two across on a phone, three on a wider page (the page keeps to the content width); a tall window (a tablet held
            // upright) has larger cards, with larger tiles, so Home is not a strip at the top of the screen.
            gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 240,
              mainAxisSpacing: tall ? 14 : 10,
              crossAxisSpacing: tall ? 14 : 10,
              mainAxisExtent: tall ? 150 : 96,
            ),
            children: [
              for (final s in items)
                ShortcutCard(
                  key: ValueKey('shortcut-${s.key}'),
                  shortcut: s,
                  large: tall,
                  onTap: () => widget.onOpenShortcut(s),
                  onLongPress: () => _manage(context, s),
                ),
            ],
          ),
      ],
    );
  }

  /// Long press on a card: remove it, or move it earlier or later.
  Future<void> _manage(BuildContext context, Shortcut s) async {
    final i = layout.shortcuts.indexWhere((x) => x.key == s.key);
    final last = layout.shortcuts.length - 1;
    final choice = await showFittedSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: ctx.t.text)),
              ),
            ),
            if (i > 0)
              ListTile(minTileHeight: 56, leading: Icon(Icons.arrow_back, color: ctx.t.text), title: const Text('Move earlier', style: TextStyle(fontSize: 18)), onTap: () => Navigator.pop(ctx, 'earlier')),
            if (i >= 0 && i < last)
              ListTile(minTileHeight: 56, leading: Icon(Icons.arrow_forward, color: ctx.t.text), title: const Text('Move later', style: TextStyle(fontSize: 18)), onTap: () => Navigator.pop(ctx, 'later')),
            ListTile(
              minTileHeight: 56,
              leading: Icon(Icons.delete_outline, color: ctx.t.emergency),
              title: Text('Remove from Home', style: TextStyle(fontSize: 18, color: ctx.t.emergency)),
              onTap: () => Navigator.pop(ctx, 'remove'),
            ),
          ],
        ),
      ),
    );
    switch (choice) {
      case 'earlier':
        layout.nudgeShortcut(s, -1);
      case 'later':
        layout.nudgeShortcut(s, 1);
      case 'remove':
        layout.removeShortcut(s);
    }
  }
}

/// The narrowest content that Home splits into two columns on a short window (two of about 300).
const double kHomeTwoColumnMinWidth = 600;

/// From this window height (a tablet held upright, 1180 or 1366 high) Home's shortcut cards are larger.
const double kHomeTallHeight = 1000;

/// A shortcut card: the module's painted tile (or an icon for the rest), the name and what it is.
class ShortcutCard extends StatelessWidget {
  const ShortcutCard({super.key, required this.shortcut, required this.onTap, required this.onLongPress, this.large = false});

  final Shortcut shortcut;

  /// The larger card of a tall window: a 56 tile and the name in larger type.
  final bool large;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final s = shortcut;
    final double a = large ? 56 : 32;
    final Widget art = switch (s.kind) {
      ShortcutKind.module => s.module!.tile == null
          ? DTile(s.module!.icon, size: a)
          : BrandTileImage(s.module!.tile!, size: a),
      ShortcutKind.chat => BrandTileImage(BrandTile.chat, size: a),
      ShortcutKind.page => BrandTileImage(BrandTile.library, size: a),
      ShortcutKind.place => SizedBox(height: a, width: a, child: Icon(Icons.place_outlined, size: a * 0.8, color: k.accent)),
      ShortcutKind.notebook => BrandTileImage(BrandTile.journal, size: a),
    };
    return Holdable(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        onHold: onLongPress,
        holdLabel: 'Move or remove',
        child: Padding(
          padding: EdgeInsets.all(large ? 16 : 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              art,
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: large ? 18 : 15, fontWeight: FontWeight.w600, color: k.text)),
                  if (s.subtitle.isNotEmpty)
                    Text(s.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: large ? 14 : 12, color: k.secondary)),
                ],
              ),
            ],
          ),
        ),
    );
  }
}

/// The conditions and the day's high and low as the Weather card's line starts: "Rain · High 61 °F, low 42 °F" (the source
/// writes "rain"; the line starts with a capital). When they are a forecast period's and not a reading taken now, the period's
/// own label comes first, as the Weather screen lists it: "Wed Nov 11 · Rain · High 61 °F, low 42 °F".
///
/// The high and the low are each one piece ([unbroken]: "High 61 °F", "low 42 °F"), so where the card gives the line two lines
/// it breaks between its parts. It used to break inside one and leave "°F" alone on the second line.
String homeConditionsLine(HomeWeather h) {
  final line = lineStart([
    if (h.conditions != null) h.conditions!,
    if (h.high != null && h.low != null) '${unbroken('High ${h.high}')}, ${unbroken('low ${h.low}')}',
  ].join(' · '));
  return h.period == null || line.isEmpty ? line : '${h.period} · $line';
}

/// The one Weather and alerts card: a weather icon and the temperature in large type, the conditions and the day's high and low, and
/// below them each warning (a red triangle) and fire (a flame) near the place, with one line of detail. With nothing active it
/// says so beside a tick, never in words alone.
class _WeatherCard extends StatefulWidget {
  const _WeatherCard({required this.weather, this.onTap, this.onOpenAlert, this.turnOn, this.onOpenSettings});

  /// "Turn on" when every source is off.
  final VoidCallback? onOpenSettings;

  final WeatherState? weather;
  final VoidCallback? onTap;
  final ValueChanged<AlertFocus>? onOpenAlert;

  /// Shown as "Turn on weather" while weather is not set up.
  final WeatherTurnOn? turnOn;

  @override
  State<_WeatherCard> createState() => _WeatherCardState();
}

class _WeatherCardState extends State<_WeatherCard> {
  FirstForecastTiming? _timing;
  Future<(HomeWeather, bool)>? _readingWeather;
  (WeatherState, int, String?, bool)? _weatherReadKey;
  WeatherState? get weather => widget.weather;
  VoidCallback? get onTap => widget.onTap;
  WeatherTurnOn? get turnOn => widget.turnOn;
  VoidCallback? get onOpenSettings => widget.onOpenSettings;

  @override
  void initState() {
    super.initState();
    final w = weather;
    if (w != null) _timing = FirstForecastTiming('home', w.clockNow);
    // The card is shown: an update that is due runs (due-checked, so cheap); the card's own lines show it.
    // (after this build: it tells its listeners, which must not happen while a frame is built)
    if (weather != null) unawaited(Future.microtask(() => weather!.updateIfDue(kBackgroundEvery)));
  }

  Future<(HomeWeather, bool)> _read(WeatherState w) async => (await w.homeCard(), turnOn != null && await w.needsTurnOn());

  Future<(HomeWeather, bool)> _readOnce(WeatherState w) {
    final key = (w, w.readRevision, w.homePlaceNow()?.key, turnOn != null);
    if (_weatherReadKey != key) {
      _weatherReadKey = key;
      _readingWeather = _read(w);
    }
    return _readingWeather!;
  }

  @override
  Widget build(BuildContext context) {
    final w = weather;
    if (w == null) return _frame(context, const HomeWeather(message: 'Not set up yet'), null);
    final t = turnOn;
    return ListenableBuilder(
      listenable: w,
      builder: (context, _) => FutureBuilder<(HomeWeather, bool)>(
        future: _readOnce(w),
        builder: (context, snap) {
          // Until the core answers: what was last shown for the place, at once (build 46: 13-20 s of "…" at start).
          // The last card stays while the next one is awaited, and that can be hours after it was made (the app left in
          // memory overnight): it is worked out again for the time it is shown, so last night's reading is not this
          // morning's.
          final previous = snap.data?.$1;
          final chosen = w.homePlaceNow();
          final answered = previous?.answer?.place;
          final earlier = chosen?.id == answered?.id && chosen?.key == answered?.key ? previous : null;
          final h = w.homeCardNow() ?? (earlier == null
              ? HomeWeather(message: w.firstForecastStatus)
              : w.homeCardAsOfNow(earlier));
          (_timing ??= FirstForecastTiming('home', w.clockNow)).shown(
            local: w.started,
            useful: h.temperature != null || h.conditions != null || h.high != null || h.low != null,
            fetchedAt: h.forecastFetchedAt,
          );
          final Widget? action;
          if (h.hereOff) {
            // The one state where weather does not work: one tap watches the location again, right here.
            action = Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(key: const ValueKey('weather-watch-here'), onPressed: () => unawaited(w.watchHereAgain()), child: const Text('Watch my location')),
            );
          } else if (h.off && onOpenSettings != null) {
            action = Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(key: const ValueKey('weather-off-turn-on'), onPressed: onOpenSettings, child: const Text('Turn on')),
            );
          } else if (w.waitingForPosition) {
            // The position is not known yet: without the location permission one tap asks for it; with it, the fix is on its way.
            action = t != null && t.lacksLocationPermission
                ? Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton(key: const ValueKey('weather-use-location'), onPressed: () => unawaited(useMyLocation(context, t)), child: const Text('Use my location')),
                  )
                : null;
          } else {
            action = t != null && snap.data?.$2 == true ? WeatherTurnOnButtons(turnOn: t, secondary: false) : null;
          }
          return _frame(context, h, action);
        },
      ),
    );
  }

  Widget _frame(BuildContext context, HomeWeather h, Widget? action) {
    final k = context.t;
    final small = TextStyle(fontSize: 12, color: k.secondary);
    final Widget top;
    if (h.message != null) {
      top = Row(
        children: [
          Icon(Icons.wb_cloudy_outlined, size: 30, color: k.secondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Weather and alerts', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: k.text)),
                Text(h.message!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
              ],
            ),
          ),
        ],
      );
    } else {
      final cond = homeConditionsLine(h);
      final where = [
        h.place,
        if (h.expired) 'forecast expired, needs a connection' else if (h.forecastMissing) 'no forecast yet' else ?h.age,
      ].join(' · ');
      top = Row(
        children: [
          Icon(weatherIcon(h.conditions), size: 34, color: k.text),
          const SizedBox(width: 10),
          if (h.temperature != null) ...[
            Text(h.temperature!, key: const ValueKey('home-temperature'), style: TextStyle(fontSize: 30, fontWeight: FontWeight.w300, color: k.text, height: 1.1)),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // two lines: at a phone's width the day's high and low were cut off beside a temperature ("… low 31 …"); the
                // line breaks between its parts (homeConditionsLine)
                if (cond.isNotEmpty) Text(cond, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: k.text)),
                Text(where, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
              ],
            ),
          ),
        ],
      );
    }
    // The desktop puts the button at the end of the title row instead of a full-width bar under it.
    final trailing = isLinuxDesktop(context) && action != null;
    return InkWell(
      key: const ValueKey('home-weather'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(16)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (trailing) Row(children: [Expanded(child: top), const SizedBox(width: 16), SizedBox(width: 180, child: action)]) else top,
            if (h.message == null && h.alerts.isNotEmpty)
              for (final a in h.alerts.take(4))
                InkWell(
                  onTap: widget.onOpenAlert == null ? null : () => widget.onOpenAlert!(a.focus),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Icon(a.fire ? Icons.local_fire_department : Icons.warning_rounded, size: 22, color: a.fire ? k.warning : k.emergency),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(a.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: a.fire ? k.text : k.emergency)),
                              if (a.detail.isNotEmpty) Text(a.detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                )
            else if (h.message == null && h.alertsKnown)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    // A check too old to speak for now is not a tick: the mark the Weather screen has for the same state.
                    if (h.alertsExpired)
                      Icon(Icons.warning_amber_rounded, key: const ValueKey('home-alerts-expired'), size: 18, color: k.warning)
                    else
                      Icon(Icons.check_circle_outline, size: 18, color: k.ok),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        [h.alertsExpired ? 'No alerts known, data expired' : 'No alerts nearby', ?(h.alertsExpired ? null : h.checked)].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: small,
                      ),
                    ),
                  ],
                ),
              ),
            if (h.alerts.length > 4) Padding(padding: const EdgeInsets.only(top: 6), child: Text('${h.alerts.length - 4} more in Weather', style: small)),
            if (action != null && !trailing) ...[const SizedBox(height: 10), action],
          ],
        ),
      ),
    );
  }
}

/// The weather icon for a forecast's conditions as the source words them ("Partly cloudy", "Light rain").
IconData weatherIcon(String? conditions) {
  final c = (conditions ?? '').toLowerCase();
  if (c.contains('thunder')) return Icons.thunderstorm_outlined;
  if (c.contains('snow') || c.contains('sleet') || c.contains('ice')) return Icons.ac_unit;
  if (c.contains('rain') || c.contains('drizzle') || c.contains('shower')) return Icons.umbrella_outlined;
  if (c.contains('fog') || c.contains('mist') || c.contains('haze') || c.contains('smoke')) return Icons.foggy;
  if (c.contains('partly') || c.contains('mostly')) return Icons.wb_cloudy_outlined;
  if (c.contains('cloud') || c.contains('overcast')) return Icons.cloud_outlined;
  if (c.contains('clear') || c.contains('sun') || c.contains('fair')) return Icons.wb_sunny_outlined;
  return Icons.wb_cloudy_outlined;
}
