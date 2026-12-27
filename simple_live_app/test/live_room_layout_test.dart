import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/modules/live_room/live_room_layout.dart';

void main() {
  group('computeLiveRoomLayout', () {
    test('Phone portrait (iPhone 7 375x591) adapts vertical player height', () {
      final horizontal = computeLiveRoomLayout(
        width: 375,
        height: 591,
        isVertical: false,
        videoAspectRatio: 16 / 9,
      );
      expect(horizontal.useSideBySide, isFalse);
      expect(horizontal.stackedPlayerHeight, closeTo(375 * 9 / 16, 0.01));

      final vertical9x16 = computeLiveRoomLayout(
        width: 375,
        height: 591,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(vertical9x16.useSideBySide, isFalse);
      expect(
        vertical9x16.stackedPlayerHeight,
        greaterThan(horizontal.stackedPlayerHeight),
      );
      expect(591 - vertical9x16.stackedPlayerHeight, greaterThanOrEqualTo(260));

      final vertical3x4 = computeLiveRoomLayout(
        width: 375,
        height: 591,
        isVertical: true,
        videoAspectRatio: 3 / 4,
      );
      expect(vertical3x4.useSideBySide, isFalse);
      expect(591 - vertical3x4.stackedPlayerHeight, greaterThanOrEqualTo(260));
    });

    test('Phone portrait (iPhone Air 393x737) keeps room for chat area', () {
      final vertical = computeLiveRoomLayout(
        width: 393,
        height: 737,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(vertical.useSideBySide, isFalse);
      expect(vertical.stackedPlayerHeight, greaterThan(393 * 9 / 16));
      expect(vertical.stackedPlayerHeight, lessThanOrEqualTo(737 * 0.58 + 0.01));
    });

    test('iPad portrait (820x1080) switches vertical stream to side-by-side', () {
      final horizontal = computeLiveRoomLayout(
        width: 820,
        height: 1080,
        isVertical: false,
        videoAspectRatio: 16 / 9,
      );
      expect(horizontal.useSideBySide, isFalse);

      final vertical = computeLiveRoomLayout(
        width: 820,
        height: 1080,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(vertical.useSideBySide, isTrue);
      expect(vertical.sideBySideChatWidth, closeTo(300.0, 0.01));
      expect(820 - vertical.sideBySideChatWidth, closeTo(520.0, 0.01));
    });

    test('iPad landscape (1180x740) and Desktop (1280x760) expand chat area',
        () {
      final ipadHorizontal = computeLiveRoomLayout(
        width: 1180,
        height: 740,
        isVertical: false,
        videoAspectRatio: 16 / 9,
      );
      expect(ipadHorizontal.useSideBySide, isTrue);
      expect(ipadHorizontal.sideBySideChatWidth, closeTo(300.0, 0.01));

      final ipadVertical = computeLiveRoomLayout(
        width: 1180,
        height: 740,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(ipadVertical.useSideBySide, isTrue);
      expect(ipadVertical.sideBySideChatWidth, greaterThan(300.0));
      expect(ipadVertical.sideBySideChatWidth, lessThanOrEqualTo(480.0));

      final desktopVertical = computeLiveRoomLayout(
        width: 1280,
        height: 760,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(desktopVertical.useSideBySide, isTrue);
      expect(desktopVertical.sideBySideChatWidth, closeTo(480.0, 0.01));
    });

    test('Small and narrow desktop windows adapt cleanly', () {
      final smallDesktop = computeLiveRoomLayout(
        width: 760,
        height: 640,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(smallDesktop.useSideBySide, isTrue);
      expect(smallDesktop.sideBySideChatWidth, closeTo(380.0, 0.01));

      final narrowDesktop = computeLiveRoomLayout(
        width: 480,
        height: 700,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(narrowDesktop.useSideBySide, isFalse);
      expect(700 - narrowDesktop.stackedPlayerHeight, greaterThanOrEqualTo(260));
    });

    test('Tiny viewport (375x360) stays valid and non-negative', () {
      final tiny = computeLiveRoomLayout(
        width: 375,
        height: 360,
        isVertical: true,
        videoAspectRatio: 9 / 16,
      );
      expect(tiny.stackedPlayerHeight, greaterThan(0));
      expect(tiny.stackedPlayerHeight, lessThanOrEqualTo(360));
      expect(tiny.sideBySideChatWidth, greaterThan(0));
    });
  });
}
