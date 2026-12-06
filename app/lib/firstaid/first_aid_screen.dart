// First aid tools, guides and the CPR session view.

import 'package:cache_search/diagnostics.dart' show DiagnosticRecorderGetter;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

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
    builder: (_) => FirstAidGuideScreen(guide: guide, canCall: canCall, openDialer: openDialer),
  ));

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    final contentHeight = box.maxHeight - kToolbarHeight - MediaQuery.paddingOf(context).top;
    final wide = FirstAidFrame.fits(context, box.maxWidth, contentHeight);
    return Scaffold(
      appBar: AppBar(title: wide
          ? const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.menu_book_outlined), SizedBox(width: 12), Text('Cache')])
          : const Text('First aid')),
      body: FirstAidFrame(desktopMaxWidth: 1760, builder: (context, split) => split
          ? _desktopHome(context)
          : _compactHome(context)),
    );
  });

  Widget _desktopHome(BuildContext context) {
    final k = context.t;
    final type = Theme.of(context).textTheme;
    final broad = MediaQuery.sizeOf(context).width >= 1400;
    final title = type.titleLarge?.copyWith(fontWeight: FontWeight.w700, fontSize: broad ? 36 : 26);
    final section = type.headlineMedium?.copyWith(fontWeight: FontWeight.w700, fontSize: broad ? 40 : 30);
    final topics = firstAidGuides.where((g) => g.isEmergency && g.chokingAudience == null);
    final audiences = firstAidGuides.where((g) => g.chokingAudience != null);

    Widget topic(FirstAidGuide guide) => ListTile(
      key: ValueKey('first-aid-guide-${guide.title}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
      minTileHeight: broad ? 88 : 66,
      title: Text(guide.title, style: title),
      trailing: const Icon(Icons.arrow_forward),
      onTap: () => _openGuide(context, guide),
    );

    final index = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(header: true, child: Text('Emergency guides', style: section)),
      const SizedBox(height: 18),
      const Divider(height: 1),
      for (final guide in topics.take(1)) topic(guide),
      const Divider(height: 1),
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 14, 4, 2),
        child: Text('Choking', style: title),
      ),
      Wrap(spacing: 12, children: [
        for (final guide in audiences)
          TextButton(
            key: ValueKey('first-aid-guide-${guide.title}'),
            onPressed: () => _openGuide(context, guide),
            child: Text(guide.chokingAudience!, style: TextStyle(fontSize: broad ? 24 : 18, decoration: TextDecoration.underline)),
          ),
      ]),
      const Divider(height: 1),
      for (final guide in topics.skip(1)) ...[topic(guide), const Divider(height: 1)],
    ]);

    final tools = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      DecoratedBox(
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.secondaryContainer,
          borderRadius: BorderRadius.circular(kControlRadius),
        ),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.timer_outlined, size: 32, color: k.accent),
            const SizedBox(height: 10),
            Text('CPR metronome', style: title),
            const SizedBox(height: 6),
            Text('Pace chest compressions.', style: type.bodyLarge?.copyWith(fontSize: broad ? 22 : 18)),
            const SizedBox(height: 18),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: Size(broad ? 230 : 160, 52)),
              key: const ValueKey('first-aid-cpr'),
              onPressed: () => _openCpr(context),
              child: const Text('Open metronome', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
            ),
          ]),
        ),
      ),
      const SizedBox(height: 20),
      ListTile(
        key: const ValueKey('tccc-cards'),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        title: Text('Casualty cards', style: title),
        subtitle: Text('Create or open a TCCC record.', style: type.bodyLarge),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _openCards(context),
      ),
      for (final guide in firstAidGuides.where((g) => !g.isEmergency)) ...[
        const Divider(height: 1),
        ListTile(
          key: ValueKey('first-aid-guide-${guide.title}'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          title: Text(guide.title, style: title),
          subtitle: Text(guide.subtitle),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _openGuide(context, guide),
        ),
      ],
    ]);
    return ListView(padding: const EdgeInsets.fromLTRB(8, 14, 8, 32), children: [
      Semantics(header: true, child: Text('First aid', style: type.displayMedium?.copyWith(
        fontFamily: 'Libre Baskerville', fontSize: broad ? 76 : 52, fontWeight: FontWeight.bold, color: k.text,
      ))),
      const SizedBox(height: 12),
      Align(alignment: Alignment.centerLeft, child: Container(width: 72, height: 4, color: Theme.of(context).colorScheme.secondary)),
      const SizedBox(height: 32),
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(flex: 3, child: index),
        const SizedBox(width: 32),
        Expanded(flex: 2, child: Container(
          padding: const EdgeInsets.only(left: 24),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: Theme.of(context).dividerColor))),
          child: tools,
        )),
      ]),
    ]);
  }

  Widget _compactHome(BuildContext context) {
    final k = context.t;
    final tools = <Widget>[
      Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        child: ListTile(
          key: const ValueKey('first-aid-cpr'),
          minTileHeight: 72,
          leading: Icon(Icons.monitor_heart_outlined, color: k.accent, size: 30),
          title: Text('CPR metronome', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: k.text)),
          subtitle: Text('Keeps the beat for chest compressions', style: TextStyle(fontSize: 15, color: k.secondary)),
          trailing: Icon(Icons.chevron_right, color: k.secondary),
          onTap: () => _openCpr(context),
        ),
      ),
      Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        child: ListTile(
          key: const ValueKey('tccc-cards'),
          minTileHeight: 72,
          leading: Icon(Icons.assignment_outlined, color: k.accent, size: 30),
          title: const Text('TCCC cards', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          subtitle: const Text('Record casualty details and care given'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _openCards(context),
        ),
      ),
    ];
    final guides = <Widget>[
      for (final guide in firstAidGuides)
        Card(
          margin: const EdgeInsets.symmetric(vertical: 4),
          child: ListTile(
            key: ValueKey('first-aid-guide-${guide.title}'),
            minTileHeight: 72,
            title: Text(
              guide.title,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: k.text,
              ),
            ),
            subtitle: Text(
              guide.subtitle,
              style: TextStyle(fontSize: 15, color: k.secondary),
            ),
            trailing: Icon(Icons.chevron_right, color: k.secondary),
            onTap: () => _openGuide(context, guide),
          ),
        ),
    ];
    final titleStyle = Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        ...tools,
        Padding(padding: const EdgeInsets.fromLTRB(4, 20, 4, 8), child: Text('Guides', style: titleStyle)),
        ...guides,
      ],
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

  Future<void> _call() async {
    final ok = await (widget.openDialer ?? () => openEmergencyDialer())();
    if (!ok && mounted) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text("Couldn't open the phone app. Dial the emergency number yourself.")));
    }
  }

  Widget _callButton(BuildContext context, {bool compact = false}) {
    if (!_canCall) return const SizedBox.shrink();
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

  Widget _timer(BuildContext context) {
    final k = context.t;
    return Column(children: [
      Text(cprClock(_m.elapsed), key: const ValueKey('cpr-time'), style: TextStyle(fontSize: 44, fontWeight: FontWeight.w700, color: k.text, fontFeatures: const [FontFeature.tabularFigures()])),
      Text('$kCprPerMinute per minute', style: TextStyle(fontSize: 16, color: k.secondary)),
    ]);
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
      height: split ? 56 : 150,
      child: FilledButton(
        key: const ValueKey('cpr-start'),
        onPressed: _m.start,
        child: Text('Start', style: TextStyle(fontSize: split ? 23 : 40, fontWeight: FontWeight.w700)),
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

  Widget _session(BuildContext context, bool split, List<Widget> cues, List<Widget> actions) {
    if (!split) {
      return _page(children: [
        Center(child: _timer(context)), const SizedBox(height: 16),
        ...cues, const SizedBox(height: 20), ...actions,
      ]);
    }
    return LayoutBuilder(builder: (context, box) => SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: box.maxHeight),
        child: Center(child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 20),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ...cues,
              const SizedBox(height: 24),
              const Divider(),
              Text('Elapsed time', style: Theme.of(context).textTheme.titleMedium),
              _timer(context),
              const SizedBox(height: 16),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: actions),
              ),
            ]),
          ),
        )),
      ),
    ));
  }

  Widget _pushing(BuildContext context, bool split) {
    final k = context.t;
    final counted = _m.mode == CprMode.withBreaths;
    return _session(context, split, [
      Center(
        child: _pulse(
          context,
          counted
              ? Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('${_m.count} / $kCprCompressions', key: const ValueKey('cpr-count'), style: TextStyle(fontSize: 64, fontWeight: FontWeight.w700, color: k.onPrimary)),
                  Text('compressions', style: TextStyle(fontSize: 18, color: k.onPrimary.withValues(alpha: 0.85))),
                ])
              : Text('Push', key: const ValueKey('cpr-push'), style: TextStyle(fontSize: 64, fontWeight: FontWeight.w700, color: k.onPrimary)),
        ),
      ),
      const SizedBox(height: 16),
      Center(
        child: Text(
          counted ? 'Push hard and fast' : 'Keep pushing until help arrives',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: counted ? 22 : 26, fontWeight: FontWeight.w700, color: k.text),
        ),
      ),
    ], [
      SizedBox(
        width: double.infinity,
        height: 64,
        child: OutlinedButton(key: const ValueKey('cpr-stop'), onPressed: _m.stop, child: const Text('Stop', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700))),
      ),
      _callButton(context, compact: true),
    ]);
  }

  Widget _breaths(BuildContext context, bool split) {
    final k = context.t;
    return _session(context, split, [
      Container(
        padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 20),
        decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(kControlRadius), border: Border.all(color: k.accent, width: 3)),
        child: Column(children: [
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
          Text('Pushing starts again in ${_m.breathsLeft}', style: TextStyle(fontSize: 17, color: k.secondary)),
        ]),
      ),
    ], [
      SizedBox(height: 64, child: FilledButton(key: const ValueKey('cpr-continue'), onPressed: _m.continueNow, child: const Text('Continue', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700)))),
      const SizedBox(height: 12),
      SizedBox(width: double.infinity, height: 52, child: OutlinedButton(key: const ValueKey('cpr-stop'), onPressed: _m.stop, child: const Text('Stop'))),
      _callButton(context, compact: true),
    ]);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _m,
        builder: (context, _) => Scaffold(
          appBar: AppBar(title: const Text('CPR metronome')),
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
