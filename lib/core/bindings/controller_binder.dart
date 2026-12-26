import 'package:get/get.dart';
import 'package:http/http.dart' as http;

import '../../features/directions/controller/route_controller.dart';
import '../../features/directions/service/osrm_api_service.dart';
import '../../features/device/esp32_server_service.dart';
import '../../features/home/controller/home_controller.dart';
import '../../features/location/controller/location_controller.dart';
import '../../features/location/services/location_service.dart';
import '../../features/location/services/native_location_service.dart';
import '../../features/navigation/controller/navigation_controller.dart';
import '../config/flavor_config.dart';

class ControllerBinder extends Bindings {
  @override
  void dependencies() {
    Get.put<FlavorConfig>(FlavorConfig.fromAppFlavor(), permanent: true);
    Get.put<Esp32ServerService>(Esp32ServerService(), permanent: true);

    Get.lazyPut<LocationService>(() => NativeLocationService(), fenix: true);
    Get.lazyPut<LocationController>(
      () => LocationController(Get.find<LocationService>()),
      fenix: true,
    );
    Get.lazyPut<RouteController>(
      () => RouteController(
        OsrmApiService(
          baseUrl: Get.find<FlavorConfig>().routingBaseUrl,
          client: http.Client(),
        ),
        Get.find<LocationController>(),
      ),
      fenix: true,
    );
    Get.lazyPut<NavigationController>(
      () => NavigationController(Get.find<RouteController>()),
      fenix: true,
    );
    Get.lazyPut<HomeController>(
      () => HomeController(
        Get.find<LocationController>(),
        Get.find<RouteController>(),
        Get.find<NavigationController>(),
        Get.find<Esp32ServerService>(),
      ),
      fenix: true,
    );
  }
}
