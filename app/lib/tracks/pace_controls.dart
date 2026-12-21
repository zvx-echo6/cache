import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'pace_counter.dart';

String _number(double n) => n == n.roundToDouble() ? n.round().toString() : n.toStringAsFixed(1);
String _counts(int steps) => '${_number(steps / 2)} paces · $steps steps';

class PaceStatus extends StatelessWidget {
  const PaceStatus({super.key, required this.counter});
  final PaceCounter counter;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: counter,
    builder: (context, _) {
      if (!counter.counting) return const SizedBox.shrink();
      final gap = counter.gap;
      final steps = gap.steps;
      final calibration = counter.calibration;
      final total = counter.sessionSteps;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (gap.open && steps != null)
            Text([
              _counts(steps),
              if (calibration != null) '≈${calibration.estimate(steps).round()} m',
              gap.sinceLastFix ? 'since last fix' : 'since counting began',
            ].join(' · ')),
          Text('${counter.approximate ? 'About ' : ''}${_counts(total)} this recording'),
        ],
      );
    },
  );
}

class PaceControls extends StatefulWidget {
  const PaceControls({super.key, required this.counter, this.settings = false});
  final PaceCounter counter;
  final bool settings;

  @override
  State<PaceControls> createState() => _PaceControlsState();
}

class _PaceControlsState extends State<PaceControls> {
  final _distance = TextEditingController(text: '100');
  final _count = TextEditingController();
  final _hand = TextEditingController();
  bool _calibrationOpen = false, _typed = false, _paces = false, _handPaces = true;
  PaceCounter get counter => widget.counter;

  @override
  void initState() {
    super.initState();
    unawaited(counter.load());
  }

  @override
  void dispose() {
    _distance.dispose();
    _count.dispose();
    _hand.dispose();
    super.dispose();
  }

  double? get _metres => double.tryParse(_distance.text.trim().replaceAll(',', '.'));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: counter,
    builder: (context, _) {
      final calibration = counter.calibration, candidate = counter.candidate;
      final pending = counter.calibrating || counter.finishingCalibration;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.settings)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Count paces'),
              subtitle: const Text('For walking. Step counts stay on this phone.'),
              value: counter.counting,
              onChanged: counter.busy ? null : counter.enable,
            ),
          if (!widget.settings && counter.counting && !counter.automatic && counter.gap.open) ...[
            const Text('Enter your cumulative hand count for this GPS gap.'),
            _countField(_hand, paces: _handPaces, select: (v) => setState(() => _handPaces = v)),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: counter.busy ? null : () {
                  final n = int.tryParse(_hand.text);
                  if (n != null) counter.manualGap(n, paces: _handPaces);
                },
                child: const Text('Update hand count'),
              ),
            ),
          ],
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Calibrate paces'),
            subtitle: Text(calibration == null ? 'Walk a measured course' :
              '${_number(calibration.pacesPer100)} paces · ${_number(calibration.stepsPer100)} steps per 100 m'),
            trailing: Icon(_calibrationOpen ? Icons.expand_less : Icons.expand_more),
            onTap: () => setState(() => _calibrationOpen = !_calibrationOpen),
          ),
          if (_calibrationOpen) ...[
            const Text('A pace is two steps, from one landing to the next landing of the same foot. Walk normally with your phone where you usually carry it.'),
            const SizedBox(height: 8),
            TextField(
              controller: _distance, enabled: !pending && !counter.busy,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Measured distance (metres)'),
            ),
            if (_typed && !pending)
              _countField(_count, paces: _paces, select: (v) => setState(() => _paces = v)),
            if (pending)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Semantics(
                  liveRegion: true,
                  child: Text(counter.finishingCalibration ? 'Stay at the finish while steps settle.' :
                    counter.calibrationReady ? 'Go. Walk to the mark, then tap Finish.' : 'Waiting for the step counter baseline.'),
                ),
              ),
            Wrap(
              spacing: 8,
              children: [
                if (!pending)
                  FilledButton(
                    onPressed: counter.busy ? null : _typed ?
                      () => counter.manualCalibration(_metres, int.tryParse(_count.text), paces: _paces) :
                      () => counter.beginCalibration(_metres),
                    child: Text(_typed ? 'Calculate' : 'Start'),
                  ),
                if (!pending)
                  TextButton(
                    onPressed: counter.busy ? null : () => setState(() => _typed = !_typed),
                    child: Text(_typed ? 'Use step sensor' : 'Enter count'),
                  ),
                if (pending) ...[
                  FilledButton(onPressed: counter.busy || !counter.calibrationReady ? null : counter.endCalibration, child: const Text('Finish')),
                  TextButton(onPressed: counter.busy ? null : counter.cancelCalibration, child: const Text('Cancel')),
                ],
              ],
            ),
            if (candidate != null) ...[
              Text('${_number(candidate.pacesPer100)} paces · ${_number(candidate.stepsPer100)} steps per 100 m'),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton(onPressed: counter.busy ? null : counter.saveCalibration, child: const Text('Use calibration')),
              ),
            ],
            const Text('Slope, fatigue and how you carry the phone affect estimates. Recalibrate if your stride changes.'),
          ],
          if (counter.problem case final problem?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Semantics(liveRegion: true, child: Text(problem)),
            ),
        ],
      );
    },
  );

  Widget _countField(TextEditingController controller, {required bool paces, required ValueChanged<bool> select}) => Row(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Expanded(child: TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: const InputDecoration(labelText: 'Count'),
      )),
      const SizedBox(width: 8),
      DropdownButton<bool>(
        value: paces,
        onChanged: (v) { if (v != null) select(v); },
        items: const [
          DropdownMenuItem(value: false, child: Text('Steps')),
          DropdownMenuItem(value: true, child: Text('Paces')),
        ],
      ),
    ],
  );
}
