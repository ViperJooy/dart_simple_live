import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/services/ios_pip_session_manager.dart';
import 'package:simple_live_core/simple_live_core.dart';

class _FakeHostedRoom implements IosPipHostedRoom {
  _FakeHostedRoom({
    required this.site,
    required this.roomId,
  });

  @override
  final Site site;

  @override
  final String roomId;

  @override
  int? iosPipHandle = 1001;

  @override
  bool isIosPipActiveValue = false;

  @override
  bool isIosPipStartingValue = false;

  @override
  bool get shouldSurvivePageUnmountForIosPip =>
      isIosPipActiveValue || isIosPipStartingValue;

  @override
  bool isFullScreenValue = false;

  int exitFullCalls = 0;
  int restoreDanmakuCalls = 0;
  int pauseCalls = 0;
  int prepareRestoreCalls = 0;
  int mountedCalls = 0;
  int detachedCalls = 0;
  int teardownCalls = 0;

  @override
  void exitFull() {
    exitFullCalls++;
    isFullScreenValue = false;
  }

  @override
  void restoreDanmakuAfterPip() {
    restoreDanmakuCalls++;
  }

  @override
  void pausePlaybackFromPip() {
    pauseCalls++;
  }

  @override
  void prepareForIosPipRouteRestore() {
    prepareRestoreCalls++;
  }

  @override
  void onIosLiveRoomPageMounted() {
    mountedCalls++;
  }

  @override
  void onIosLiveRoomPageDetachedForPip() {
    detachedCalls++;
  }

  @override
  Future<void> teardown() async {
    teardownCalls++;
  }
}

Site _fakeSite(String id) => Site(
      id: id,
      name: id,
      logo: '',
      liveSite: BiliBiliSite(),
    );

