import 'package:flutter/services.dart';

class IosPipService {
  IosPipService._();

  static const _channel = MethodChannel('com.xycz.simple_live/ios_pip');
  static Object? _handlerOwner;

  static void setHandler({
    Object? owner,
    void Function(int? handle)? onPipWillStart,
    void Function(int? handle)? onPipStarted,
    Future<bool> Function(int? handle)? onPipRestoreUserInterface,
    void Function(int? handle, bool restored, bool inBackground)? onPipStopped,
    void Function(int? handle, String? error)? onPipFailed,
    void Function(int? handle, bool playing)? onSetPlaying,
  }) {
    _handlerOwner = owner;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments as Map?;
      final rawHandle = args?['handle'];
      final handle = rawHandle is int
          ? rawHandle
          : (rawHandle is num ? rawHandle.toInt() : null);

      switch (call.method) {
        case 'onPipWillStart':
          onPipWillStart?.call(handle);
          return null;
        case 'onPipStarted':
          onPipStarted?.call(handle);
          return null;
        case 'onPipRestoreUserInterface':
          if (onPipRestoreUserInterface != null) {
            return await onPipRestoreUserInterface(handle);
          }
          return true;
        case 'onPipStopped':
          onPipStopped?.call(
            handle,
            args?['restored'] == true,
            args?['inBackground'] == true,
          );
          return null;
        case 'onPipFailed':
          onPipFailed?.call(handle, args?['error']?.toString());
          return null;
        case 'onSetPlaying':
          onSetPlaying?.call(handle, args?['playing'] == true);
          return null;
        default:
          return null;
      }
    });
  }

  static void clearHandler({Object? owner}) {
    if (owner != null && _handlerOwner != owner) {
      return;
    }
    _handlerOwner = null;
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

  static Future<bool> preparePip({
    required int handle,
    required bool isPlaying,
    required bool autoStartOnBackground,
    required String hwdec,
  }) async {
    final result = await _channel.invokeMethod<bool>('preparePip', {
      'handle': handle,
      'isPlaying': isPlaying,
      'autoStartOnBackground': autoStartOnBackground,
      'hwdec': hwdec,
    });
    return result ?? false;
  }

  static Future<bool> startPip({required int handle}) async {
    final result = await _channel.invokeMethod<bool>('startPip', {
      'handle': handle,
    });
    return result ?? false;
  }

  static Future<void> stopPip() async {
    await _channel.invokeMethod<void>('stopPip');
  }

  static Future<void> updatePlaybackState({
    required int handle,
    required bool isPlaying,
    required bool autoStartOnBackground,
  }) async {
    await _channel.invokeMethod<void>('updatePlaybackState', {
      'handle': handle,
      'isPlaying': isPlaying,
      'autoStartOnBackground': autoStartOnBackground,
    });
  }

  static Future<void> setFlutterSurfaceAttached({
    required int handle,
    required bool attached,
  }) async {
    await _channel.invokeMethod<void>('setFlutterSurfaceAttached', {
      'handle': handle,
      'attached': attached,
    });
  }

  static Future<void> releasePip({required int handle}) async {
    await _channel.invokeMethod<void>('releasePip', {
      'handle': handle,
    });
  }
}
