import 'dart:math' as math;

class LiveRoomLayoutSpec {
  final bool useSideBySide;
  final double stackedPlayerHeight;
  final double sideBySideChatWidth;

  const LiveRoomLayoutSpec({
    required this.useSideBySide,
    required this.stackedPlayerHeight,
    required this.sideBySideChatWidth,
  });
}

LiveRoomLayoutSpec computeLiveRoomLayout({
  required double width,
  required double height,
  required bool isVertical,
  required double videoAspectRatio,
}) {
  final safeWidth = math.max(width, 1.0);
  final safeHeight = math.max(height, 1.0);
  final base16x9Height = safeWidth * 9 / 16;

  // Horizontal streams keep portrait=stacked / landscape=side-by-side.
  // Vertical streams use side-by-side on tablets/desktops (width >= 600)
  // as well as landscape windows, while staying stacked on portrait phones.
  final useSideBySide = isVertical
      ? (safeWidth >= 600 || safeWidth > safeHeight)
      : (safeWidth > safeHeight);

  final double stackedPlayerHeight;
  if (!isVertical) {
    stackedPlayerHeight = base16x9Height;
  } else {
    final clampedRatio = videoAspectRatio.clamp(0.45, 0.95);
    final idealHeight = safeWidth / clampedRatio;
    final minHeight = math.min(base16x9Height, safeHeight * 0.45);
    final maxAllowed = math.min(safeHeight * 0.58, safeHeight - 260.0);
    stackedPlayerHeight = idealHeight
        .clamp(minHeight, math.max(minHeight, maxAllowed))
        .toDouble();
  }

  final double sideBySideChatWidth;
  if (!isVertical) {
    sideBySideChatWidth = math.min(300.0, safeWidth * 0.45);
  } else {
    final clampedRatio = videoAspectRatio.clamp(0.45, 0.95);
    final rowHeight = math.max(200.0, safeHeight - 56.0);
    final idealPlayerWidth = rowHeight * clampedRatio;
    final minChatWidth = math.min(300.0, safeWidth * 0.42);
    final maxChatWidth = math.min(480.0, safeWidth * 0.50);
    final desiredChatWidth = safeWidth - (idealPlayerWidth + 32.0);
    sideBySideChatWidth = desiredChatWidth
        .clamp(minChatWidth, math.max(minChatWidth, maxChatWidth))
        .toDouble();
  }

  return LiveRoomLayoutSpec(
    useSideBySide: useSideBySide,
    stackedPlayerHeight: stackedPlayerHeight,
    sideBySideChatWidth: sideBySideChatWidth,
  );
}
