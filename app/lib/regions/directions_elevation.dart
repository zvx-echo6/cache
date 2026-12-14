import '../maps/layers/layer_def.dart';
import '../maps/layers/layer_engine.dart';
import 'region_catalogue.dart';

/// Offline heights for the route profile (including spoken crests and dips). Each region owns
/// an area in the elevation store; overlapping areas share the actual tiles and can be removed independently.
class DirectionsElevation {
  DirectionsElevation(this.engine);

  final LayerEngine engine;
  static const _prefix = 'Directions elevation · ';

  static bool owns(DownloadedArea area) => area.label.startsWith(_prefix);

  LayerDef? get _layer => engine.ready ? engine.profileElevation : null;
  String? get version {
    final def = _layer;
    if (def == null) return null;
    return '${def.id}/${def.profileZoom}/${engine.latestVersion(def.id) ?? ''}';
  }

  bool isCurrent(DownloadedArea area) {
    final def = _layer;
    if (def == null || engine.downloadLayerOf(area.layerId) != def.id ||
        area.minZoom != def.profileZoom || area.maxZoom != def.profileZoom) {
      return false;
    }
    final installed = engine.installedVersion(area);
    return installed == null || installed == (engine.latestVersion(def.id) ?? '');
  }

  Future<AreaEstimate?> plan(RegionRecord region, {List<List<List<double>>>? outline}) async {
    final def = _layer, bounds = region.bounds;
    if (def == null || bounds == null) return null;
    return engine.estimate(def.id, bounds, zoom: def.profileZoom, outline: outline);
  }

  // Serialize reservation of an area until the engine lists it. Other regions retry on
  // completion, connectivity change or the idle timer; a large inventory cannot start every job at once.
  bool _starting = false;

  Future<DownloadedArea?> ensure(RegionRecord region, {required String? previousId, required bool refresh,
      required bool anyway, List<List<List<double>>>? outline}) async {
    final def = _layer, bounds = region.bounds;
    if (def == null || bounds == null || _starting) return null;
    final label = '$_prefix${region.id}';
    final matches = engine.areasOf(def.id).where((a) => a.sharedFrom == null && a.label == label &&
        a.minZoom == def.profileZoom && a.maxZoom == def.profileZoom && a.bounds == bounds);
    final own = matches.where((a) => a.id == previousId).firstOrNull ?? matches.firstOrNull;
    if (own?.phase == AreaPhase.running) return refresh ? null : own;
    if (own != null && own.phase == AreaPhase.done && isCurrent(own) &&
        (!refresh || engine.installedVersion(own) != null)) {
      await _retireOldAreas(label, own);
      return own;
    }
    if (engine.allAreas.any((a) => engine.downloadLayerOf(a.layerId) == def.id && a.phase == AreaPhase.running)) return null;
    _starting = true;
    try {
      if (own != null) {
        await engine.update(own.id, anyway: anyway);
        return own;
      }
      return await engine.download(def.id, bounds, label: label, zoom: def.profileZoom, outline: outline, anyway: anyway);
    } finally {
      _starting = false;
    }
  }

  bool hasOldAreas(String regionId, String activeId) =>
      engine.allAreas.any((a) => a.sharedFrom == null && a.label == '$_prefix$regionId' && a.id != activeId);

  Future<void> _retireOldAreas(String label, DownloadedArea active) async {
    for (final area in engine.allAreas.where((a) => a.label == label && a.sharedFrom == null && a.id != active.id)) {
      await engine.delete(area.id);
    }
  }
}
