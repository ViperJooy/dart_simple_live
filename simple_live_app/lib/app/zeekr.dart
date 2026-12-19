import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

final isZeekr = Platform.isAndroid && const bool.fromEnvironment('ZEEKR');

class ZeekrViewport extends StatelessWidget {
  const ZeekrViewport({super.key, required this.child});

  final Widget child;

  // 用独立标记区分播放会话，避免旧房间销毁时重置新房间的全屏布局。
  static final _fullscreen = ValueNotifier<Object?>(null);

  static void setFullscreen(Object session, bool active) {
    if (active || identical(_fullscreen.value, session)) {
      _fullscreen.value = active ? session : null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Object?>(
      valueListenable: _fullscreen,
      child: child,
      builder: (context, session, child) =>
          _viewport(context, session != null, child!),
    );
  }

  Widget _viewport(BuildContext context, bool fullscreen, Widget child) {
    final data = MediaQuery.of(context);
    final size = data.size;
    final bars = data.viewPadding;
    // 部分车机仅上报 Android 栏，不包含悬浮车控。分屏和画中画不预留整屏边距。
    final display = View.of(context).display;
    final large = size.width > size.height &&
        size.width >= display.size.width / data.devicePixelRatio * 0.85 &&
        size.height >= display.size.height / data.devicePixelRatio * 0.8;
    final insets = large
        ? EdgeInsets.fromLTRB(
            bars.left,
            math.max(bars.top, size.height * 0.075),
            bars.right,
            fullscreen
                ? bars.bottom
                : math.max(bars.bottom, size.height * 0.015),
          )
        : bars;
    final available = insets.deflateSize(size);
    if (available.isEmpty) return const SizedBox.shrink();

    // 目标约五列直播卡片，限制缩放以保留横屏播放器的可用高度。
    final scale = math
        .min(available.width / 1080, available.height / 520)
        .clamp(1.0, 2.5);
    final logicalSize = available / scale;
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Padding(
        padding: insets,
        child: FittedBox(
          fit: BoxFit.contain,
          child: SizedBox.fromSize(
            size: logicalSize,
            child: MediaQuery(
              data: data.copyWith(
                size: logicalSize,
                devicePixelRatio: data.devicePixelRatio * scale,
                textScaler: TextScaler.noScaling,
                padding: EdgeInsets.zero,
                viewPadding: EdgeInsets.zero,
                viewInsets: EdgeInsets.fromLTRB(
                      math.max(0, data.viewInsets.left - insets.left),
                      math.max(0, data.viewInsets.top - insets.top),
                      math.max(0, data.viewInsets.right - insets.right),
                      math.max(0, data.viewInsets.bottom - insets.bottom),
                    ) /
                    scale,
                systemGestureInsets: data.systemGestureInsets / scale,
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}
