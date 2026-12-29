import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../directions/model/route_path.dart';

class Esp32CapturedFrame {
  const Esp32CapturedFrame(this.jpeg, this.encodeMs);

  final Uint8List jpeg;
  final int encodeMs;
}

enum Esp32RenderMode { image, vector }

enum Esp32Vehicle { car, bike }

enum Esp32ImageResolution {
  low(120, 140),
  high(160, 186);

  const Esp32ImageResolution(this.width, this.height);
  final int width;
  final int height;
}

class Esp32DisplayConfig {
  const Esp32DisplayConfig({
    this.mode = Esp32RenderMode.image,
    this.vehicle = Esp32Vehicle.car,
    this.resolution = Esp32ImageResolution.low,
  });

  final Esp32RenderMode mode;
  final Esp32Vehicle vehicle;
  final Esp32ImageResolution resolution;

  Esp32DisplayConfig copyWith({
    Esp32RenderMode? mode,
    Esp32Vehicle? vehicle,
    Esp32ImageResolution? resolution,
  }) => Esp32DisplayConfig(
    mode: mode ?? this.mode,
    vehicle: vehicle ?? this.vehicle,
    resolution: resolution ?? this.resolution,
  );
}

/// Phone-side TCP server for the ESP32 display prototype.
///
/// The ESP32 connects to the phone hotspot gateway on port 3333. Route points
/// are converted to local metres relative to the first route point because
/// the small display cannot usefully render latitude/longitude directly.
class Esp32ServerService extends GetxService {
  static const int port = 3333;
  static const int _maxRoutePoints = 64;
  static const int _pointsPerMessage = 12;
  static const int _maxRoadLines = 24;
  static const int _roadRadiusMeters = 400;
  static const Duration _positionInterval = Duration(milliseconds: 40);
  static const Duration _imageFrameInterval = Duration(milliseconds: 40);
  static const Duration _imageAckTimeout = Duration(seconds: 2);
  static const Duration _imageErrorDrainDelay = Duration(milliseconds: 250);
  static const Duration _minRoadFetchInterval = Duration(seconds: 8);
  static const int maxJpegFrameBytes = 24576;
  static const int _base64ChunkLength = 512;

  Esp32ServerService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  final connected = false.obs;
  final status = 'Starting TCP server'.obs;
  final mapStatus = 'No route sent'.obs;
  final displayConfig = const Esp32DisplayConfig().obs;

  ServerSocket? _server;
  final Set<Socket> _clients = <Socket>{};
  final Set<Socket> _imageClients = <Socket>{};
  final Set<Socket> _configuredV2Clients = <Socket>{};
  final Map<Socket, int> _awaitingImageFrameAck = <Socket, int>{};
  final Map<Socket, Timer> _imageAckTimers = <Socket, Timer>{};
  final Map<Socket, DateTime> _imageFrameSentAt = <Socket, DateTime>{};
  final Map<Socket, int> _imageFrameEncodeMs = <Socket, int>{};
  final Map<Socket, int> _imageFrameSizes = <Socket, int>{};
  RoutePath? _route;
  List<String> _roadLines = const [];
  LatLng? _origin;
  LatLng? _latestCarPosition;
  LatLng? _roadFetchCenter;
  bool _roadFetchInFlight = false;
  DateTime? _lastRoadFetchAt;
  String? _latestPosition;
  bool _darkTheme = false;
  int _displayZoomLevel = 0;
  Timer? _positionTimer;
  Timer? _imageFrameTimer;
  Timer? _imageMetricsTimer;
  int _routeGeneration = 0;
  int _frameSequence = 0;
  DateTime? _lastFrameSentAt;
  DateTime? _retryNotBefore;
  bool _frameCaptureInFlight = false;
  bool _frameRequestedWhileBusy = false;
  int _imageSession = 0;
  Future<Esp32CapturedFrame?> Function()? _captureMapFrame;
  Future<void>? _configurationReady;
  int _metricsFrames = 0;
  int _metricsEncodeMs = 0;
  int _metricsSendToOkMs = 0;
  int _metricsJpegBytes = 0;