void main() {
  group('IosPipSessionManager', () {
    late List<String> events;
    late bool isLiveRoomRoute;
    late List<_FakeHostedRoom> deletedRooms;
    late List<String> pushedRooms;
    late int popCount;
    late int stopPipCount;
    late IosPipSessionManager manager;

    setUp(() {
      events = [];
      isLiveRoomRoute = true;
      deletedRooms = [];
      pushedRooms = [];
      popCount = 0;
      stopPipCount = 0;
      manager = IosPipSessionManager(
        pushLiveRoom: (site, roomId) async {
          pushedRooms.add('${site.id}:$roomId');
          events.add('push:${site.id}:$roomId');
        },
        popLiveRoom: () {
          popCount++;
          isLiveRoomRoute = false;
          events.add('pop');
        },
        deleteController: (controller) async {
          deletedRooms.add(controller as _FakeHostedRoom);
          events.add('delete:${controller.site.id}:${controller.roomId}');
        },
        stopNativePip: () async {
          stopPipCount++;
          events.add('stopPip');
        },
        waitForFrame: () async {
          events.add('waitFrame');
        },
        isCurrentRouteLiveRoom: () => isLiveRoomRoute,
      );
    });

    test('normal enter and exit without PiP disposes controller', () async {
      final room = _FakeHostedRoom(site: _fakeSite('bilibili'), roomId: '1');
      manager.onLiveRoomMounted(room);
      expect(room.mountedCalls, 1);
      expect(manager.isPageMounted, isTrue);

      manager.onLiveRoomUnmounted(room);
      await Future<void>.delayed(Duration.zero);

      expect(manager.isPageMounted, isFalse);
      expect(manager.hostedController, isNull);
      expect(deletedRooms, [room]);
      expect(room.detachedCalls, 0);
    });

    test('manual PiP start exits fullscreen, pops page, keeps controller alive',
        () async {
      final room = _FakeHostedRoom(site: _fakeSite('huya'), roomId: '2')
        ..isFullScreenValue = true
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);

      manager.onManualPipStarted(room);
      expect(room.exitFullCalls, 1);
      expect(room.isFullScreenValue, isFalse);
      expect(popCount, 1);

      manager.onLiveRoomUnmounted(room);
      await Future<void>.delayed(Duration.zero);

      expect(manager.isPageMounted, isFalse);
      expect(manager.hostedController, same(room));
      expect(manager.hasActivePipSession, isTrue);
      expect(room.detachedCalls, 1);
      expect(deletedRooms, isEmpty);
    });

    test('restore UI refreshes keys, pushes same room, waits one frame',
        () async {
      final room = _FakeHostedRoom(site: _fakeSite('douyu'), roomId: '3')
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);
      manager.onManualPipStarted(room);
      manager.onLiveRoomUnmounted(room);

      final claimed = manager.claimHostedControllerIfMatching('douyu', '3');
      expect(claimed, same(room));
      expect(manager.claimHostedControllerIfMatching('douyu', '99'), isNull);

      final ok = await manager.handleRestoreUserInterface(room.iosPipHandle);
      expect(ok, isTrue);
      expect(room.prepareRestoreCalls, 1);
      expect(pushedRooms, ['douyu:3']);
      expect(events, containsAllInOrder(['push:douyu:3', 'waitFrame']));
    });

    test('closing PiP while detached disposes hosted controller', () async {
      final room = _FakeHostedRoom(site: _fakeSite('douyin'), roomId: '4')
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);
      manager.onManualPipStarted(room);
      manager.onLiveRoomUnmounted(room);

      await manager.handlePipStopped(
        room,
        restored: false,
        inBackground: false,
      );

      expect(room.isIosPipActiveValue, isFalse);
      expect(room.isIosPipStartingValue, isFalse);
      expect(manager.hostedController, isNull);
      expect(deletedRooms, [room]);
      expect(room.pauseCalls, 0);
    });

    test('closing PiP while mounted pauses playback without disposing',
        () async {
      final room = _FakeHostedRoom(site: _fakeSite('bilibili'), roomId: '5')
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);

      await manager.handlePipStopped(
        room,
        restored: false,
        inBackground: false,
      );

      expect(room.isIosPipActiveValue, isFalse);
      expect(room.pauseCalls, 1);
      expect(room.restoreDanmakuCalls, 1);
      expect(deletedRooms, isEmpty);
      expect(manager.hostedController, same(room));
    });

    test('same room navigation restores PiP without pausing; other room closes old session',
        () async {
      final room = _FakeHostedRoom(site: _fakeSite('bilibili'), roomId: '6')
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);
      manager.onManualPipStarted(room);
      manager.onLiveRoomUnmounted(room);

      expect(manager.matchesActivePip('bilibili', '6'), isTrue);
      expect(manager.matchesActivePip('bilibili', '7'), isFalse);

      await manager.restoreActiveSessionFromAppNavigation();
      expect(pushedRooms, ['bilibili:6']);
      expect(stopPipCount, 1);

      // Programmatic stopPiP emits restored=false, should NOT pause playback.
      await manager.handlePipStopped(
        room,
        restored: false,
        inBackground: false,
      );
      expect(room.pauseCalls, 0);
      expect(room.restoreDanmakuCalls, 1);
      expect(deletedRooms, isEmpty);

      // Re-enter PiP and switch to a different room -> closes old session.
      room.isIosPipActiveValue = true;
      manager.onManualPipStarted(room);
      manager.onLiveRoomUnmounted(room);
      events.clear();

      await manager.closeActivePipSession();
      expect(manager.hostedController, isNull);
      expect(room.teardownCalls, 1);
      expect(deletedRooms, [room]);
      expect(events, ['stopPip', 'delete:bilibili:6']);
    });

    test('isLiveRoomRouteName matches route with or without query parameters',
        () {
      expect(
        IosPipSessionManager.isLiveRoomRouteName('/room/detail?roomId=123'),
        isTrue,
      );
      expect(
        IosPipSessionManager.isLiveRoomRouteName('/room/detail'),
        isTrue,
      );
      expect(
        IosPipSessionManager.isLiveRoomRouteName('/index'),
        isFalse,
      );
    });

    test('overlapping pop and restore keeps page mounted without detaching',
        () async {
      final room = _FakeHostedRoom(site: _fakeSite('bilibili'), roomId: '8')
        ..isIosPipActiveValue = true;
      manager.onLiveRoomMounted(room);
      // Restored route mounts before outgoing popped route disposes.
      manager.onLiveRoomMounted(room);
      expect(manager.isPageMounted, isTrue);

      manager.onLiveRoomUnmounted(room);
      await Future<void>.delayed(Duration.zero);

      expect(manager.isPageMounted, isTrue);
      expect(room.detachedCalls, 0);
      expect(deletedRooms, isEmpty);
    });
  });
}
