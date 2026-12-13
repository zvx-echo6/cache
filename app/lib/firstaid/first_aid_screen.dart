// First aid tools, guides and the CPR session view.

import 'dart:math' as math;
import 'package:cache_search/diagnostics.dart' show DiagnosticRecorderGetter;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../linux_ui.dart';
import '../net/web_link.dart';
import '../platform/app_log.dart';
import '../platform/screen_awake.dart';
import '../theme.dart';
import 'cpr_feedback_factory.dart';
import 'cpr_metronome.dart';
import 'cpr_prefs.dart';
import 'emergency_number.dart';
import 'first_aid_guides.dart';
import 'first_aid_layout.dart';
import 'tccc_screen.dart';
import 'tccc_store.dart';

/// WORDING (the reminder the owner approved, shown before the metronome starts).
const String kCprReminder = 'Push hard and fast in the center of the chest, 5–6 cm (2–2.4 in) deep. Let the chest come all the way back up.';

/// The source the guidance is taken from: its credit line (the wording MedlinePlus asks for) and the page it links to.
const String kFirstAidSourceText = 'Source: MedlinePlus, National Library of Medicine';
const String kFirstAidSourceUrl = 'https://medlineplus.gov/cpr.html';

/// The module's home: the tools First aid has.
class FirstAidScreen extends StatelessWidget {
  const FirstAidScreen({super.key, required this.prefs, this.feedback, this.canCall, this.openDialer, this.diagnostics});

  final CprPrefs prefs;
  final DiagnosticRecorderGetter? diagnostics;

  /// How the metronome makes its tick and buzz (the current platform by default).
  final CprFeedback? feedback;

  /// Whether the Call button is drawn (a phone has a dialer; null: ask the platform).
  final bool? canCall;

  /// How the dialer opens (a test gives its own).
  final Future<bool> Function()? openDialer;

  void _openCpr(BuildContext context) => Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => CprScreen(prefs: prefs, feedback: feedback, canCall: canCall, openDialer: openDialer, diagnostics: diagnostics),
  ));

  void _openCards(BuildContext context) => Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => TcccCardsScreen(store: TcccStore(supportOverride: prefs.settingsDirOverride, diagnostics: diagnostics)),
  ));

  void _openGuide(BuildContext context, FirstAidGuide guide) => Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => FirstAidGuideScreen(guide: guide, canCall: canCall, openDialer: openDialer, onStartCpr: () => _openCpr(context)),
  ));

  bool get _canCall => canCall ?? emergencyDialerAvailable;

  Future<void> _findGuide(BuildContext context) async {
    final guide = await Navigator.of(context).push<FirstAidGuide>(
      MaterialPageRoute(builder: (_) => const _FirstAidGuideSearch()),
    );
    if (guide != null && context.mounted) _openGuide(context, guide);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('First aid'),
      actions: [
        if (linuxUi)
          IconButton(tooltip: 'Search guides', icon: const Icon(Icons.search), onPressed: () => _findGuide(context)),
      ],
    ),
    // On a phone the call is pinned where a thumb reaches it.
    bottomNavigationBar: _canCall
        ? FirstAidBottomBar(child: SizedBox(
            height: 56,
            child: FilledButton.icon(
              key: const ValueKey('first-aid-call'),
              style: FilledButton.styleFrom(backgroundColor: context.t.emergency, foregroundColor: Colors.white),
              onPressed: () => dialEmergency(context, openDialer),
              icon: const Icon(Icons.call),
              label: Text('Call ${currentEmergencyNumber()}', style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
            ),
          ))
        : null,
    body: FirstAidFrame(desktopMaxWidth: 1100, builder: (context, split) => _home(context, split)),
  );

  Widget _home(BuildContext context, bool split) {
    final k = context.t;
    final type = Theme.of(context).textTheme;
    Widget tile(Key key, String title, String subtitle, VoidCallback onTap, {IconData? icon}) => Card(
      margin: EdgeInsets.zero,
      child: ListTile(
        key: key,
        minTileHeight: 64,
        leading: icon == null ? null : Icon(icon, color: k.accent, size: 28),
        title: Text(title, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: k.text)),
        subtitle: Text(subtitle, style: TextStyle(fontSize: 14, color: k.secondary)),
        trailing: Icon(Icons.chevron_right, color: k.secondary),
        onTap: onTap,
      ),
    );
    final kit = firstAidGuides.where((g) => !g.isEmergency);
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Semantics(header: true, child: Text(text, style: type.titleLarge?.copyWith(fontWeight: FontWeight.w700))),
    );
    return ListView(
      padding: EdgeInsets.fromLTRB(split ? 0 : 16, split ? 0 : 12, split ? 0 : 16, 24),
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: k.emergency.withValues(alpha: .08),
            border: Border(left: BorderSide(width: 4, color: k.emergency)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 12,
              spacing: 16,
              children: [
                Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  EmergencyNumberLine(canCall: _canCall, big: true),
                  const SizedBox(height: 10),
                  Text('NOT BREATHING?', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, letterSpacing: .6, color: k.emergency)),
                ]),
                SizedBox(
                  height: 64,
                  width: split ? 260 : double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('first-aid-cpr'),
                    onPressed: () => _openCpr(context),
                    icon: const Icon(Icons.monitor_heart_outlined, size: 28),
                    label: const Text('Start CPR', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                  ),
                ),
              ],
            ),
          ),
        ),
        heading('What is happening?'),
        FirstAidGrid(minColumnWidth: 320, children: [
          for (final guide in firstAidHomeGuides())
            tile(ValueKey('first-aid-guide-${guide.title}'), guide.title, guide.subtitle, () => _openGuide(context, guide)),
        ]),
        heading('Prepare and record'),
        FirstAidGrid(minColumnWidth: 320, children: [
          tile(const ValueKey('tccc-cards'), 'Casualty cards', 'Record casualty details and care given', () => _openCards(context), icon: Icons.assignment_outlined),
          for (final guide in kit)
            tile(ValueKey('first-aid-guide-${guide.title}'), guide.title, guide.subtitle, () => _openGuide(context, guide), icon: Icons.medical_services_outlined),
        ]),
      ],
    );
  }
}

