import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/modules/live_room/live_room_controller.dart';
import 'package:simple_live_app/routes/route_path.dart';
import 'package:simple_live_app/services/ios_pip_service.dart';

/// Minimal contract so [IosPipSessionManager] can manage and unit-test
/// hosted live room sessions without spinning up native libmpv instances.
abstract class IosPipHostedRoom {
  Site get site;
  String get roomId;
  int? get iosPipHandle;
  bool get isIosPipActiveValue;
  set isIosPipActiveValue(bool value);
  bool get isIosPipStartingValue;
  set isIosPipStartingValue(bool value);
  bool get shouldSurvivePageUnmountForIosPip;
  bool get isFullScreenValue;
  void exitFull();
  void restoreDanmakuAfterPip();
  void pausePlaybackFromPip();
  void prepareForIosPipRouteRestore();
  void onIosLiveRoomPageMounted();
  void onIosLiveRoomPageDetachedForPip();
  Future<void> teardown();
}

/// Manages the lifecycle of the active iOS/iPadOS PiP live room session so
/// [LiveRoomController] survives popping `LiveRoomPage` and is seamlessly
/// reused when restoring from PiP.
class IosPipSessionManager {
  IosPipSessionManager({
    Future<void> Function(Site site, String roomId)? pushLiveRoom,
    void Function()? popLiveRoom,
    Future<void> Function(IosPipHostedRoom controller)? deleteController,
    Future<void> Function()? stopNativePip,
    Future<void> Function()? waitForFrame,
    bool Function()? isCurrentRouteLiveRoom,
  })  : _pushLiveRoom = pushLiveRoom ?? _defaultPushLiveRoom,
        _popLiveRoom = popLiveRoom ?? _defaultPopLiveRoom,
        _deleteController = deleteController ?? _defaultDeleteController,
        _stopNativePip = stopNativePip ?? IosPipService.stopPip,
        _waitForFrame = waitForFrame ?? _defaultWaitForFrame,
        _isCurrentRouteLiveRoom =
            isCurrentRouteLiveRoom ?? _defaultIsCurrentRouteLiveRoom;

  static final IosPipSessionManager instance = IosPipSessionManager();

  final Future<void> Function(Site site, String roomId) _pushLiveRoom;
  final void Function() _popLiveRoom;
  final Future<void> Function(IosPipHostedRoom controller) _deleteController;
  final Future<void> Function() _stopNativePip;
  final Future<void> Function() _waitForFrame;
  final bool Function() _isCurrentRouteLiveRoom;

  IosPipHostedRoom? _hostedController;
  int _mountedPageCount = 0;
  bool _isRestoringRoute = false;
  bool _restoredViaAppNavigation = false;

  IosPipHostedRoom? get hostedController => _hostedController;
  bool get isPageMounted => _mountedPageCount > 0;

  static bool isLiveRoomRouteName(String route) {
    return route.split('?').first == RoutePath.kLiveRoomDetail;
  }

  bool get hasActivePipSession {
    final c = _hostedController;
    return c != null && c.shouldSurvivePageUnmountForIosPip;
  }

  bool matchesActivePip(String siteId, String roomId) {
    final c = _hostedController;
    return c != null &&
        c.shouldSurvivePageUnmountForIosPip &&
        c.site.id == siteId &&
        c.roomId == roomId;
  }

  /// Called by `AppPages` route binding on iOS when navigating to
  /// [RoutePath.kLiveRoomDetail]. Returns the hosted controller if it matches
  /// so GetX reuses it instead of creating a duplicate.
  IosPipHostedRoom? claimHostedControllerIfMatching(
    String siteId,
    String roomId,
  ) {
    final c = _hostedController;
    if (c != null && c.site.id == siteId && c.roomId == roomId) {
      return c;
    }
    return null;
  }

  void clearIfHosted(IosPipHostedRoom controller) {
    if (identical(_hostedController, controller)) {
      _hostedController = null;
      _mountedPageCount = 0;
      _restoredViaAppNavigation = false;
    }
  }

  void onLiveRoomMounted(IosPipHostedRoom controller) {
    if (identical(_hostedController, controller)) {
      _mountedPageCount++;
    } else {
      _hostedController = controller;
      _mountedPageCount = 1;
    }
    controller.onIosLiveRoomPageMounted();
  }

