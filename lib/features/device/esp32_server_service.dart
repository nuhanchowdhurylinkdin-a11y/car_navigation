import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../directions/model/route_path.dart';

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
  static const Duration _positionInterval = Duration(milliseconds: 200);

  Esp32ServerService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  final connected = false.obs;
  final status = 'Starting TCP server'.obs;
  final mapStatus = 'No route sent'.obs;

  ServerSocket? _server;
  final Set<Socket> _clients = <Socket>{};
  RoutePath? _route;
  List<String> _roadLines = const [];
  LatLng? _origin;
  LatLng? _latestCarPosition;
  LatLng? _roadFetchCenter;
  bool _roadFetchInFlight = false;
  String? _latestPosition;
  bool _darkTheme = false;
  int _displayZoomLevel = 0;
  Timer? _positionTimer;
  int _routeGeneration = 0;

  @override
  void onInit() {
    super.onInit();
    start();
  }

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
    _route = route;
    _roadLines = const [];
    _roadFetchCenter = null;
    _roadFetchInFlight = false;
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
    unawaited(_loadNearbyRoads(generation));
    _broadcastPosition();
  }

  void updateTheme(bool dark) {
    if (_darkTheme == dark) return;
    _darkTheme = dark;
    for (final socket in _clients.toList()) {
      _writeTheme(socket);
    }
  }

  void adjustDisplayZoom(int direction) {
    if (direction == 0) return;
    final next = (_displayZoomLevel + direction).clamp(-4, 4).toInt();
    if (next == _displayZoomLevel) return;
    _displayZoomLevel = next;
    for (final socket in _clients.toList()) {
      _writeDisplayZoom(socket);
    }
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
            _distanceMeters(center, latest) >= 250) {
          unawaited(_loadNearbyRoads(generation));
        }
      }
    }
  }

  void updatePosition(
    LatLng? position,
    double headingDegrees,
    double speedMps,
  ) {
    if (position == null || _origin == null) return;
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
    final fetchedAt = _roadFetchCenter;
    if (fetchedAt != null &&
        !_roadFetchInFlight &&
        _distanceMeters(fetchedAt, position) >= 250) {
      unawaited(_loadNearbyRoads(_routeGeneration));
    }
  }

  @override
  void onClose() {
    _positionTimer?.cancel();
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
            _writeTheme(socket);
            _writeDisplayZoom(socket);
            _writeLines(socket, _buildMapSnapshot());
            _writePosition(socket);
          }
          if (reply.startsWith('ERR:')) {
            mapStatus.value = 'ESP32: $reply';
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

  void _drop(Socket socket) {
    _clients.remove(socket);
    socket.destroy();
    connected.value = _clients.isNotEmpty;
    status.value = connected.value ? 'ESP32 connected' : 'ESP32 disconnected';
  }

  void _broadcastMap() {
    final snapshot = _buildMapSnapshot();
    for (final socket in _clients.toList()) {
      _writeLines(socket, snapshot);
    }
  }

  void _broadcastPosition() {
    for (final socket in _clients.toList()) {
      _writePosition(socket);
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