  @override
  void onInit() {
    super.onInit();
    _configurationReady = _loadDisplayConfig();
    start();
  }

  Future<void> _loadDisplayConfig() async {
    final preferences = await SharedPreferences.getInstance();
    final mode = preferences.getString('esp32_render_mode') == 'vector'
        ? Esp32RenderMode.vector
        : Esp32RenderMode.image;
    final vehicle = preferences.getString('esp32_vehicle') == 'bike'
        ? Esp32Vehicle.bike
        : Esp32Vehicle.car;
    final resolution = preferences.getString('esp32_resolution') == 'high'
        ? Esp32ImageResolution.high
        : Esp32ImageResolution.low;
    displayConfig.value = Esp32DisplayConfig(
      mode: mode,
      vehicle: vehicle,
      resolution: resolution,
    );
  }

  Future<void> waitForConfig() => _configurationReady ?? Future.value();

  Future<void> start() async {
    try {
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      _server = server;
      status.value = 'Listening on port $port';
      server.listen(
        _accept,
        onError: (Object error) {
          status.value = 'TCP server error';
        },
        onDone: () {
          connected.value = false;
          status.value = 'TCP server stopped';
        },
      );
    } on SocketException catch (error) {
      status.value = 'TCP bind failed: ${error.message}';
    }
  }

  void updateRoute(RoutePath? route) {
    final generation = ++_routeGeneration;
    _invalidatePendingCapture();
    _route = route;
    _roadLines = const [];
    _roadFetchCenter = null;
    _roadFetchInFlight = false;
    _lastRoadFetchAt = null;
    if (route == null || route.points.length < 2) {
      _origin = null;
      _latestCarPosition = null;
      _latestPosition = null;
      _broadcastMap();
      return;
    }

    _origin = route.points.first;
    _latestCarPosition = route.points.first;
    _latestPosition = null;
    mapStatus.value = 'Preparing route for ESP32';
    _broadcastMap();
    if (_captureMapFrame == null ||
        displayConfig.value.mode == Esp32RenderMode.vector) {
      unawaited(_loadNearbyRoads(generation));
    }
    _broadcastPosition();
  }

  void setMapFrameCapture(Future<Esp32CapturedFrame?> Function() capture) {
    _captureMapFrame = capture;
    _scheduleImageFrame();
  }