class _FirstAidGuideSearch extends StatefulWidget {
  const _FirstAidGuideSearch();

  @override
  State<_FirstAidGuideSearch> createState() => _FirstAidGuideSearchState();
}

class _FirstAidGuideSearchState extends State<_FirstAidGuideSearch> {
  String query = '';

  @override
  Widget build(BuildContext context) {
    final words = query.trim().toLowerCase().split(RegExp(r'\s+'));
    final matches = firstAidGuides.where((guide) {
      final text = [guide.title, guide.subtitle, guide.emergency, ...guide.signs, ...guide.actions].join(' ').toLowerCase();
      return words.every(text.contains);
    });
    return Scaffold(
      appBar: AppBar(title: TextField(
        autofocus: true,
        decoration: const InputDecoration(hintText: 'Search guides'),
        onChanged: (value) => setState(() => query = value),
      )),
      body: matches.isEmpty
          ? const Center(child: Text('No matching guides'))
          : ListView(children: [
              for (final guide in matches)
                ListTile(title: Text(guide.title), subtitle: Text(guide.subtitle), onTap: () => Navigator.pop(context, guide)),
            ]),
    );
  }
}

/// The CPR metronome: ready, pushing (with the count or hands-only), and the pause for two breaths. "Call emergency services" is on
/// every one of them (where the device has a dialer).
class CprScreen extends StatefulWidget {
  const CprScreen({super.key, required this.prefs, this.feedback, this.canCall, this.canVibrate, this.openDialer, this.metronome, this.diagnostics});

  final CprPrefs prefs;
  final DiagnosticRecorderGetter? diagnostics;
  final CprFeedback? feedback;
  final bool? canCall;
  /// Browser audio has no vibration output; tests may provide the capability.
  final bool? canVibrate;
  final Future<bool> Function()? openDialer;

  /// A test's own metronome (with its own clock); the screen makes one when null.
  final CprMetronome? metronome;

  @override
  State<CprScreen> createState() => _CprScreenState();
}

class _CprScreenState extends State<CprScreen> {
  late final CprMetronome _m;

  @override
  void initState() {
    super.initState();
    _m = widget.metronome ??
        CprMetronome(
          diagnostics: widget.diagnostics,
          feedback: widget.feedback ?? createCprFeedback(diagnostics: widget.diagnostics),
          rescheduleFromDelivery: kIsWeb,
          keepAwake: keepScreenOn,
          log: (line) => appLog.add(LogLevel.detailed, 'INFO', line),
          sound: widget.prefs.sound,
          vibration: _canVibrate && widget.prefs.vibration,
        );
    if (!_canVibrate) _m.setVibration(false);
  }

  @override
  void dispose() {
    _m.dispose(); // the screen is let go
    super.dispose();
  }

