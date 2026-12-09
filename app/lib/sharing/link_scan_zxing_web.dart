import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'link_scan.dart';
import 'link_scan_camera.dart';
import 'link_scan_decode.dart';

/// The browser uses its own camera and a bundled, offline QR decoder. It never
/// uploads camera frames to the Linux host or downloads a decoder from a CDN.
class ZxingLinkScanner implements LinkScanner {
  @override
  Widget view({required void Function(String text) onText, required void Function(ScanProblem problem) onProblem}) =>
      _BrowserCamera(onText: onText, onProblem: onProblem);

  // Browser permission failures have their own explanation, without an Open
  // settings button: a page cannot open the browser's privileged site settings.
  @override
  Future<void> openSettings() async {}
}

class _BrowserCamera extends StatefulWidget {
  const _BrowserCamera({required this.onText, required this.onProblem});

  final void Function(String) onText;
  final void Function(ScanProblem) onProblem;

  @override
  State<_BrowserCamera> createState() => _BrowserCameraState();
}

class _BrowserCameraState extends State<_BrowserCamera> {
  late final LinkCameraSession<web.MediaStream> _camera;
  late final JSFunction _visibility;
  late final JSFunction _pageHide;
  final web.HTMLCanvasElement _canvas = web.document.createElement('canvas') as web.HTMLCanvasElement;
  web.HTMLVideoElement? _video;
  Timer? _frames;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _camera = LinkCameraSession(
      acquire: () => web.window.navigator.mediaDevices.getUserMedia(web.MediaStreamConstraints(
        audio: false.toJS,
        video: {'facingMode': 'environment', 'width': {'ideal': 640}, 'height': {'ideal': 480}}.jsify()!,
      )).toDart,
      release: (stream) {
        for (final track in stream.getTracks().toDart) {
          track.stop();
        }
      },
    );
    _visibility = ((web.Event _) {
      if (web.document.hidden) _fail(ScanProblem.paused);
    }).toJS;
    _pageHide = ((web.Event _) => _fail(ScanProblem.paused)).toJS;
    web.document.addEventListener('visibilitychange', _visibility);
    web.window.addEventListener('pagehide', _pageHide);
  }

  void _videoCreated(Object element) {
    if (!mounted) return;
    final video = element as web.HTMLVideoElement;
    _video = video;
    video
      ..muted = true
      ..autoplay = true
      ..setAttribute('playsinline', '')
      ..setAttribute('aria-label', 'Camera preview for scanning a Cache link code');
    video.style
      ..width = '100%'
      ..height = '100%'
      ..objectFit = 'contain'
      ..pointerEvents = 'none';
    unawaited(_start(video));
  }

  Future<void> _start(web.HTMLVideoElement video) async {
    if (_failed || !mounted) return;
    if (!web.window.isSecureContext) {
      _fail(ScanProblem.insecureContext);
      return;
    }
    if (web.document.hidden) {
      _fail(ScanProblem.paused);
      return;
    }
    web.MediaStream? stream;
    try {
      stream = await _camera.open();
      if (stream == null || !mounted || _failed) return;
      video.srcObject = stream;
      await video.play().toDart.timeout(const Duration(seconds: 10));
      if (!mounted || _failed || !_camera.owns(stream)) return;
      final active = stream;
      _frames = Timer.periodic(const Duration(milliseconds: 250), (_) => _readFrame(video, active));
    } on Object catch (error) {
      if (!mounted || _failed || (stream != null && !_camera.owns(stream))) return;
      var problem = ScanProblem.unavailable;
      try {
        final name = (error as web.DOMException).name;
        if (name == 'NotAllowedError' || name == 'SecurityError') problem = ScanProblem.browserDenied;
      } on Object {
        // Missing browser APIs and Dart errors have no DOMException name.
      }
      _fail(problem);
    }
  }

  void _readFrame(web.HTMLVideoElement video, web.MediaStream stream) {
    if (!mounted || _failed || !_camera.owns(stream)) return;
    if (web.document.hidden) {
      _fail(ScanProblem.paused);
      return;
    }
    if (!stream.getVideoTracks().toDart.any((track) => track.readyState == 'live')) {
      _fail(ScanProblem.unavailable);
      return;
    }
    if (video.readyState < 2 || video.videoWidth < 1 || video.videoHeight < 1) return;
    final scale = math.min(1.0, kLinkScanMaxDimension / math.max(video.videoWidth, video.videoHeight));
    final width = math.max(1, (video.videoWidth * scale).round());
    final height = math.max(1, (video.videoHeight * scale).round());
    _canvas
      ..width = width
      ..height = height;
    try {
      final context = _canvas.getContext('2d', {'willReadFrequently': true}.jsify()) as web.CanvasRenderingContext2D?;
      if (context == null) {
        _fail(ScanProblem.unavailable);
        return;
      }
      context.drawImage(video, 0, 0, width, height);
      final rgba = context.getImageData(0, 0, width, height).data.toDart;
      final text = decodeLinkQrRgba(width: width, height: height, rgba: rgba.buffer.asUint8List(rgba.offsetInBytes, rgba.lengthInBytes));
      if (text != null && mounted && !_failed) {
        if (scannedLinkCode(text) != null) _stop();
        widget.onText(text);
      }
    } on Object {
      _fail(ScanProblem.unavailable);
    }
  }

  void _stop() {
    _frames?.cancel();
    _frames = null;
    _camera.stop();
    _video?.pause();
    _video?.srcObject = null;
    // Discard the last captured pixels as soon as scanning ends.
    _canvas
      ..width = 0
      ..height = 0;
  }

  void _fail(ScanProblem problem) {
    if (_failed || !mounted) return;
    _failed = true;
    _stop();
    // The platform view can be created during a build. Let the surrounding scan
    // screen render its error/Retry controls on the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onProblem(problem);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    web.document.removeEventListener('visibilitychange', _visibility);
    web.window.removeEventListener('pagehide', _pageHide);
    _stop();
    _camera.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView.fromTagName(
    tagName: 'video',
    hitTestBehavior: PlatformViewHitTestBehavior.transparent,
    onElementCreated: _videoCreated,
  );
}
