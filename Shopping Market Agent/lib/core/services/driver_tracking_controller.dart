import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/auth_controller.dart';
import '../../features/orders/data/orders_api.dart';
import '../../features/orders/data/orders_providers.dart';
import 'location_service.dart';

// Kept alive by the app root, independently of routes and order-list filters.
final driverTrackingControllerProvider = Provider<DriverTrackingController>((ref) {
  final api = ref.read(ordersApiProvider);
  final controller = DriverTrackingController(api);
  api.onDeliveryChanged = controller.refresh;
  ref.listen<AsyncValue<AgentSession>>(agentAuthControllerProvider,
      (_, next) => controller.updateSession(next.valueOrNull),
      fireImmediately: true);
  ref.onDispose(() {
    api.onDeliveryChanged = null;
    controller.stop();
  });
  return controller;
});

class DriverTrackingController {
  DriverTrackingController(this._api);

  final OrdersApi _api;
  AgentSession? _session;
  Timer? _timer;
  bool _allowed = false;
  bool _syncing = false;
  bool _pending = false;
  int _generation = 0;

  // Capture this when opening the dialog so an old dialog cannot grant consent
  // to a later login, even when it is the same driver.
  int get consentGeneration => _generation;

  void updateSession(AgentSession? session) {
    if (session?.isAuthenticated != true || session?.role != AgentRole.driver) {
      stop();
      return;
    }
    if (_session?.id != session!.id) stop();
    _session = session;
  }

  void allow(int generation) {
    if (generation != _generation || _session == null) return;
    _allowed = true;
    _timer ??= Timer.periodic(const Duration(seconds: 15), (_) => sync());
    unawaited(sync());
  }

  void stop() {
    _generation++;
    _allowed = false;
    _session = null;
    _pending = false;
    _timer?.cancel();
    _timer = null;
    unawaited(AgentLocationService.I.stop());
  }

  void refresh() {
    // Discard any pre-mutation fetch or pending OS permission result.
    _generation++;
    AgentLocationService.I.cancelPendingStart();
    unawaited(sync());
  }

  Future<void> sync() async {
    if (!_allowed || _session == null) return;
    if (_syncing) {
      _pending = true;
      return;
    }
    _syncing = true;
    final generation = _generation;
    final driverId = _session!.id;
    bool current() => generation == _generation && _allowed && _session != null;
    try {
      final orders = await _api.list(status: 'out_for_delivery');
      if (!current()) return;
      var assigned = false;
      // The list has no driver id: the name narrows the candidates, and the
      // detail id decides (names are not unique).
      for (final order in orders) {
        if (order.status != 'out_for_delivery' ||
            order.driverName != _session!.name) continue;
        final detail = await _api.get(order.id);
        if (!current()) return;
        if (detail.status == 'out_for_delivery' && detail.driverId == driverId) {
          assigned = true;
          break;
        }
      }
      if (assigned) {
        // Permission UI must not block a post-delivery sync.
        unawaited(AgentLocationService.I.start().catchError((Object e) {
          debugPrint('[Driver Tracking] start failed: $e');
        }));
      } else {
        await AgentLocationService.I.stop();
      }
    } catch (e) {
      // Offline/failed fetches leave the last confirmed tracking state intact.
      debugPrint('[Driver Tracking] sync failed: $e');
    } finally {
      _syncing = false;
      if (_pending) {
        _pending = false;
        unawaited(sync());
      }
    }
  }
}