  bool get _canCall => widget.canCall ?? emergencyDialerAvailable;
  bool get _canVibrate => widget.canVibrate ?? !kIsWeb;

  Future<void> _call() => dialEmergency(context, widget.openDialer);

  Widget _callButton(BuildContext context, {bool compact = false}) {
    if (!_canCall) return const Padding(padding: EdgeInsets.only(top: 12), child: EmergencyNumberLine(canCall: false));
    final k = context.t;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: SizedBox(
        width: double.infinity,
        height: compact ? 56 : 68,
        child: FilledButton.icon(
          key: const ValueKey('cpr-call'),
          style: FilledButton.styleFrom(backgroundColor: k.emergency, foregroundColor: Colors.white),
          onPressed: _call,
          icon: Icon(Icons.call, size: compact ? 22 : 28),
          label: Text('Call emergency services', style: TextStyle(fontSize: compact ? 17 : 20, fontWeight: FontWeight.w700)),
        ),
      ),
    );
  }

  /// The beat's circle: it swells a little on each compression.
  Widget _pulse(BuildContext context, Widget child, {double core = 230}) {
    final k = context.t;
    return TweenAnimationBuilder<double>(
      key: ValueKey('beat-${_m.totalBeats}'),
      tween: Tween(begin: 1.07, end: 1.0),
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOut,
      builder: (context, s, c) => Transform.scale(scale: s, child: c),
      child: SizedBox(
        width: core + 70,
        height: core + 70,
        child: Stack(alignment: Alignment.center, children: [
          Container(width: core + 70, height: core + 70, decoration: BoxDecoration(shape: BoxShape.circle, color: k.primary.withValues(alpha: 0.14))),
          Container(width: core + 36, height: core + 36, decoration: BoxDecoration(shape: BoxShape.circle, color: k.primary.withValues(alpha: 0.26))),
          Container(width: core, height: core, decoration: BoxDecoration(shape: BoxShape.circle, color: k.primary), alignment: Alignment.center, child: SizedBox(width: core - 24, child: FittedBox(fit: BoxFit.scaleDown, child: child))),
        ]),
      ),
    );
  }

  /// The elapsed time and the rate, in the top bar at every size (only while a session runs).
  List<Widget> _clock(BuildContext context) {
    if (_m.phase == CprPhase.ready) return const [];
    final k = context.t;
    return [
      Center(child: Padding(
        padding: const EdgeInsets.only(right: 16),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(cprClock(_m.elapsed), key: const ValueKey('cpr-time'), style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: k.text, fontFeatures: const [FontFeature.tabularFigures()])),
          const SizedBox(width: 10),
          Text('$kCprPerMinute/min', style: TextStyle(fontSize: 14, color: k.secondary)),
        ]),
      )),
    ];
  }

  /// One screen's content: it scrolls when the phone is too small, and every part is built (so Call is always there).
  Widget _page({required List<Widget> children}) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      );

  Widget _ready(BuildContext context, bool split) {
    final k = context.t;
    final mode = SegmentedButton<CprMode>(
      key: const ValueKey('cpr-mode'),
      segments: const [
        ButtonSegment(value: CprMode.withBreaths, label: Text('With breaths (30:2)')),
        ButtonSegment(value: CprMode.handsOnly, label: Text('Hands-only')),
      ],
      selected: {_m.mode},
      onSelectionChanged: (s) => _m.setMode(s.first),
    );
    final start = SizedBox(
      height: split ? 120 : 150,
      child: FilledButton(
        key: const ValueKey('cpr-start'),
        onPressed: _m.start,
        child: Text('Start', style: TextStyle(fontSize: split ? 36 : 40, fontWeight: FontWeight.w700)),
      ),
    );
    final sound = Wrap(alignment: split ? WrapAlignment.start : WrapAlignment.center, spacing: 12, runSpacing: 8, children: [
      _toggleChip(context, const ValueKey('cpr-sound'), Icons.volume_up_outlined, 'Sound', _m.sound, (v) {
        _m.setSound(v);
        widget.prefs.set(sound: v);
      }),
      if (_canVibrate) _toggleChip(context, const ValueKey('cpr-vibration'), Icons.vibration, 'Vibration', _m.vibration, (v) {
        _m.setVibration(v);
        widget.prefs.set(vibration: v);
      }),
    ]);
    final reminder = Text(kCprReminder, style: TextStyle(fontSize: 17, height: 1.45, color: k.text));
    if (!split) {
      return _page(children: [
        mode, const SizedBox(height: 16), start, const SizedBox(height: 16),
        Card(margin: EdgeInsets.zero, child: Padding(padding: const EdgeInsets.all(16), child: reminder)),
        _callButton(context), const SizedBox(height: 16), sound, const SizedBox(height: 24),
        const Center(child: _SourceLine()),
      ]);
    }
    return FirstAidColumns(
      leftFlex: 3, rightFlex: 2,
      left: _instrument([
        Icon(Icons.monitor_heart_outlined, size: 40, color: k.accent),
        const SizedBox(height: 12),
        Text('$kCprPerMinute', style: TextStyle(fontSize: 88, height: 1.05, fontWeight: FontWeight.w700, color: k.text)),
        Text('compressions per minute', style: Theme.of(context).textTheme.titleMedium),
        const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Divider()),
        reminder, const SizedBox(height: 12), const _SourceLine(),
      ]),
      right: _controls([
        Text('Compression mode', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 12), mode, const SizedBox(height: 16), sound,
        const SizedBox(height: 24), start, _callButton(context, compact: true),
      ]),
    );
  }

  Widget _instrument(List<Widget> children) => Card(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 36),
      child: Column(children: children),
    ),
  );

  Widget _controls(List<Widget> children) => Card(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    ),
  );

  /// The running screen's middle: the circle (or the breaths panel in its place) sized to the window, and the cue under it.
  Widget _stage(BuildContext context, bool split, {required Widget Function(double outer) centre, required Widget cue}) {
    final height = MediaQuery.sizeOf(context).height;
    return LayoutBuilder(builder: (context, box) {
      final outer = split
          ? (height * .55).clamp(260.0, math.max(260.0, math.min(box.maxWidth - 40, box.maxHeight - 90))).toDouble()
          : 300.0;
      return SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: Center(child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [centre(outer), const SizedBox(height: 16), cue]),
          )),
        ),
      );
    });
  }

  Widget _pushing(BuildContext context, bool split) {
    final k = context.t;
    final counted = _m.mode == CprMode.withBreaths;
    return _stage(
      context, split,
      centre: (outer) {
        final grow = (outer / 300).clamp(1.0, 2.2);
        return _pulse(
          context,
          counted
              ? Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('${_m.count} / $kCprCompressions', key: const ValueKey('cpr-count'), style: TextStyle(fontSize: 64 * grow, fontWeight: FontWeight.w700, color: k.onPrimary)),
                  Text('compressions', style: TextStyle(fontSize: 18 * grow, color: k.onPrimary.withValues(alpha: 0.85))),
                ])
              : Text('Push', key: const ValueKey('cpr-push'), style: TextStyle(fontSize: 64 * grow, fontWeight: FontWeight.w700, color: k.onPrimary)),
          core: outer - 70,
        );
      },
      cue: Text(
        counted ? 'Push hard and fast' : 'Keep pushing until help arrives',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: split ? 30 : (counted ? 22 : 26), fontWeight: FontWeight.w700, color: k.text),
      ),
    );
  }

  Widget _breaths(BuildContext context, bool split) {
    final k = context.t;
    return _stage(
      context, split,
      centre: (outer) => Container(
        // The same place and height the circle has, so nothing moves.
        width: split ? outer * 1.25 : double.infinity,
        height: outer,
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 20),
        decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(kControlRadius), border: Border.all(color: k.accent, width: 3)),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('Give 2 breaths', textAlign: TextAlign.center, style: TextStyle(fontSize: 46, fontWeight: FontWeight.w800, color: k.text, height: 1.1)),
            const SizedBox(height: 12),
            Text('One second each. Watch the chest rise.', textAlign: TextAlign.center, style: TextStyle(fontSize: 19, color: k.secondary)),
            const SizedBox(height: 18),
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(shape: BoxShape.circle, color: k.primary),
              alignment: Alignment.center,
              child: Text('${_m.breathsLeft}', key: const ValueKey('cpr-breaths-left'), style: TextStyle(fontSize: 52, fontWeight: FontWeight.w700, color: k.onPrimary)),
            ),
            const SizedBox(height: 10),
            Text('seconds until pushing starts again', style: TextStyle(fontSize: 17, color: k.secondary)),
          ]),
        ),
      ),
      cue: const SizedBox.shrink(),
    );
  }

  /// The fixed bottom bar while a session runs: Sound and Vibration (changed without stopping), the call, and Stop.
  Widget _runningBar(BuildContext context) {
    final breaths = _m.phase == CprPhase.breaths;
    final k = context.t;
    final stop = SizedBox(
      height: breaths ? 56 : 72,
      child: OutlinedButton(
        key: const ValueKey('cpr-stop'),
        onPressed: _m.stop,
        child: Text('Stop', style: TextStyle(fontSize: breaths ? 20 : 26, fontWeight: FontWeight.w700)),
      ),
    );
    return FirstAidBottomBar(child: Column(mainAxisSize: MainAxisSize.min, children: [
      Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 12, runSpacing: 4, children: [
        _toggleChip(context, const ValueKey('cpr-sound'), Icons.volume_up_outlined, 'Sound', _m.sound, (v) {
          _m.setSound(v);
          widget.prefs.set(sound: v);
        }),
        if (_canVibrate) _toggleChip(context, const ValueKey('cpr-vibration'), Icons.vibration, 'Vibration', _m.vibration, (v) {
          _m.setVibration(v);
          widget.prefs.set(vibration: v);
        }),
        if (_canCall)
          OutlinedButton.icon(
            key: const ValueKey('cpr-call'),
            style: OutlinedButton.styleFrom(foregroundColor: k.emergency, side: BorderSide(color: k.emergency)),
            onPressed: _call,
            icon: const Icon(Icons.call, size: 20),
            label: Text('Call ${currentEmergencyNumber()}', style: const TextStyle(fontWeight: FontWeight.w700)),
          )
        else
          Text('Emergency number: ${currentEmergencyNumber()}. Use a phone.', key: const ValueKey('emergency-number'), style: TextStyle(fontSize: 14, color: k.text)),
      ]),
      const SizedBox(height: 8),
      if (breaths)
        Row(children: [
          Expanded(flex: 3, child: SizedBox(height: 72, child: FilledButton(key: const ValueKey('cpr-continue'), onPressed: _m.continueNow, child: const Text('Continue', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w700))))),
          const SizedBox(width: 12),
          Expanded(flex: 1, child: stop),
        ])
      else
        SizedBox(width: double.infinity, child: stop),
    ]));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _m,
        builder: (context, _) => Scaffold(
          appBar: AppBar(title: Text(_m.phase == CprPhase.ready ? 'CPR metronome' : (_m.mode == CprMode.handsOnly ? 'CPR  ·  Hands-only' : 'CPR  ·  30:2')), actions: _clock(context)),
          bottomNavigationBar: _m.phase == CprPhase.ready ? null : _runningBar(context),
          body: FirstAidFrame(builder: (context, split) => switch (_m.phase) {
            CprPhase.ready => _ready(context, split),
            CprPhase.pushing => _pushing(context, split),
            CprPhase.breaths => _breaths(context, split),
          }),
        ),
      );
}

