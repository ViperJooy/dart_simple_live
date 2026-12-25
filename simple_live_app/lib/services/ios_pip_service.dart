import 'package:flutter/services.dart';

class IosPipService {
  IosPipService._();

  static const _channel = MethodChannel('com.xycz.simple_live/ios_pip');
  static const _mediaKitVideoChannel =
      MethodChannel('com.alexmercerind/media_kit_video');

  static void setHandler({
    VoidCallback? onPipStarted,
    void Function(bool restored, bool inBackground)? onPipStopped,
    void Function(String? error)? onPipFailed,
    void Function(bool playing)? onSetPlaying,
  }) {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onPipStarted':
          onPipStarted?.call();
          break;
        case 'onPipStopped':
          final args = call.arguments as Map?;
          onPipStopped?.call(
            args?['restored'] == true,
            args?['inBackground'] == true,
          );
          break;
        case 'onPipFailed':
          final args = call.arguments as Map?;
          onPipFailed?.call(args?['error']?.toString());
          break;
        case 'onSetPlaying':
          final args = call.arguments as Map?;
          onSetPlaying?.call(args?['playing'] == true);
          break;
      }
    });
  }

  static void clearHandler() {
    _channel.setMethodCallHandler(null);
  }

  static Future<bool> isSupported() async {
    try {
      final result = await _channel.invokeMethod<bool>('isSupported');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> attachPip({
    required int handle,
    required int width,
    required int height,
    required bool isPlaying,
  }) async {
    final result = await _channel.invokeMethod<bool>('attachPip', {
      'handle': handle,
      'width': width,
      'height': height,
      'isPlaying': isPlaying,
    });
    return result ?? false;
  }

  static Future<bool> startPip() async {
    final result = await _channel.invokeMethod<bool>('startPip');
    return result ?? false;
  }

  static Future<void> updatePlaybackState(bool isPlaying) async {
    await _channel.invokeMethod<void>('updatePlaybackState', {
      'isPlaying': isPlaying,
    });
  }

  static Future<void> updateAspectRatio({
    required int width,
    required int height,
  }) async {
    await _channel.invokeMethod<void>('updateAspectRatio', {
      'width': width,
      'height': height,
    });
  }

  static Future<void> detachPip() async {
    await _channel.invokeMethod<void>('detachPip');
  }

  static Future<void> disposeMediaKitVideoOutput(int handle) async {
    await _mediaKitVideoChannel.invokeMethod<void>(
      'VideoOutputManager.Dispose',
      {
        'handle': handle.toString(),
      },
    );
  }

  static Future<void> createMediaKitVideoOutput({
    required int handle,
    required bool enableHardwareAcceleration,
  }) async {
    await _mediaKitVideoChannel.invokeMethod<void>(
      'VideoOutputManager.Create',
      {
        'handle': handle.toString(),
        'configuration': {
          'width': 'null',
          'height': 'null',
          'enableHardwareAcceleration': enableHardwareAcceleration,
        },
      },
    );
  }
}
