import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart';
import '../sharing/groups_models.dart';
import 'groups_env.dart';

/// "This device's location": where Cache on Linux (no GPS) says it is, shared with groups like a phone's position. Pick a point on the
/// map or type the coordinates, give it a name if you like, and save; "Remove location" forgets it. The server keeps it.
class DeviceLocationPage extends StatefulWidget {
  const DeviceLocationPage({super.key, required this.env, this.current});

  final GroupsEnv env;

  /// The place the server has now, or null.
  final FixedLocation? current;

  @override
  State<DeviceLocationPage> createState() => _DeviceLocationPageState();
}

class _DeviceLocationPageState extends State<DeviceLocationPage> {
  late final TextEditingController _lat = TextEditingController(text: widget.current == null ? '' : '${widget.current!.lat}');
  late final TextEditingController _lon = TextEditingController(text: widget.current == null ? '' : '${widget.current!.lon}');
  late final TextEditingController _label = TextEditingController(text: widget.current?.label ?? '');
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _lat.dispose();
    _lon.dispose();
    _label.dispose();
    super.dispose();
  }

  /// The two boxes as numbers inside the Earth's ranges, or null.
  (double, double)? _parsed() {
    final lat = double.tryParse(_lat.text.trim()), lon = double.tryParse(_lon.text.trim());
    if (lat == null || lon == null || !lat.isFinite || !lon.isFinite || lat.abs() > 90 || lon.abs() > 180) return null;
    return (lat, lon);
  }

  Future<void> _chooseOnMap() async {
    final pick = widget.env.pickSpot;
    if (pick == null) return;
    final p = _parsed();
    final got = await pick(context, p == null ? null : FixedLocation(lat: p.$1, lon: p.$2));
    if (got == null || !mounted) return;
    setState(() {
      _lat.text = got.lat.toStringAsFixed(6);
      _lon.text = got.lon.toStringAsFixed(6);
      if (_label.text.trim().isEmpty && got.label != null) _label.text = got.label!;
      _error = null;
    });
  }

  Future<void> _save() async {
    final p = _parsed();
    if (p == null) {
      setState(() => _error = 'Enter a latitude from -90 to 90 and a longitude from -180 to 180, or choose a spot on the map.');
      return;
    }
    await _run(() => widget.env.groups.sharing.setDeviceLocation(p.$1, p.$2, label: _label.text));
  }

  Future<void> _remove() => _run(() async {
        await widget.env.groups.sharing.clearDeviceLocation();
        return null;
      });

  Future<void> _run(Future<FixedLocation?> Function() f) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await f();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = e is CacheSearchException ? e.message : 'That did not work. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final field = const OutlineInputBorder();
    return SettingsPage(
      title: "This device's location",
      children: [
        const NoteText("This device has no GPS. Say where it is and the groups you share your location with will see this place, the same as a phone's."),
        if (widget.env.pickSpot != null)
          OutlinedButton.icon(
            key: const ValueKey('device-location-map'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            onPressed: _busy ? null : _chooseOnMap,
            icon: const Icon(Icons.map_outlined),
            label: const Text('Choose on the map'),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('device-location-lat'),
                controller: _lat,
                keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                decoration: InputDecoration(labelText: 'Latitude', hintText: '43.6150', border: field),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                key: const ValueKey('device-location-lon'),
                controller: _lon,
                keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                decoration: InputDecoration(labelText: 'Longitude', hintText: '-116.2023', border: field),
              ),
            ),
          ],
        ),
        TextField(
          key: const ValueKey('device-location-label'),
          controller: _label,
          maxLength: 80,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(labelText: 'Name (optional)', hintText: 'Home', border: field),
        ),
        if (_error != null) Text(_error!, key: const ValueKey('device-location-error'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
        FilledButton(
          key: const ValueKey('device-location-save'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: _busy ? null : _save,
          child: const Text('Save'),
        ),
        if (widget.current != null)
          TextButton(key: const ValueKey('device-location-remove'), onPressed: _busy ? null : _remove, child: const Text('Remove location')),
      ],
    );
  }
}