  void onLiveRoomUnmounted(IosPipHostedRoom controller) {
    if (identical(_hostedController, controller)) {
      if (_mountedPageCount > 0) {
        _mountedPageCount--;
      }
      if (_mountedPageCount > 0) {
        // An outgoing pop transition disposed after a restored page mounted.
        return;
      }
    }
    if (controller.shouldSurvivePageUnmountForIosPip) {
      _hostedController = controller;
      controller.onIosLiveRoomPageDetachedForPip();
      return;
    }
    if (identical(_hostedController, controller)) {
      _hostedController = null;
      _mountedPageCount = 0;
    }
    unawaited(_deleteController(controller));
  }

  void onManualPipStarted(IosPipHostedRoom controller) {
    _hostedController = controller;
    if (controller.isFullScreenValue) {
      controller.exitFull();
    }
    if (_isCurrentRouteLiveRoom()) {
      _popLiveRoom();
    }
  }

  Future<bool> handleRestoreUserInterface(int? handle) async {
    final controller = _hostedController;
    if (controller == null) {
      return true;
    }
    if (handle != null &&
        controller.iosPipHandle != null &&
        controller.iosPipHandle != handle) {
      return true;
    }
    if (isPageMounted && _isCurrentRouteLiveRoom()) {
      controller.onIosLiveRoomPageMounted();
      return true;
    }
    if (_isRestoringRoute) {
      return true;
    }

    _isRestoringRoute = true;
    try {
      controller.prepareForIosPipRouteRestore();
      unawaited(_pushLiveRoom(controller.site, controller.roomId));
      await _waitForFrame();
      return true;
    } finally {
      _isRestoringRoute = false;
    }
  }

  Future<void> restoreActiveSessionFromAppNavigation() async {
    final controller = _hostedController;
    if (controller == null) {
      return;
    }
    _restoredViaAppNavigation = true;
    await handleRestoreUserInterface(controller.iosPipHandle);
    await _stopNativePip();
  }

  Future<void> closeActivePipSession() async {
    final controller = _hostedController;
    if (controller == null) {
      return;
    }
    _hostedController = null;
    _restoredViaAppNavigation = false;
    controller.isIosPipActiveValue = false;
    controller.isIosPipStartingValue = false;
    await _stopNativePip();
    await controller.teardown();
    await _deleteController(controller);
  }

  Future<void> handlePipStopped(
    IosPipHostedRoom controller, {
    required bool restored,
    required bool inBackground,
  }) async {
    controller.isIosPipActiveValue = false;
    controller.isIosPipStartingValue = false;

    final effectiveRestored = restored || _restoredViaAppNavigation;
    _restoredViaAppNavigation = false;

    if (!effectiveRestored && !isPageMounted) {
      clearIfHosted(controller);
      await _deleteController(controller);
      return;
    }

    if (!effectiveRestored && isPageMounted) {
      controller.pausePlaybackFromPip();
      controller.restoreDanmakuAfterPip();
      controller.onIosLiveRoomPageMounted();
      return;
    }

    controller.restoreDanmakuAfterPip();
    controller.onIosLiveRoomPageMounted();
  }

  static Future<void> _defaultPushLiveRoom(Site site, String roomId) async {
    await Get.toNamed(
      RoutePath.kLiveRoomDetail,
      arguments: site,
      parameters: {'roomId': roomId},
    );
  }

  static void _defaultPopLiveRoom() {
    Get.back();
  }

  static Future<void> _defaultDeleteController(
    IosPipHostedRoom controller,
  ) async {
    if (Get.isRegistered<LiveRoomController>() &&
        identical(Get.find<LiveRoomController>(), controller)) {
      await Get.delete<LiveRoomController>(force: true);
      return;
    }
    await controller.teardown();
  }

  static Future<void> _defaultWaitForFrame() async {
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    await completer.future.timeout(
      const Duration(milliseconds: 250),
      onTimeout: () {},
    );
  }

  static bool _defaultIsCurrentRouteLiveRoom() {
    return isLiveRoomRouteName(Get.currentRoute);
  }
}
