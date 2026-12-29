import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:get/get.dart';
import 'package:image/image.dart' as img;
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../../../core/network/reporting_http_client.dart';
import '../../../core/utils/constants/map_constants.dart';
import '../../device/esp32_server_service.dart';
import '../../directions/controller/route_controller.dart';
import '../../directions/model/route_path.dart';
import '../../location/controller/location_controller.dart';
import '../../location/models/geo_position.dart';
import '../../navigation/controller/navigation_controller.dart';
import '../../navigation/logic/navigation_simulator.dart';

class HomeController extends GetxController {
  HomeController(this.location, this.route, this.navigation, this.esp32);

  static const double userZoom = 16;
  static const double carZoom = 17;
  static const EdgeInsets routePadding = EdgeInsets.fromLTRB(48, 96, 48, 340);

  final LocationController location;
  final RouteController route;
  final NavigationController navigation;
  final Esp32ServerService esp32;
  final mapController = MapController();
  final mapFrameBoundaryKey = GlobalKey();
  final isFollowingCar = true.obs;
  final allowExitPop = false.obs;

  final tilesUnavailable = false.obs;

  late final http.Client _tileHttpClient = ReportingHttpClient(
    http.Client(),
    onReachable: _onTilesReachable,
    onUnreachable: _onTilesUnreachable,
  );
  late final TileProvider tileProvider = NetworkTileProvider(
    httpClient: _tileHttpClient,
    silenceExceptions: true,
  );
  final _tileReset = StreamController<void>.broadcast();

  Stream<void> get tileReset => _tileReset.stream;

  Worker? _firstFixWorker;
  Worker? _routeWorker;
  Worker? _carWorker;
  Worker? _navStateWorker;
  Timer? _exitPopTimer;
  bool _centeredOnUser = false;
  NavigationState _lastNavState = NavigationState.idle;

  @override
  void onInit() {
    super.onInit();
    esp32.setMapFrameCapture(captureEsp32MapFrame);
    // Only jump to the user on the first fix, so later updates don't fight the user panning.
    _firstFixWorker = ever<GeoPosition?>(location.position, (fix) {
      if (fix == null || _centeredOnUser || isClosed) return;
      _centeredOnUser = true;
      mapController.move(fix.latLng, userZoom);
    });
    _routeWorker = ever<RoutePath?>(route.path, (path) {
      esp32.updateRoute(path);
      if (path == null || isClosed) return;
      fitRoute(path);
    });
    _carWorker = ever<LatLng?>(navigation.carPosition, (car) {
      if (car == null) return;
      esp32.updatePosition(
        car,
        navigation.carBearing.value,
        navigation.currentSpeedMps,
      );
      if (!navigation.isActive || !isFollowingCar.value || isClosed) return;
      mapController.move(car, mapController.camera.zoom);
    });
    _navStateWorker = ever<NavigationState>(
      navigation.state,
      _onNavigationState,
    );
    esp32.updateRoute(route.path.value);
    esp32.updatePosition(
      navigation.carPosition.value,
      navigation.carBearing.value,
      navigation.currentSpeedMps,
    );
  }

  @override
  void onClose() {
    _firstFixWorker?.dispose();
    _firstFixWorker = null;
    _routeWorker?.dispose();
    _routeWorker = null;
    _carWorker?.dispose();
    _carWorker = null;
    _navStateWorker?.dispose();
    _navStateWorker = null;
    _exitPopTimer?.cancel();
    _exitPopTimer = null;
    mapController.dispose();
    _tileHttpClient.close();
    _tileReset.close();
    super.onClose();
  }

