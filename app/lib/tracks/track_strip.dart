import 'package:flutter/material.dart';

import '../nav/units.dart';
import '../notebook/notebook_model.dart';
import '../theme.dart';
import 'track_model.dart';
import 'track_recorder.dart';

const trackLocationDisclosure =
    'Cache uses your location during recording, including while the screen is locked or another app is open. '
    'Pause or stop on Maps. Your track stays on this device unless you export it.';

Future<bool> confirmTrackLocation(BuildContext context) async => await showDialog<bool>(
  context: context,
  builder: (ctx) => AlertDialog(
    title: const Text('Use location for this track?'),
    content: const Text(trackLocationDisclosure),
    actions: [
      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
      TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Continue')),
    ],
  ),
) == true;

String trackTime(Duration duration) {
  final hours = duration.inHours;
  final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
  final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return hours == 0 ? '$minutes:$seconds' : '$hours:$minutes:$seconds';
}

String trackDistance(Fmt fmt, TrackSummary summary) =>
    (summary.partial ? 'At least ' : '') + fmt.distance(summary.metres);

String trackPace(Fmt fmt, TrackSummary summary, {Duration? active}) {
  if (summary.secondsPerMetre == null) return '—';
  final imperial = fmt.units == UnitSystem.imperial;
  final elapsed = active ?? summary.active;
  final seconds = elapsed.inMilliseconds / 1000 / summary.metres * (imperial ? 1609.344 : 1000);
  return trackTime(Duration(seconds: seconds.round())) + (imperial ? '/mi' : '/km');
}

class TrackStrip extends StatefulWidget {
  const TrackStrip({super.key, required this.recorder, required this.fmt, this.open, this.extra, this.paceStatus, this.notebookName});
  final TrackRecorder recorder;
  final Fmt fmt;
  final ValueChanged<NbEntry>? open;

  /// The name of the notebook a saved track went to (it may have been renamed); null or no answer says "Tracks".
  final String? Function(String notebookId)? notebookName;
  final Widget? extra, paceStatus;

  @override
  State<TrackStrip> createState() => _TrackStripState();
}

class _TrackStripState extends State<TrackStrip> {
  bool _expanded = false;
  TrackRecorder get recorder => widget.recorder;

  Future<void> _discard() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Discard unsaved recording?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Discard')),
        ],
      ),
    );
    if (confirmed == true && mounted) await recorder.discard();
  }

  @override
  Widget build(BuildContext context) {
    final track = recorder.summary;
    final saved = recorder.lastSaved;
    final problem = recorder.problem;
    final active = recorder.recording;
    final k = context.t;
    final fmt = widget.fmt;
    final status = problem ?? (track == null ? null : active ?
        (recorder.weakGps ? 'GPS weak' : recorder.acquiring ? 'Acquiring GPS' : null) :
        track.reason == 'interrupted' ? 'Recording interrupted · paused at ${trackTime(track.active)}' : 'Paused');
    final buttons = Wrap(
      alignment: WrapAlignment.end,
      spacing: 4,
      children: [
        if (track != null) ...[
          TextButton.icon(
            onPressed: recorder.busy ? null : active ? recorder.pause : () => recorder.resume(explain: () => confirmTrackLocation(context)),
            icon: Icon(active ? Icons.pause : Icons.play_arrow, size: 18),
            label: Text(active ? 'Pause' : 'Resume'),
          ),
          FilledButton.icon(
            onPressed: recorder.busy ? null : recorder.stop,
            icon: const Icon(Icons.stop, size: 18),
            label: Text(!active && track.reason == 'interrupted' ? 'Save' : 'Stop'),
          ),
          if (problem?.startsWith('No path') == true)
            TextButton(onPressed: recorder.busy ? null : _discard, child: const Text('Discard')),
        ] else if (saved != null) ...[
          TextButton(onPressed: widget.open == null ? null : () {
            recorder.dismissSaved();
            widget.open!(saved);
          }, child: const Text('Open')),
          IconButton(onPressed: recorder.dismissSaved, icon: const Icon(Icons.close), tooltip: 'Dismiss saved track message'),
        ] else
          TextButton(onPressed: recorder.busy ? null : () => recorder.start(explain: () => confirmTrackLocation(context)), child: const Text('Record')),
        if (track == null && problem != null)
          IconButton(onPressed: recorder.dismissProblem, icon: const Icon(Icons.close), tooltip: 'Dismiss recording message'),
        if (problem?.contains('Settings') == true)
          TextButton(onPressed: recorder.position.openAppSettings, child: const Text('Settings')),
        if (problem?.startsWith('Turn on Location') == true)
          TextButton(onPressed: recorder.position.openLocationSettings, child: const Text('Location settings')),
      ],
    );
    final height = recorder.liveHeights;
    final up = (track?.ascent ?? height.$1);
    final down = (track?.descent ?? height.$2);
    return Material(
      color: k.surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (track != null)
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), alignment: Alignment.centerLeft),
                          onPressed: () => setState(() => _expanded = !_expanded),
                          child: Wrap(
                            spacing: 12, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(trackDistance(fmt, track)),
                              Text(trackTime(recorder.active)),
                              Text(trackPace(fmt, track, active: recorder.active), semanticsLabel: 'Average pace ${trackPace(fmt, track, active: recorder.active)}'),
                              Text(up == null || down == null ? '↑ — ↓ —' : '↑ ${fmt.height(up)} ↓ ${fmt.height(down)}',
                                semanticsLabel: up == null || down == null ? 'Climb and descent unavailable' :
                                  'Climb ${fmt.height(up)}, descent ${fmt.height(down)}'),
                              Icon(_expanded ? Icons.expand_less : Icons.expand_more, size: 18, semanticLabel: 'Recording options'),
                            ],
                          ),
                        ),
                        if (status != null) Semantics(liveRegion: true, child: Text(status)),
                        if (problem?.contains('storage could not write') == true)
                          Text('Last saved time ${trackTime(track.active)}'),
                        if (widget.paceStatus != null) widget.paceStatus!,
                        if (recorder.showScope && recorder.active < const Duration(seconds: 20)) const Text(trackLocationDisclosure),
                        if (_expanded) ...[
                          DropdownButton<TrackSampling>(
                            value: recorder.sampling,
                            onChanged: recorder.busy ? null : (value) {
                              if (value != null) recorder.chooseSampling(value);
                            },
                            items: const [
                              DropdownMenuItem(value: TrackSampling.balanced, child: Text('Balanced')),
                              DropdownMenuItem(value: TrackSampling.detail, child: Text('Detail')),
                              DropdownMenuItem(value: TrackSampling.saver, child: Text('Saver')),
                            ],
                          ),
                          if (recorder.sampling == TrackSampling.saver)
                            const Text('Saver may miss corners and short climbs.'),
                          if (widget.extra != null) widget.extra!,
                          if (!active && problem?.startsWith('No path') != true)
                            TextButton(onPressed: recorder.busy ? null : _discard, child: const Text('Discard recording')),
                        ],
                      ],
                    ),
                  ),
                )
              else if (saved != null)
                Text('Saved to ${widget.notebookName?.call(saved.notebookId) ?? 'Tracks'}', style: const TextStyle(fontWeight: FontWeight.w600))
              else if (status != null)
                Semantics(liveRegion: true, child: Text(status)),
              buttons,
            ],
          ),
        ),
      ),
    );
  }
}