/// "Source: MedlinePlus, National Library of Medicine", a link to the page the guidance is from.
class _SourceLine extends StatefulWidget {
  const _SourceLine();

  @override
  State<_SourceLine> createState() => _SourceLineState();
}

class _SourceLineState extends State<_SourceLine> {
  late final TapGestureRecognizer _tap = TapGestureRecognizer()..onTap = () => openWebLink(context, kFirstAidSourceUrl);

  @override
  void dispose() {
    _tap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Text.rich(
      TextSpan(text: kFirstAidSourceText, recognizer: _tap, style: TextStyle(fontSize: 13, color: k.accent, decoration: TextDecoration.underline, fontWeight: FontWeight.w600)),
      key: const ValueKey('cpr-source'),
      textAlign: TextAlign.center,
    );
  }
}


/// A on/off chip that says which it is: on is filled in the theme's primary colour with a check mark; off is outlined with no fill and no check.
Widget _toggleChip(BuildContext context, Key key, IconData icon, String label, bool on, ValueChanged<bool> onChanged) {
  final k = context.t;
  final fg = on ? k.onPrimary : k.text;
  // The check is its own leading icon (the chip's built-in check would draw over the sound or vibration icon).
  return FilterChip(
    key: key,
    avatar: on ? Icon(Icons.check, size: 20, color: fg) : null,
    label: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 20, color: fg), const SizedBox(width: 6), Text(label)]),
    labelStyle: TextStyle(color: fg, fontWeight: FontWeight.w600),
    selected: on,
    showCheckmark: false,
    selectedColor: k.primary,
    backgroundColor: Colors.transparent,
    side: BorderSide(color: on ? k.primary : k.secondary, width: on ? 1 : 1.5),
    onSelected: onChanged,
  );
}