  Future<void> setDisplayConfig(Esp32DisplayConfig config) async {
    final previous = displayConfig.value;
    if (previous.mode == config.mode &&
        previous.vehicle == config.vehicle &&
        previous.resolution == config.resolution) {
      return;
    }
    displayConfig.value = config;
    _invalidatePendingCapture();
    _configuredV2Clients.clear();
    _clearImageFrameState();
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      'esp32_render_mode',
      config.mode == Esp32RenderMode.image ? 'image' : 'vector',
    );
    await preferences.setString(
      'esp32_vehicle',
      config.vehicle == Esp32Vehicle.car ? 'car' : 'bike',
    );
    await preferences.setString(
      'esp32_resolution',
      config.resolution == Esp32ImageResolution.high ? 'high' : 'low',
    );
    for (final socket in _imageClients.toList()) {
      await _sendConfigAndRefresh(socket);
    }
  }

  Future<void> _sendConfigAndRefresh(Socket socket) async {
    if (!_imageClients.contains(socket)) return;
    _configuredV2Clients.remove(socket);
    final config = displayConfig.value;
    final mode = config.mode == Esp32RenderMode.image ? 'I' : 'V';
    final width = config.resolution.width;
    final vehicle = config.vehicle == Esp32Vehicle.car ? 'C' : 'B';
    final theme = _darkTheme ? 'D' : 'L';
    // No flush() anywhere on this socket: while a flush is pending, Dart throws
    // StateError on every write()/add(), so position updates would be lost.
    socket.add(utf8.encode('CFG,$mode,$width,$vehicle,$theme\n'));
    if (!_imageClients.contains(socket)) return;
    _configuredV2Clients.add(socket);
    if (config.mode == Esp32RenderMode.image) {
      _scheduleImageFrame();
      if (_imageMetricsTimer == null) _startImageMetrics();
    } else {
      if (_route != null && _roadLines.isEmpty && !_roadFetchInFlight) {
        unawaited(_loadNearbyRoads(_routeGeneration));
      }
      if (_route == null || _route!.points.length < 2) {
        socket.add(utf8.encode('X\n'));
      } else {
        await _sendVectorSnapshot(socket);
      }
    }
  }

  Future<void> _sendVectorSnapshot(Socket socket) async {
    if (!_imageClients.contains(socket) ||
        !_configuredV2Clients.contains(socket) ||
        displayConfig.value.mode != Esp32RenderMode.vector ||
        _route == null ||
        _route!.points.length < 2) {
      return;
    }
    final lines = _buildMapSnapshot();
    final position = _latestPosition;
    if (position != null) lines.insert(1, position);
    socket.add(utf8.encode('${lines.join('\n')}\n'));
  }

  void refreshDisplay() {
    for (final socket in _imageClients.toList()) {
      if (displayConfig.value.mode == Esp32RenderMode.image) {
        _scheduleImageFrame();
      } else {
        unawaited(_sendVectorSnapshot(socket));
      }
    }
  }

  void updateTheme(bool dark) {
    if (_darkTheme == dark) return;
    _darkTheme = dark;
    for (final socket in _clients.toList()) {
      if (_imageClients.contains(socket)) {
        if (displayConfig.value.mode == Esp32RenderMode.image) {
          _scheduleImageFrame();
        } else {
          unawaited(_sendConfigAndRefresh(socket));
        }
      } else {
        _writeTheme(socket);
      }
    }
  }

  void adjustDisplayZoom(int direction) {
    if (direction == 0) return;
    final next = (_displayZoomLevel + direction).clamp(-4, 4).toInt();
    if (next == _displayZoomLevel) return;
    _displayZoomLevel = next;
    if (_imageClients.isNotEmpty) {
      for (final socket in _imageClients.toList()) {
        if (!_configuredV2Clients.contains(socket)) continue;
        if (displayConfig.value.mode == Esp32RenderMode.image) {
          _scheduleImageFrame();
        } else {
          socket.write('Z,$_displayZoomLevel\n');
        }
      }
    }
    for (final socket in _clients.toList()) {
      if (!_imageClients.contains(socket)) _writeDisplayZoom(socket);
    }
  }

  void _invalidatePendingCapture() {
    _imageSession++;
    _imageFrameTimer?.cancel();
    _imageFrameTimer = null;
    _retryNotBefore = null;
    _frameRequestedWhileBusy = false;
  }

  void stopImageStream() {
    _invalidatePendingCapture();
    _clearImageFrameState();
    for (final socket in _imageClients.toList()) {
      socket.write('X\n');
    }
  }

  void _clearImageFrameState() {
    for (final timer in _imageAckTimers.values) {
      timer.cancel();
    }
    _imageAckTimers.clear();
    _awaitingImageFrameAck.clear();
    _imageFrameSentAt.clear();
    _imageFrameEncodeMs.clear();
    _imageFrameSizes.clear();
    _imageMetricsTimer?.cancel();
    _imageMetricsTimer = null;
  }

  void _startImageMetrics() {
    _imageMetricsTimer?.cancel();
    _metricsFrames = 0;
    _metricsEncodeMs = 0;
    _metricsSendToOkMs = 0;
    _metricsJpegBytes = 0;
    _imageMetricsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final frames = _metricsFrames;
      final encodeMs = frames == 0 ? 0 : (_metricsEncodeMs / frames).round();
      final sendToOkMs = frames == 0
          ? 0
          : (_metricsSendToOkMs / frames).round();
      final jpegBytes = frames == 0 ? 0 : (_metricsJpegBytes / frames).round();
      debugPrint(
        'ESP32 perf: ${frames.toStringAsFixed(1)} fps, '
        'encode ${encodeMs}ms, send-to-OK ${sendToOkMs}ms, '
        'JPEG $jpegBytes bytes',
      );
      _metricsFrames = 0;
      _metricsEncodeMs = 0;
      _metricsSendToOkMs = 0;
      _metricsJpegBytes = 0;
    });
  }

  List<String> _buildMapSnapshot() {
    final route = _route;
    if (route == null || route.points.length < 2 || _origin == null) {
      return const ['M', 'E'];
    }

    final points = _sample(route.points, _maxRoutePoints);
    final lines = <String>['M', ..._roadLines];
    for (var start = 0; start < points.length; start += _pointsPerMessage) {
      final end = math.min(start + _pointsPerMessage, points.length);
      final fields = <String>['N'];
      for (var i = start; i < end; i++) {
        final local = _toLocal(points[i]);
        fields
          ..add(local.x.toStringAsFixed(1))
          ..add(local.y.toStringAsFixed(1));
      }
      lines.add(fields.join(','));
    }
    lines.add('E');
    mapStatus.value =
        'Sending ${_roadLines.length} roads, ${points.length} route points';
    return lines;
  }

  Future<void> _loadNearbyRoads(int generation) async {
    const endpoint = 'https://overpass-api.de/api/interpreter';
    if (_route == null || _roadFetchInFlight) return;
    final center = _latestCarPosition ?? _origin;
    if (center == null) return;
    _roadFetchInFlight = true;
    _roadFetchCenter = center;
    _lastRoadFetchAt = DateTime.now();
    var loaded = false;
    final query =
        '[out:json][timeout:20];'
        'way["highway"~"^(motorway|motorway_link|trunk|trunk_link|'
        'primary|primary_link|secondary|secondary_link|tertiary|'
        'tertiary_link|unclassified|residential|service|living_street|'
        'road)\$"](around:$_roadRadiusMeters,'
        '${center.latitude},${center.longitude});out geom;';

    try {
      final response = await _client
          .post(
            Uri.parse(endpoint),
            headers: const {
              'Content-Type': 'application/x-www-form-urlencoded',
              'User-Agent': 'NavTest/1.0 (com.nuhan.navtest)',
            },
            body: {'data': query},
          )
          .timeout(const Duration(seconds: 25));
      if (generation != _routeGeneration || response.statusCode != 200) return;

      final json = jsonDecode(response.body) as Map<String, dynamic>;
      final elements = json['elements'] as List<dynamic>? ?? const [];
      final candidates =
          <
            int,
            ({
              int roadClass,
              double distanceMeters,
              int sector,
              List<LatLng> points,
            })
          >{};
      const majorRoads = {
        'motorway',
        'motorway_link',
        'trunk',
        'trunk_link',
        'primary',
        'primary_link',
        'secondary',
        'secondary_link',
        'tertiary',
        'tertiary_link',
      };
      for (final rawElement in elements) {
        final element = rawElement as Map<String, dynamic>;
        if (element['type'] != 'way') continue;
        final tags = element['tags'] as Map<String, dynamic>? ?? const {};
        final highway = tags['highway'] as String?;
        if (highway == null) continue;
        final rawGeometry = element['geometry'] as List<dynamic>? ?? const [];
        final geometry = rawGeometry
            .whereType<Map<String, dynamic>>()
            .where((point) => point['lat'] is num && point['lon'] is num)
            .map(
              (point) => LatLng(
                (point['lat'] as num).toDouble(),
                (point['lon'] as num).toDouble(),
              ),
            )
            .toList(growable: false);
        if (geometry.length < 2) continue;
        final meanLatitude =
            geometry.map((point) => point.latitude).reduce((a, b) => a + b) /
            geometry.length;
        final meanLongitude =
            geometry.map((point) => point.longitude).reduce((a, b) => a + b) /
            geometry.length;
        final dx =
            (meanLongitude - center.longitude) *
            111320.0 *
            math.cos(center.latitude * math.pi / 180);
        final dy = (meanLatitude - center.latitude) * 110540.0;
        final sector = (dx >= 0 ? 1 : 0) + (dy >= 0 ? 2 : 0);
        candidates[element['id'] as int] = (
          roadClass: majorRoads.contains(highway) ? 2 : 1,
          sector: sector,
          distanceMeters: geometry
              .map((point) => _distanceMeters(center, point))
              .reduce(math.min),
          points: geometry,
        );
      }

      final roads = candidates.values.toList()
        ..sort((a, b) => a.distanceMeters.compareTo(b.distanceMeters));
      final lines = <String>[];
      final roadsBySector = List.generate(
        4,
        (_) =>
            <
              ({
                int roadClass,
                double distanceMeters,
                int sector,
                List<LatLng> points,
              })
            >[],
      );
      for (final road in roads) {
        roadsBySector[road.sector].add(road);
      }
      for (var rank = 0; rank < 3 && lines.length < _maxRoadLines; rank++) {
        for (var sector = 0; sector < roadsBySector.length; sector++) {
          final sectorRoads = roadsBySector[sector];
          if (rank >= sectorRoads.length) continue;
          final road = sectorRoads[rank];
          final roadPoints = _sample(road.points, 23);
          for (var start = 0; start < roadPoints.length - 1; start += 11) {
            if (lines.length >= _maxRoadLines) break;
            final end = math.min(start + 12, roadPoints.length);
            final fields = <String>['R', '${road.roadClass}'];
            for (final point in roadPoints.sublist(start, end)) {
              final local = _toLocal(point);
              fields
                ..add(local.x.toStringAsFixed(1))
                ..add(local.y.toStringAsFixed(1));
            }
            lines.add(fields.join(','));
            if (end == roadPoints.length) break;
          }
        }
      }
      if (generation != _routeGeneration) return;
      _roadLines = lines;
      mapStatus.value = 'Road data ready (${lines.length} road segments)';
      _broadcastMap();
      loaded = true;
    } on Object {
      // Keep the already-sent route on screen when Overpass is unavailable.
      if (generation == _routeGeneration) {
        status.value = 'Road data unavailable';
        mapStatus.value = 'Road data unavailable; route still sent';
      }
    } finally {
      if (generation == _routeGeneration) {
        _roadFetchInFlight = false;
        final latest = _latestCarPosition;
        if (loaded &&
            latest != null &&
            _roadFetchCooledDown &&
            _distanceMeters(center, latest) >= 250) {
          unawaited(_loadNearbyRoads(generation));
        }
      }
    }
  }

  bool get _roadFetchCooledDown {
    final last = _lastRoadFetchAt;
    return last == null ||
        DateTime.now().difference(last) >= _minRoadFetchInterval;
  }

  void updatePosition(
    LatLng? position,
    double headingDegrees,
    double speedMps,
  ) {
    if (position == null || _origin == null) return;
    if (_imageClients.isNotEmpty &&
        displayConfig.value.mode == Esp32RenderMode.image &&
        _imageMetricsTimer == null) {
      _startImageMetrics();
    }
    _latestCarPosition = position;
    final local = _toLocal(position);
    final heading = (headingDegrees % 360 + 360) % 360;
    _latestPosition =
        'P,${local.x.toStringAsFixed(1)},'
        '${local.y.toStringAsFixed(1)},${heading.toStringAsFixed(1)},'
        '${speedMps.toStringAsFixed(1)}';
    _positionTimer ??= Timer(_positionInterval, () {
      _positionTimer = null;
      _broadcastPosition();
    });
    _scheduleImageFrame();
    final fetchedAt = _roadFetchCenter;
    if (fetchedAt != null &&
        !_roadFetchInFlight &&
        _roadFetchCooledDown &&
        _distanceMeters(fetchedAt, position) >= 250) {
      unawaited(_loadNearbyRoads(_routeGeneration));
    }
  }

  @override
  void onClose() {
    _positionTimer?.cancel();
    _imageFrameTimer?.cancel();
    _imageMetricsTimer?.cancel();
    for (final timer in _imageAckTimers.values) {
      timer.cancel();
    }
    _imageAckTimers.clear();
    _server?.close();
    _client.close();
    for (final socket in _clients.toList()) {
      socket.destroy();
    }
    _clients.clear();
    super.onClose();
  }

  void _accept(Socket socket) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    _clients.add(socket);
    connected.value = true;
    status.value = 'ESP32 connected';
    mapStatus.value = 'ESP32 connected; waiting for handshake';
    var replyBuffer = '';
    socket.listen(
      (data) {
        replyBuffer += utf8.decode(data, allowMalformed: true);
        final replies = replyBuffer.split('\n');
        replyBuffer = replies.removeLast();
        for (final rawReply in replies) {
          final reply = rawReply.trim();
          if (reply == 'HELLO,1') {
            mapStatus.value = 'Sending current map to ESP32';
            if (_route != null && _roadLines.isEmpty && !_roadFetchInFlight) {
              unawaited(_loadNearbyRoads(_routeGeneration));
            }
            _writeTheme(socket);
            _writeDisplayZoom(socket);
            _writeLines(socket, _buildMapSnapshot());
            _writePosition(socket);
          } else if (reply == 'HELLO,2') {
            unawaited(_handleV2Hello(socket));
          } else if (reply.startsWith('OK F,')) {
            final frameId = int.tryParse(reply.substring('OK F,'.length));
            if (_awaitingImageFrameAck[socket] == frameId) {
              _awaitingImageFrameAck.remove(socket);
              _imageAckTimers.remove(socket)?.cancel();
              final sentAt = _imageFrameSentAt.remove(socket);
              final encodeMs = _imageFrameEncodeMs.remove(socket) ?? 0;
              final jpegBytes = _imageFrameSizes.remove(socket) ?? 0;
              _retryNotBefore = null;
              final ackMs = sentAt == null
                  ? -1
                  : DateTime.now().difference(sentAt).inMilliseconds;
              if (ackMs >= 0) {
                _metricsFrames++;
                _metricsEncodeMs += encodeMs;
                _metricsSendToOkMs += ackMs;
                _metricsJpegBytes += jpegBytes;
              }
              mapStatus.value = 'ESP32 map image updated';
              if (_frameRequestedWhileBusy) _scheduleImageFrame();
            }
          }
          if (reply.startsWith('ERR:')) {
            mapStatus.value = 'ESP32: $reply';
            if (_awaitingImageFrameAck.remove(socket) != null) {
              _imageAckTimers.remove(socket)?.cancel();
              _imageFrameSentAt.remove(socket);
              _imageFrameEncodeMs.remove(socket);
              _imageFrameSizes.remove(socket);
              _retryNotBefore = DateTime.now().add(_imageErrorDrainDelay);
              _frameRequestedWhileBusy = true;
              _scheduleImageFrame();
            }
          } else if (reply == 'OK E') {
            mapStatus.value = 'ESP32 map updated';
          }
        }
      },
      onError: (Object _) => _drop(socket),
      onDone: () => _drop(socket),
      cancelOnError: true,
    );
  }

  Future<void> _handleV2Hello(Socket socket) async {
    await _configurationReady;
    if (!_clients.contains(socket)) return;
    _invalidatePendingCapture();
    for (final timer in _imageAckTimers.values) {
      timer.cancel();
    }
    _imageAckTimers.clear();
    _awaitingImageFrameAck.clear();
    _imageFrameSentAt.clear();
    _imageFrameEncodeMs.clear();
    _imageFrameSizes.clear();
    _imageClients.add(socket);
    await _sendConfigAndRefresh(socket);
  }

  void _drop(Socket socket) {
    _clients.remove(socket);
    _imageClients.remove(socket);
    _configuredV2Clients.remove(socket);
    _awaitingImageFrameAck.remove(socket);
    _imageAckTimers.remove(socket)?.cancel();
    _imageFrameSentAt.remove(socket);
    _imageFrameEncodeMs.remove(socket);
    _imageFrameSizes.remove(socket);
    socket.destroy();
    if (_imageClients.isEmpty) {
      _invalidatePendingCapture();
      _imageMetricsTimer?.cancel();
      _imageMetricsTimer = null;
    }
    connected.value = _clients.isNotEmpty;
    status.value = connected.value ? 'ESP32 connected' : 'ESP32 disconnected';
  }

  void _broadcastMap() {
    final snapshot = _buildMapSnapshot();
    final hasRoute = _route != null && _route!.points.length >= 2;
    if (!hasRoute && _imageClients.isNotEmpty) stopImageStream();
    for (final socket in _clients.toList()) {
      if (_imageClients.contains(socket)) {
        if (!_configuredV2Clients.contains(socket)) continue;
        if (hasRoute) {
          if (displayConfig.value.mode == Esp32RenderMode.image) {
            _scheduleImageFrame();
          } else {
            unawaited(_sendVectorSnapshot(socket));
          }
        }
      } else {
        _writeLines(socket, snapshot);
      }
    }
  }

  void _broadcastPosition() {
    for (final socket in _clients.toList()) {
      if (_imageClients.contains(socket)) {
        if (!_configuredV2Clients.contains(socket)) continue;
        if (displayConfig.value.mode == Esp32RenderMode.image) {
          _scheduleImageFrame();
        } else {
          _writePosition(socket);
        }
      } else {
        _writePosition(socket);
      }
    }
  }

  void _scheduleImageFrame() {
    if (_imageClients.isEmpty ||
        !_imageClients.any(_configuredV2Clients.contains) ||
        displayConfig.value.mode != Esp32RenderMode.image ||
        _captureMapFrame == null ||
        _route == null ||
        _route!.points.length < 2) {
      return;
    }
    if (_imageClients.any(_awaitingImageFrameAck.containsKey)) {
      _frameRequestedWhileBusy = true;
      return;
    }
    if (_frameCaptureInFlight) {
      _frameRequestedWhileBusy = true;
      return;
    }
    if (_imageFrameTimer != null) return;

    final now = DateTime.now();
    final elapsed = _lastFrameSentAt == null
        ? _imageFrameInterval
        : now.difference(_lastFrameSentAt!);
    var delay = elapsed >= _imageFrameInterval
        ? Duration.zero
        : _imageFrameInterval - elapsed;
    final retryAt = _retryNotBefore;
    if (retryAt != null) {
      final retryDelay = retryAt.difference(now);
      if (retryDelay > delay) delay = retryDelay;
      if (retryDelay <= Duration.zero) _retryNotBefore = null;
    }
    _imageFrameTimer = Timer(delay, () {
      _imageFrameTimer = null;
      unawaited(_captureAndSendImageFrame());
    });
  }

  Future<void> _captureAndSendImageFrame() async {
    final capture = _captureMapFrame;
    if (capture == null || _imageClients.isEmpty || _frameCaptureInFlight) {
      return;
    }
    if (_imageClients.any(_awaitingImageFrameAck.containsKey)) {
      _frameRequestedWhileBusy = true;
      return;
    }
    _frameCaptureInFlight = true;
    _frameRequestedWhileBusy = false;
    final session = _imageSession;
    try {
      final capturedFrame = await capture();
      if (capturedFrame == null || capturedFrame.jpeg.isEmpty) return;
      if (session != _imageSession || _imageClients.isEmpty) return;
      final jpeg = capturedFrame.jpeg;
      final jpegEncodeMs = capturedFrame.encodeMs;
      if (jpeg.length > maxJpegFrameBytes) {
        mapStatus.value = 'Map image too large (${jpeg.length} bytes)';
        return;
      }

      _frameSequence = (_frameSequence + 1) & 0xFFFFFFFF;
      if (_frameSequence == 0) _frameSequence = 1;
      final frameId = _frameSequence;
      final encoded = await compute(_encodeJpegAsBase64, jpeg);
      if (session != _imageSession || _imageClients.isEmpty) return;
      final packet = StringBuffer('I,$frameId,${jpeg.length}\n');
      for (var start = 0; start < encoded.length; start += _base64ChunkLength) {
        final end = math.min(start + _base64ChunkLength, encoded.length);
        packet
          ..write('J,$frameId,')
          ..write(encoded.substring(start, end))
          ..write('\n');
      }
      packet.write('F,$frameId\n');
      final frameBytes = utf8.encode(packet.toString());
      final sockets = _imageClients
          .where(_configuredV2Clients.contains)
          .toList();
      _lastFrameSentAt = DateTime.now();
      mapStatus.value = 'Sending map image (${jpeg.length} bytes)';
      for (final socket in sockets) {
        _awaitingImageFrameAck[socket] = frameId;
        final sentAt = DateTime.now();
        _imageFrameSentAt[socket] = sentAt;
        _imageFrameEncodeMs[socket] = jpegEncodeMs;
        _imageFrameSizes[socket] = jpeg.length;
        _imageAckTimers[socket]?.cancel();
        _imageAckTimers[socket] = Timer(_imageAckTimeout, () {
          if (_awaitingImageFrameAck[socket] != frameId) return;
          _awaitingImageFrameAck.remove(socket);
          _imageAckTimers.remove(socket);
          _imageFrameSentAt.remove(socket);
          _imageFrameEncodeMs.remove(socket);
          _imageFrameSizes.remove(socket);
          mapStatus.value = 'ESP32 frame $frameId timed out; retrying latest';
          _frameRequestedWhileBusy = true;
          _scheduleImageFrame();
        });
        socket.add(frameBytes);
      }
    } on Object catch (error) {
      status.value = 'Map image capture failed: $error';
      for (final socket in _imageClients) {
        _awaitingImageFrameAck.remove(socket);
        _imageAckTimers.remove(socket)?.cancel();
        _imageFrameSentAt.remove(socket);
        _imageFrameEncodeMs.remove(socket);
        _imageFrameSizes.remove(socket);
      }
      _frameRequestedWhileBusy = false;
    } finally {
      _frameCaptureInFlight = false;
      if (_frameRequestedWhileBusy) _scheduleImageFrame();
    }
  }

  void _writePosition(Socket socket) {
    final position = _latestPosition;
    if (position == null) return;
    socket.write('$position\n');
  }

  void _writeTheme(Socket socket) {
    socket.write(_darkTheme ? 'C,D\n' : 'C,L\n');
  }

  void _writeDisplayZoom(Socket socket) {
    socket.write('Z,$_displayZoomLevel\n');
  }

  void _writeLines(Socket socket, List<String> lines) {
    if (lines.isEmpty) return;
    socket.write('${lines.join('\n')}\n');
  }

  MapPoint _toLocal(LatLng point) {
    final origin = _origin!;
    final meanLatitudeRadians = origin.latitude * math.pi / 180;
    final x =
        (point.longitude - origin.longitude) *
        111320.0 *
        math.cos(meanLatitudeRadians);
    final y = (point.latitude - origin.latitude) * 110540.0;
    return MapPoint(x, y);
  }

  double _distanceMeters(LatLng a, LatLng b) {
    final meanLatitude = (a.latitude + b.latitude) * math.pi / 360;
    final dx = (b.longitude - a.longitude) * 111320 * math.cos(meanLatitude);
    final dy = (b.latitude - a.latitude) * 110540;
    return math.sqrt(dx * dx + dy * dy);
  }

  List<LatLng> _sample(List<LatLng> points, int maxPoints) {
    if (points.length <= maxPoints) return points;
    return List<LatLng>.generate(maxPoints, (index) {
      final sourceIndex = (index * (points.length - 1) / (maxPoints - 1))
          .round();
      return points[sourceIndex];
    }, growable: false);
  }
}

class MapPoint {
  const MapPoint(this.x, this.y);

  final double x;
  final double y;
}

String _encodeJpegAsBase64(Uint8List jpeg) => base64Encode(jpeg);