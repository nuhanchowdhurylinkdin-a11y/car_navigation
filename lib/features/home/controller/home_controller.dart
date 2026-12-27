import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:get/get.dart';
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
    } else if (state == NavigationState.idle &&
        previous != NavigationState.idle) {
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