  Future<Esp32CapturedFrame?> captureEsp32MapFrame() async {
    await SchedulerBinding.instance.endOfFrame;
    final renderObject = mapFrameBoundaryKey.currentContext?.findRenderObject();
    if (renderObject is! RenderRepaintBoundary || !renderObject.hasSize) {
      return null;
    }
    if (renderObject.debugNeedsPaint) {
      await SchedulerBinding.instance.endOfFrame;
      if (renderObject.debugNeedsPaint) return null;
    }

    const frameWidth = 240;
    const frameHeight = 280;
    const esp32CarScreenY = frameHeight * 0.72;
    const esp32MapScale = 1.2;
    final sourceImage = await renderObject.toImage(pixelRatio: 1);
    try {
      final car = navigation.carPosition.value;
      final mapCenter = car ?? mapController.camera.center;
      final carOffset = mapController.camera.latLngToScreenOffset(mapCenter);
      final headingRadians = navigation.carBearing.value * math.pi / 180.0;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)
        ..drawColor(const ui.Color(0xFFF5F3EE), ui.BlendMode.src);
      canvas
        ..translate(frameWidth / 2, esp32CarScreenY)
        ..scale(esp32MapScale)
        ..rotate(-headingRadians)
        ..drawImage(
          sourceImage,
          ui.Offset(-carOffset.dx, -carOffset.dy),
          ui.Paint()..filterQuality = ui.FilterQuality.medium,
        );
      final picture = recorder.endRecording();
      final croppedImage = await picture.toImage(frameWidth, frameHeight);
      picture.dispose();
      try {
        final raw = await croppedImage.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (raw == null) return null;
        final rgba = raw.buffer.asUint8List(
          raw.offsetInBytes,
          raw.lengthInBytes,
        );
        final resolution = esp32.displayConfig.value.resolution;
        final encodeTimer = Stopwatch()..start();
        final jpeg = resolution == Esp32ImageResolution.low
            ? await compute(_encodeEsp32LowJpeg, rgba)
            : await compute(_encodeEsp32HighJpeg, rgba);
        encodeTimer.stop();
        if (jpeg == null) return null;
        return Esp32CapturedFrame(jpeg, encodeTimer.elapsedMilliseconds);
      } finally {
        croppedImage.dispose();
      }
    } finally {
      sourceImage.dispose();
    }
  }

  void recenterOnUser() {
    final fix = location.position.value;
    if (fix != null) mapController.move(fix.latLng, userZoom);
  }

  void _onTilesUnreachable() {
    if (!isClosed) tilesUnavailable.value = true;
  }

  void _onTilesReachable() {
    if (isClosed || !tilesUnavailable.value) return;
    tilesUnavailable.value = false;
    _tileReset.add(null);
  }

  void onMapGesture() {
    if (navigation.isActive) isFollowingCar.value = false;
  }

  void recenterOnCar() {
    final car = navigation.carPosition.value;
    if (car == null) return;
    isFollowingCar.value = true;
    mapController.move(car, carZoom);
  }

  void startNavigation() => navigation.start();

  void driveAgain() => navigation.restart();

  void chooseNewDestination() {
    navigation.reset();
    route.clearDestination();
  }

  void _onNavigationState(NavigationState state) {
    if (isClosed) return;
    esp32.updatePosition(
      navigation.carPosition.value,
      navigation.carBearing.value,
      navigation.currentSpeedMps,
    );
    final previous = _lastNavState;
    _lastNavState = state;
    if (previous == NavigationState.idle && state == NavigationState.running) {
      recenterOnCar();
      esp32.refreshDisplay();
    } else if (state == NavigationState.idle &&
        previous != NavigationState.idle) {
      esp32.stopImageStream();
      isFollowingCar.value = true;
      final path = route.path.value;
      if (path != null) fitRoute(path);
    }
  }

  void zoomIn() => _zoomBy(1);

  void zoomOut() => _zoomBy(-1);

  void onMyLocationPressed() {
    if (location.hasLocation) {
      recenterOnUser();
    } else {
      useMyLocationInstead();
    }
  }

  void useMyLocationInstead() {
    route.exitManualMode();
    location.useMyLocation();
  }

  bool get hasBackStep =>
      navigation.isActive ||
      route.status.value != RouteStatus.idle ||
      route.destination.value != null ||
      route.manualMode.value ||
      location.status.value == LocationStatus.requestingPermission ||
      location.status.value == LocationStatus.locating ||
      (location.status.value == LocationStatus.ready && location.hasLocation);

  /// Handles Android/system back as a step back through the setup flow.
  bool handleBack() {
    if (navigation.isActive) return true;

    final routeStatus = route.status.value;
    if (routeStatus != RouteStatus.idle || route.destination.value != null) {
      route.clearDestination();
      return true;
    }

    if (route.manualMode.value) {
      route.exitManualMode();
      location.returnToSetup();
      return true;
    }

    if (location.status.value == LocationStatus.requestingPermission ||
        location.status.value == LocationStatus.locating) {
      location.cancelLocationRequest();
      return true;
    }

    if (location.status.value == LocationStatus.ready && location.hasLocation) {
      location.returnToSetup();
      return true;
    }

    return false;
  }

  void armExitOnNextBack() {
    _exitPopTimer?.cancel();
    allowExitPop.value = true;
    _exitPopTimer = Timer(const Duration(seconds: 2), () {
      if (!isClosed) allowExitPop.value = false;
    });
  }

  void _zoomBy(double delta) {
    esp32.adjustDisplayZoom(delta > 0 ? 1 : -1);
    final camera = mapController.camera;
    final zoom = (camera.zoom + delta).clamp(
      MapConstants.minZoom,
      MapConstants.maxZoom,
    );
    mapController.move(camera.center, zoom.toDouble());
  }

  void fitRoute(RoutePath path) {
    if (path.points.length < 2) return;
    mapController.fitCamera(
      CameraFit.coordinates(
        coordinates: path.points,
        padding: routePadding,
        maxZoom: 17,
      ),
    );
  }
}

Uint8List? _encodeEsp32LowJpeg(Uint8List rgba) =>
    _encodeEsp32JpegFrame(rgba, 120, 140);

Uint8List? _encodeEsp32HighJpeg(Uint8List rgba) =>
    _encodeEsp32JpegFrame(rgba, 160, 186);

Uint8List? _encodeEsp32JpegFrame(Uint8List rgba, int width, int height) {
  final logicalImage = img.Image.fromBytes(
    width: 240,
    height: 280,
    bytes: rgba.buffer,
    bytesOffset: rgba.offsetInBytes,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  final outputImage = img.copyResize(
    logicalImage,
    width: width,
    height: height,
    interpolation: img.Interpolation.average,
  );
  for (final quality in const [65, 55, 45, 35, 25, 15]) {
    final jpeg = img.encodeJpg(
      outputImage,
      quality: quality,
      chroma: img.JpegChroma.yuv444,
    );
    if (jpeg.length <= Esp32ServerService.maxJpegFrameBytes) return jpeg;
  }
  return null;
}
