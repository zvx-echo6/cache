import 'package:flutter/material.dart';

import '../../location/position_source.dart';
import '../../maps/ui/format.dart';
import '../../maps/ui/map_widgets.dart';
import '../../screens/download_confirm.dart';
import '../../settings/space.dart';
import '../problem_words.dart';
import '../region_catalogue.dart';
import '../regions_state.dart';
import 'region_actions.dart';

/// The first map's local download, with its cost and progress in the same panel.
class FirstAreaOffer extends StatefulWidget {
  const FirstAreaOffer({super.key, required this.regions, required this.fix, required this.locate});

  final RegionsState regions;
  final Fix? fix;
  final VoidCallback locate;

  @override
  State<FirstAreaOffer> createState() => _FirstAreaOfferState();
}

typedef _LocalOffer = ({RegionRecord record, RegionOffer offer, int? download, Space space});

class _FirstAreaOfferState extends State<FirstAreaOffer> {
  Future<_LocalOffer?>? _offer;
  bool _starting = false;
  bool _committed = false;
  Space? _spaceNow;
  bool _retry = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(FirstAreaOffer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldFix = oldWidget.fix, fix = widget.fix;
    if (oldWidget.regions != widget.regions) {
      _committed = false;
      _load();
    } else if (!_starting && !_committed) {
      if ((oldFix == null) != (fix == null)) {
        _load();
      } else if (oldFix != null && fix != null && (oldFix.lat != fix.lat || oldFix.lon != fix.lon)) {
        final catalogue = widget.regions.catalogue;
        final previous = catalogue.regionAt(oldFix.lat, oldFix.lon);
        final current = catalogue.regionAt(fix.lat, fix.lon);
        if (current == null || previous?.id != current.id) _load();
      }
    }
  }

  void _load() {
    final fix = widget.fix;
    _spaceNow = null;
    _problem = null;
    _retry = false;
    _offer = fix == null ? null : _read(widget.regions, fix);
  }

  Future<_LocalOffer?> _read(RegionsState regions, Fix fix) async {
    await regions.catalogue.readShardAt(fix.lat, fix.lon);
    final rec = regions.catalogue.regionAt(fix.lat, fix.lon);
    if (rec == null) return null;
    final proposed = knownOffer(regions, rec, regions.offer(rec));
    final regionPlan = regions.plan(rec);
    final offer = await honestOffer(regions, rec, proposed, plan: regionPlan);
    final plan = await planSizeOf(regions, [(rec, offer)], singlePlan: regionPlan);
    final space = (regions.spaceOf ?? downloadSpace)((await regions.supportDir()).path);
    return (record: rec, offer: offer, download: plan?.download ?? offer.bytes, space: space);
  }

  Future<void> _start(_LocalOffer data, {bool wifi = false, bool anyway = false}) async {
    if (_starting) return;
    final regions = widget.regions;
    final rec = data.record, offer = data.offer;
    setState(() { _starting = true; _problem = null; });
    try {
      final space = (regions.spaceOf ?? downloadSpace)((await regions.supportDir()).path);
      if (!mounted || regions != widget.regions) return;
      setState(() => _spaceNow = space);
      if (data.download != null && space.shortBy(data.download!) > 0) return;
      if (regions.regionOf(rec.id) != null || regions.waitingIds.contains(rec.id)) return;
      _committed = true;
      if (wifi) {
        await regions.downloadOnWifi(rec, map: offer.map, routing: offer.routing, places: offer.places, offroad: offer.offroad, mapDeferred: offer.mapDeferred);
      } else {
        await regions.download(rec, map: offer.map, routing: offer.routing, places: offer.places, offroad: offer.offroad, mapDeferred: offer.mapDeferred, anyway: anyway);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _committed = regions.regionOf(rec.id) != null;
          _problem = downloadProblemWords(e, what: 'download ${rec.name}');
          _retry = true;
        });
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final regions = widget.regions;
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: mapPanel(context, radius: 16),
      child: widget.fix == null
          ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Find an offline map for your location, or search for another region.'),
              TextButton(onPressed: widget.locate, child: const Text('Use my location')),
            ])
          : FutureBuilder<_LocalOffer?>(
              future: _offer,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) return const LinearProgressIndicator();
                final data = snap.data;
                if (data == null) {
                  return Row(children: [
                    Expanded(child: Text(snap.hasError ? 'Connect to look up your region.' : 'Search for an offline region.')),
                    if (snap.hasError) TextButton(onPressed: () => setState(_load), child: const Text('Try again')),
                  ]);
                }
                return ListenableBuilder(listenable: regions, builder: (context, _) => _details(context, data));
              },
            ),
    );
  }

  Widget _details(BuildContext context, _LocalOffer data) {
    final regions = widget.regions, rec = data.record;
    final local = regions.regionOf(rec.id);
    if (local != null) {
      final phase = local.phase;
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(switch (phase) {
          RegionPhase.ready => '${rec.name} is ready offline',
          RegionPhase.downloading => '${rec.name} · ${(local.fraction * 100).clamp(0, 99).floor()}%',
          RegionPhase.paused => '${rec.name} · Paused',
          RegionPhase.failed => '${rec.name} · Download failed',
          RegionPhase.stopped => '${rec.name} · Download stopped',
        }),
        if (phase == RegionPhase.downloading) LinearProgressIndicator(value: local.fraction),
        if (phase == RegionPhase.failed || phase == RegionPhase.stopped || phase == RegionPhase.paused && regions.held)
          TextButton(
            onPressed: () => openRegionOffer(context, regions, rec),
            child: Text(phase == RegionPhase.failed ? 'Try again' : 'Carry on'),
          ),
      ]);
    }
    if (regions.waitingIds.contains(rec.id)) return Text('${rec.name} · Waiting for Wi-Fi');
    final space = _spaceNow ?? data.space, download = data.download;
    final free = space.usable;
    final short = download == null ? 0 : space.shortBy(download);
    final mobile = regions.waitingForWifi;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(rec.name, style: Theme.of(context).textTheme.titleMedium),
      Text([data.download == null ? 'Size unknown' : '${sizeWords(data.download)} to download',
        free == null ? 'Free space unknown' : '${formatBytes(free)} available'].join(' · ')),
      if (short > 0) Row(children: [
        Expanded(child: Text('Free ${formatBytes(short)} more to download.')),
        TextButton(onPressed: () => setState(_load), child: const Text('Check again')),
      ]),
      if (_problem != null) Text(_problem!),
      Wrap(children: [
        if (mobile)
          TextButton(onPressed: _starting || short > 0 ? null : () => _start(data, wifi: true), child: const Text('Wait for Wi-Fi')),
        FilledButton(
          onPressed: _starting || short > 0 ? null : () => _start(data, anyway: mobile),
          child: Text(_starting ? 'Starting…' : mobile ? 'Use mobile data' : _retry ? 'Try again' : 'Download'),
        ),
      ]),
    ]);
  }
}
