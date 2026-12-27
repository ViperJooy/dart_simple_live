import 'dart:async';
import 'dart:io';
import 'package:simple_live_app/app/zeekr.dart';
import 'package:auto_orientation_v2/auto_orientation_v2.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:floating/floating.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:image_gallery_saver_plus/image_gallery_saver_plus.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/app/custom_throttle.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/multi_window/multi_window_service.dart';
import 'package:simple_live_app/app/multi_window/window_args.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/services/ios_pip_service.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

mixin PlayerMixin {
  GlobalKey<VideoState> globalPlayerKey = GlobalKey<VideoState>();
  GlobalKey globalDanmuKey = GlobalKey();

  /// 播放器实例
  late final player = Player(
    configuration: PlayerConfiguration(
      title: "Simple Live Player",
      // Windows/macOS 上 async=true 时，同一个 Player 第二次 open 可能报
      // Unable to load playlist，导致断流重拉后永久黑屏。同步执行 mpv 命令，
      // 保证 open 内部命令按序完成；其他平台沿用 media_kit 默认的异步模式。
      async: !(Platform.isWindows || Platform.isMacOS),
      logLevel: AppSettingsController.instance.logEnable.value
          ? MPVLogLevel.info
          : MPVLogLevel.error,
    ),
  );

  /// 本窗口是否隔离音量
  ///
  /// 子窗口为 true：音量只存内存，不写全局 LocalStorage，关闭即丢失，
  /// 避免多开时各窗口互相覆盖全局音量。
  /// 主窗口与全部移动端为 false：沿用既有读写全局设置的路径。
  bool get isIndependentVolume =>
      isMultiWindowPlatform && _isChildWindow;

  bool get _isChildWindow {
    if (!Get.isRegistered<MultiWindowService>()) return false;
    return Get.find<MultiWindowService>().isChildWindow;
  }

  /// 当前窗口的播放器音量
  late final RxDouble currentVolume = RxDouble(
    AppSettingsController.instance.playerVolume.value,
  );

  /// 初始化播放器并设置 ao 参数
  Future<void> initializePlayer() async {
    var pp = player.platform as NativePlayer;
    // 设置音频输出驱动
    if (AppSettingsController.instance.customPlayerOutput.value) {
      if (player.platform is NativePlayer) {
        await (player.platform as dynamic).setProperty(
          'ao',
          AppSettingsController.instance.audioOutputDriver.value,
        );
      }
    }
    // media_kit 仓库更新导致的问题，临时解决办法
    if(Platform.isAndroid){
      await pp.setProperty('force-seekable', 'yes');
    }
    // 直播流缓存优化：增大缓存应对网络波动，减少断流
    await pp.setProperty('cache', 'yes');
    await pp.setProperty('cache-secs', '10');
    await pp.setProperty('demuxer-max-bytes', '50MiB');
    await pp.setProperty('demuxer-max-back-bytes', '10MiB');
    // ffmpeg 原生断流重连：CDN 掐断 FLV 长连接（实测约60-120秒）时，
    // 自动重建连接继续拉流，普通房间完全无感。
    // 热门房间会话作废导致 403 时，由上层 refreshPlayUrls 重新签名兜底。
    await pp.setProperty('stream-lavf-o',
        'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2');
  }

  /// 视频控制器
  late final videoController = VideoController(
    player,
    configuration: AppSettingsController.instance.customPlayerOutput.value
        ? VideoControllerConfiguration(
            vo: AppSettingsController.instance.videoOutputDriver.value,
            hwdec: AppSettingsController.instance.videoHardwareDecoder.value,
          )
        : AppSettingsController.instance.playerCompatMode.value
            ? const VideoControllerConfiguration(
                vo: 'mediacodec_embed',
                hwdec: 'mediacodec',
              )
            : VideoControllerConfiguration(
                enableHardwareAcceleration:
                    AppSettingsController.instance.hardwareDecode.value,
                androidAttachSurfaceAfterVideoParameters: false,
              ),
  );
}

mixin PlayerStateMixin on PlayerMixin {
  ///音量控制条计时器
  Timer? hidevolumeTimer;

  /// 是否进入桌面端小窗
  RxBool smallWindowState = false.obs;

  /// 是否显示弹幕
  RxBool showDanmakuState = false.obs;

  /// 是否显示控制器
  RxBool showControlsState = false.obs;

  /// 是否显示设置窗口
  RxBool showSettingState = false.obs;

  /// 是否显示弹幕设置窗口
  RxBool showDanmakuSettingState = false.obs;

  /// 是否处于锁定控制器状态
  RxBool lockControlsState = false.obs;

  /// 是否处于全屏状态
  RxBool fullScreenState = false.obs;

  /// 显示手势Tip
  RxBool showGestureTip = false.obs;

  /// 手势Tip文本
  RxString gestureTipText = "".obs;

  /// 显示提示底部Tip
  RxBool showBottomTip = false.obs;

  /// 提示底部Tip文本
  RxString bottomTipText = "".obs;

  /// 自动隐藏控制器计时器
  Timer? hideControlsTimer;

  /// 自动隐藏提示计时器
  Timer? hideSeekTipTimer;

  /// 是否为竖屏直播间
  var isVertical = false.obs;

  /// 视频宽高比（width / height）
  var videoAspectRatio = (16 / 9).obs;

  Widget? danmakuView;

  var showQualites = false.obs;
  var showLines = false.obs;

  /// 隐藏控制器
  void hideControls() {
    showControlsState.value = false;
    hideControlsTimer?.cancel();
  }

  void setLockState() {
    lockControlsState.value = !lockControlsState.value;
    if (lockControlsState.value) {
      showControlsState.value = false;
    } else {
      showControlsState.value = true;
    }
  }

  /// 显示控制器
  void showControls() {
    showControlsState.value = true;
    resetHideControlsTimer();
  }

  /// 开始隐藏控制器计时
  /// - 当点击控制器上时功能时需要重新计时
  void resetHideControlsTimer() {
    hideControlsTimer?.cancel();

    hideControlsTimer = Timer(
      const Duration(
        seconds: 5,
      ),
      hideControls,
    );
  }

  void updateScaleMode() {
    var boxFit = BoxFit.contain;
    double? aspectRatio;
    if (player.state.width != null && player.state.height != null) {
      aspectRatio = player.state.width! / player.state.height!;
    }

    if (AppSettingsController.instance.scaleMode.value == 0) {
      boxFit = BoxFit.contain;
    } else if (AppSettingsController.instance.scaleMode.value == 1) {
      boxFit = BoxFit.fill;
    } else if (AppSettingsController.instance.scaleMode.value == 2) {
      boxFit = BoxFit.cover;
    } else if (AppSettingsController.instance.scaleMode.value == 3) {
      boxFit = BoxFit.contain;
      aspectRatio = 16 / 9;
    } else if (AppSettingsController.instance.scaleMode.value == 4) {
      boxFit = BoxFit.contain;
      aspectRatio = 4 / 3;
    }
    globalPlayerKey.currentState?.update(
      aspectRatio: aspectRatio,
      fit: boxFit,
    );
  }
}
mixin PlayerDanmakuMixin on PlayerStateMixin {
  /// 弹幕控制器
  DanmakuController? danmakuController;

  void initDanmakuController(DanmakuController e) {
    danmakuController = e;
    // danmakuController?.updateOption(
    //   DanmakuOption(
    //     fontSize: AppSettingsController.instance.danmuSize.value,
    //     area: AppSettingsController.instance.danmuArea.value,
    //     duration: AppSettingsController.instance.danmuSpeed.value,
    //     opacity: AppSettingsController.instance.danmuOpacity.value,
    //     strokeWidth: AppSettingsController.instance.danmuStrokeWidth.value,
    //     fontWeight: FontWeight
    //         .values[AppSettingsController.instance.danmuFontWeight.value],
    //   ),
    // );
  }

  void updateDanmuOption(DanmakuOption? option) {
    if (danmakuController == null || option == null) return;
    danmakuController!.updateOption(option);
  }

  void disposeDanmakuController() {
    danmakuController?.clear();
  }

  void addDanmaku(List<DanmakuContentItem> items) {
    if (!showDanmakuState.value) {
      return;
    }
    for (var item in items) {
      danmakuController?.addDanmaku(item);
    }
  }
}
mixin PlayerSystemMixin on PlayerMixin, PlayerStateMixin, PlayerDanmakuMixin {
  final DeviceInfoPlugin deviceInfo = DeviceInfoPlugin();

  final pip = Floating();
  StreamSubscription<PiPStatus>? _pipSubscription;

  //final VolumeController volumeController = VolumeController();

  /// 初始化一些系统状态
  void initSystem() async {
    if (Platform.isAndroid || Platform.isIOS) {
      VolumeController.instance.showSystemUI = false;
    }

    // 屏幕常亮
    //WakelockPlus.enable();

    // 开始隐藏计时
    resetHideControlsTimer();

    // 进入全屏模式
    if (AppSettingsController.instance.autoFullScreen.value) {
      enterFullScreen();
    }
  }

  /// 释放一些系统状态
  Future resetSystem() async {
    _pipSubscription?.cancel();
    //pip.dispose();
    await SystemChrome.setEnabledSystemUIMode(
      isZeekr ? SystemUiMode.manual : SystemUiMode.edgeToEdge,
      overlays: SystemUiOverlay.values,
    );

    await setPortraitOrientation();
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      // 亮度重置,桌面平台可能会报错,暂时不处理桌面平台的亮度
      try {
        await ScreenBrightness.instance.resetApplicationScreenBrightness();
      } catch (e) {
        Log.logPrint(e);
      }
    }

    await WakelockPlus.disable();
  }

  final _viewportSession = Object();

  bool get isTabletOrDesktop {
    if (!(Platform.isAndroid || Platform.isIOS)) {
      return true;
    }
    final context = Get.context;
    if (context != null) {
      return MediaQuery.of(context).size.shortestSide >= 600;
    }
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isNotEmpty) {
      final view = views.first;
      return (view.physicalSize.shortestSide / view.devicePixelRatio) >= 600;
    }
    return false;
  }

  /// 进入全屏
  void enterFullScreen() {
    fullScreenState.value = true;
    if (isZeekr) {
      ZeekrViewport.setFullscreen(_viewportSession, true);
      return;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      //全屏
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      if (!isVertical.value) {
        //横屏
        setLandscapeOrientation();
      } else if (!isTabletOrDesktop) {
        //手机竖屏直播间保持竖屏全屏，平板不强行扭转方向
        setVerticalFullScreenOrientation();
      }
    } else {
      windowManager.setFullScreen(true);
    }
    //danmakuController?.clear();
  }

  /// 退出全屏
  void exitFull() {
    if (isZeekr) {
      ZeekrViewport.setFullscreen(_viewportSession, false);
      fullScreenState.value = false;
      return;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge,
          overlays: SystemUiOverlay.values);
      setPortraitOrientation();
    } else {
      windowManager.setFullScreen(false);
    }
    fullScreenState.value = false;

    //danmakuController?.clear();
  }

  Size? _lastWindowSize;
  Offset? _lastWindowPosition;

  ///小窗模式()
  void enterSmallWindow() async {
    if (!(Platform.isAndroid || Platform.isIOS)) {
      fullScreenState.value = true;
      smallWindowState.value = true;

      // 读取窗口大小
      _lastWindowSize = await windowManager.getSize();
      _lastWindowPosition = await windowManager.getPosition();

      windowManager.setTitleBarStyle(TitleBarStyle.hidden);
      // 获取视频窗口大小
      var width = player.state.width ?? 16;
      var height = player.state.height ?? 9;

      // 横屏还是竖屏
      if (height > width) {
        var aspectRatio = width / height;
        windowManager.setSize(Size(400, 400 / aspectRatio));
      } else {
        var aspectRatio = height / width;
        windowManager.setSize(Size(280 / aspectRatio, 280));
      }

      windowManager.setAlwaysOnTop(true);
    }
  }

  ///退出小窗模式()
  void exitSmallWindow() {
    if (!(Platform.isAndroid || Platform.isIOS)) {
      fullScreenState.value = false;
      smallWindowState.value = false;
      windowManager.setTitleBarStyle(TitleBarStyle.normal);
      windowManager.setSize(_lastWindowSize!);
      windowManager.setPosition(_lastWindowPosition!);
      windowManager.setAlwaysOnTop(false);
      //windowManager.setAlignment(Alignment.center);
    }
  }

  /// 设置横屏
  Future setLandscapeOrientation() async {
    if (await beforeIOS16()) {
      AutoOrientation.landscapeAutoMode();
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
  }

  /// 设置竖屏
  Future setPortraitOrientation() async {
    if (await beforeIOS16()) {
      AutoOrientation.portraitAutoMode();
    } else {
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
  }

  /// 手机竖屏直播间全屏锁定竖屏
  Future setVerticalFullScreenOrientation() async {
    if (await beforeIOS16()) {
      AutoOrientation.portraitAutoMode();
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  /// 是否是IOS16以下
  Future<bool> beforeIOS16() async {
    if (Platform.isIOS) {
      var info = await deviceInfo.iosInfo;
      var version = info.systemVersion;
      var versionInt = int.tryParse(version.split('.').first) ?? 0;
      return versionInt < 16;
    } else {
      return false;
    }
  }

  Future saveScreenshot() async {
    try {
      SmartDialog.showLoading(msg: "正在保存截图");
      //检查相册权限,仅iOS需要
      var permission = await Utils.checkPhotoPermission();
      if (!permission) {
        SmartDialog.showToast("没有相册权限");
        SmartDialog.dismiss(status: SmartStatus.loading);
        return;
      }

      var imageData = await player.screenshot();
      if (imageData == null) {
        SmartDialog.showToast("截图失败,数据为空");
        SmartDialog.dismiss(status: SmartStatus.loading);
        return;
      }

      if (Platform.isIOS || Platform.isAndroid) {
        await ImageGallerySaverPlus.saveImage(
          imageData,
        );
        SmartDialog.showToast("已保存截图至相册");
      } else {
        //选择保存文件夹
        var path = await FilePicker.platform.saveFile(
          allowedExtensions: ["jpg"],
          type: FileType.image,
          fileName: "${DateTime.now().millisecondsSinceEpoch}.jpg",
        );
        if (path == null) {
          SmartDialog.showToast("取消保存");
          SmartDialog.dismiss(status: SmartStatus.loading);
          return;
        }
        var file = File(path);
        await file.writeAsBytes(imageData);
        SmartDialog.showToast("已保存截图至${file.path}");
      }
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("截图失败");
    } finally {
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
  }

  /// 开启小窗播放前弹幕状态
  bool danmakuStateBeforePIP = false;

  /// iOS 画中画当前是否激活
  RxBool isIosPipActive = false.obs;
  bool _iosPipAttached = false;
  bool _iosPipTransitioning = false;
  bool _iosPipRestoring = false;
  bool _mediaKitVideoDisposed = false;
  bool _pendingIosVideoReattach = false;
  String _savedIosHwdec = 'auto';

  Future enablePIP() async {
    if (Platform.isIOS) {
      await _enableIosPIP();
      return;
    }
    if (!Platform.isAndroid) {
      return;
    }
    if (await pip.isPipAvailable == false) {
      SmartDialog.showToast("设备不支持小窗播放");
      return;
    }
    danmakuStateBeforePIP = showDanmakuState.value;
    //关闭并清除弹幕
    if (AppSettingsController.instance.pipHideDanmu.value &&
        danmakuStateBeforePIP) {
      showDanmakuState.value = false;
    }
    danmakuController?.clear();
    //关闭控制器
    showControlsState.value = false;

    //监听事件
    var width = player.state.width ?? 0;
    var height = player.state.height ?? 0;
    Rational ratio = const Rational.landscape();
    if (height > width) {
      ratio = const Rational.vertical();
    } else {
      ratio = const Rational.landscape();
    }
    await pip.enable(
      ImmediatePiP(
        aspectRatio: ratio,
      ),
    );

    _pipSubscription ??= pip.pipStatusStream.listen((event) {
      if (event == PiPStatus.disabled) {
        danmakuController?.clear();
        showDanmakuState.value = danmakuStateBeforePIP;
      }
      Log.w(event.toString());
    });
  }

  Future<void> _enableIosPIP() async {
    if (_iosPipTransitioning || isIosPipActive.value) {
      return;
    }
    if (!await IosPipService.isSupported()) {
      SmartDialog.showToast("设备不支持小窗播放");
      return;
    }
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    if (width <= 0 || height <= 0) {
      SmartDialog.showToast("请等待画面加载后再开启小窗");
      return;
    }

    danmakuStateBeforePIP = showDanmakuState.value;
    if (AppSettingsController.instance.pipHideDanmu.value &&
        danmakuStateBeforePIP) {
      showDanmakuState.value = false;
    }
    danmakuController?.clear();
    showControlsState.value = false;

    _iosPipTransitioning = true;
    _savedIosHwdec = AppSettingsController.instance.customPlayerOutput.value
        ? AppSettingsController.instance.videoHardwareDecoder.value
        : 'auto';

    IosPipService.setHandler(
      onPipStarted: () {
        Log.d("iOS PiP started");
      },
      onPipFailed: (error) {
        Log.w("iOS PiP failed: $error");
      },
      onPipStopped: (restored, inBackground) {
        _restoreIosVideoFromPip(
          inBackground: inBackground,
          restored: restored,
        );
      },
      onSetPlaying: (playing) {
        if (playing) {
          player.play();
        } else {
          player.pause();
        }
      },
    );

    try {
      final handle = await player.handle;
      final pp = player.platform as NativePlayer;
      await pp.setProperty('vid', 'no');
      await IosPipService.disposeMediaKitVideoOutput(handle);
      _mediaKitVideoDisposed = true;
      await pp.setProperty(
        'hwdec',
        AppSettingsController.instance.hardwareDecode.value
            ? 'auto-copy'
            : 'no',
      );
      final attached = await IosPipService.attachPip(
        handle: handle,
        width: width,
        height: height,
        isPlaying: player.state.playing,
      );
      if (!attached) {
        await _restoreIosVideoFromPip(inBackground: false, restored: true);
        SmartDialog.showToast("开启小窗播放失败");
        return;
      }
      _iosPipAttached = true;
      await pp.setProperty('vo', 'libmpv');
      await pp.setProperty('vid', 'auto');
      final started = await IosPipService.startPip();
      if (started) {
        isIosPipActive.value = true;
      } else {
        await _restoreIosVideoFromPip(inBackground: false, restored: true);
        SmartDialog.showToast("开启小窗播放失败");
      }
    } catch (e) {
      Log.logPrint(e);
      await _restoreIosVideoFromPip(inBackground: false, restored: true);
      SmartDialog.showToast("开启小窗播放失败");
    } finally {
      _iosPipTransitioning = false;
    }
  }

  Future<void> _restoreIosVideoFromPip({
    required bool inBackground,
    bool restored = true,
  }) async {
    if (_iosPipRestoring) {
      return;
    }
    if (!_iosPipAttached && !isIosPipActive.value && !_mediaKitVideoDisposed) {
      return;
    }
    _iosPipRestoring = true;
    try {
      isIosPipActive.value = false;
      final pp = player.platform as NativePlayer;
      if (_iosPipAttached) {
        await pp.setProperty('vid', 'no');
        await IosPipService.detachPip();
        _iosPipAttached = false;
      }
      await pp.setProperty('hwdec', _savedIosHwdec);
      if (inBackground && !restored) {
        _pendingIosVideoReattach = true;
        await player.pause();
        return;
      }
      await _reattachMediaKitVideoOutput();
    } catch (e) {
      Log.logPrint(e);
    } finally {
      _iosPipRestoring = false;
    }
  }

  Future<void> _reattachMediaKitVideoOutput() async {
    final handle = await player.handle;
    final pp = player.platform as NativePlayer;
    if (_mediaKitVideoDisposed) {
      final completer = Completer<void>();
      final prevId = videoController.id.value;
      void listener() {
        if (videoController.id.value != null &&
            videoController.id.value != prevId &&
            !completer.isCompleted) {
          completer.complete();
        }
      }

      videoController.id.addListener(listener);
      try {
        await IosPipService.createMediaKitVideoOutput(
          handle: handle,
          enableHardwareAcceleration:
              AppSettingsController.instance.hardwareDecode.value,
        );
        _mediaKitVideoDisposed = false;
        await completer.future.timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
      } finally {
        videoController.id.removeListener(listener);
      }
    }
    final vo = AppSettingsController.instance.customPlayerOutput.value
        ? AppSettingsController.instance.videoOutputDriver.value
        : 'libmpv';
    await pp.setProperty('vo', vo);
    await pp.setProperty('vid', 'auto');
    danmakuController?.clear();
    showDanmakuState.value = danmakuStateBeforePIP;
    _pendingIosVideoReattach = false;
  }

  /// 应用从后台回到前台时，若之前在后台关闭了 iOS 画中画，此处重建视频纹理
  Future<void> reattachIosVideoIfNeeded() async {
    if (!Platform.isIOS || !_pendingIosVideoReattach || _iosPipRestoring) {
      return;
    }
    _iosPipRestoring = true;
    try {
      await _reattachMediaKitVideoOutput();
      if (!player.state.playing &&
          !AppSettingsController.instance.playerAutoPause.value) {
        await player.play();
      }
    } catch (e) {
      Log.logPrint(e);
    } finally {
      _iosPipRestoring = false;
    }
  }

  Future<void> cleanupIosPipBeforeDispose() async {
    if (!Platform.isIOS) {
      return;
    }
    IosPipService.clearHandler();
    if (_iosPipAttached || isIosPipActive.value) {
      try {
        final pp = player.platform as NativePlayer;
        await pp.setProperty('vid', 'no');
      } catch (e) {
        Log.logPrint(e);
      }
      try {
        await IosPipService.detachPip();
      } catch (e) {
        Log.logPrint(e);
      }
      _iosPipAttached = false;
      isIosPipActive.value = false;
    }
  }
}
mixin PlayerGestureControlMixin
    on PlayerStateMixin, PlayerMixin, PlayerSystemMixin {
  /// 单击显示/隐藏控制器
  void onTap() {
    if (showControlsState.value) {
      hideControls();
    } else {
      showControls();
    }
  }

  //桌面端操控
  void onEnter(PointerEnterEvent event) {
    if (!showControlsState.value) {
      showControls();
    }
  }

  void onExit(PointerExitEvent event) {
    if (showControlsState.value) {
      hideControls();
    }
  }

  void onHover(PointerHoverEvent event, BuildContext context) {
    final screenHeight = MediaQuery.of(context).size.height;
    final targetPosition = screenHeight * 0.25; // 计算屏幕顶部25%的位置
    if (event.position.dy <= targetPosition ||
        event.position.dy >= targetPosition * 3) {
      if (!showControlsState.value) {
        showControls();
      }
    }
  }

  /// 双击全屏/退出全屏
  void onDoubleTap(TapDownDetails details) {
    if (lockControlsState.value) {
      return;
    }
    if (fullScreenState.value) {
      exitFull();
    } else {
      enterFullScreen();
    }
  }

  bool verticalDragging = false;
  bool leftVerticalDrag = false;
  var _currentVolume = 0.0;
  var _currentBrightness = 1.0;
  var verStartPosition = 0.0;

  DelayedThrottle? throttle;

  /// 竖向手势开始
  void onVerticalDragStart(DragStartDetails details) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }

    final position = isZeekr ? details.localPosition : details.globalPosition;
    final dy = position.dy;
    // 开始位置必须是中间2/4的位置
    if (dy < Get.height * 0.25 || dy > Get.height * 0.75) {
      return;
    }

    verStartPosition = dy;
    leftVerticalDrag = position.dx < Get.width / 2;

    throttle = DelayedThrottle(200);

    verticalDragging = true;
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      showGestureTip.value = true;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      _currentVolume = await VolumeController.instance.getVolume();
    }
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      _currentBrightness = await ScreenBrightness.instance.application;
    }
  }

  /// 竖向手势更新
  void onVerticalDragUpdate(DragUpdateDetails e) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }
    if (verticalDragging == false) return;
    if (!Platform.isAndroid && !Platform.isIOS) {
      return;
    }
    //String text = "";
    //double value = 0.0;

    final dy = isZeekr ? e.localPosition.dy : e.globalPosition.dy;
    Log.logPrint("$verStartPosition/$dy");

    if (leftVerticalDrag) {
      setGestureBrightness(dy);
    } else {
      setGestureVolume(dy);
    }
  }

  int lastVolume = -1; // it's ok to be -1

  void setGestureVolume(double dy) {
    double value = 0.0;
    double seek;
    if (dy > verStartPosition) {
      value = ((dy - verStartPosition) / (Get.height * 0.5));

      seek = _currentVolume - value;
      if (seek < 0) {
        seek = 0;
      }
    } else {
      value = ((dy - verStartPosition) / (Get.height * 0.5));
      seek = value.abs() + _currentVolume;
      if (seek > 1) {
        seek = 1;
      }
    }
    int volume = _convertVolume((seek * 100).round());
    if (volume == lastVolume) {
      return;
    }
    lastVolume = volume;
    // update UI outside throttle to make it more fluent
    gestureTipText.value = "音量 $volume%";
    throttle?.invoke(() async => await _realSetVolume(volume));
  }

  // 0 to 100, 5 step each
  int _convertVolume(int volume) {
    return (volume / 5).round() * 5;
  }

  Future _realSetVolume(int volume) async {
    Log.logPrint(volume);
    VolumeController.instance.setVolume(volume / 100);
  }

  void setGestureBrightness(double dy) {
    double value = 0.0;
    if (dy > verStartPosition) {
      value = ((dy - verStartPosition) / (Get.height * 0.5));

      var seek = _currentBrightness - value;
      if (seek < 0) {
        seek = 0;
      }
      ScreenBrightness.instance.setApplicationScreenBrightness(seek);

      gestureTipText.value = "亮度 ${(seek * 100).toInt()}%";
      Log.logPrint(value);
    } else {
      value = ((dy - verStartPosition) / (Get.height * 0.5));
      var seek = value.abs() + _currentBrightness;
      if (seek > 1) {
        seek = 1;
      }

      ScreenBrightness.instance.setApplicationScreenBrightness(seek);
      gestureTipText.value = "亮度 ${(seek * 100).toInt()}%";
      Log.logPrint(value);
    }
  }

  /// 竖向手势完成
  void onVerticalDragEnd(DragEndDetails details) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }
    throttle = null;
    verticalDragging = false;
    leftVerticalDrag = false;
    showGestureTip.value = false;
  }
}

class PlayerController extends BaseController
    with
        PlayerMixin,
        PlayerStateMixin,
        PlayerDanmakuMixin,
        PlayerSystemMixin,
        PlayerGestureControlMixin {
  @override
  void onInit() {
    initSystem();
    initStream();
    //设置音量
    // 子窗口用独立的内存音量，主窗口沿用全局设置
    player.setVolume(currentVolume.value);
    super.onInit();
  }

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription? _completedSubscription;
  StreamSubscription? _widthSubscription;
  StreamSubscription? _heightSubscription;
  StreamSubscription? _logSubscription;
  StreamSubscription? _playingSubscription;

  void initStream() {
    _errorSubscription = player.stream.error.listen((event) {
      Log.d("播放器错误：$event");
      // 跳过无音频输出的错误
      // Could not open/initialize audio device -> no sound.
      if (event.contains('no sound.')) {
        return;
      }
      //SmartDialog.showToast(event);
      mediaError(event);
    });

    _playingSubscription = player.stream.playing.listen((event) {
      if (event) {
        WakelockPlus.enable();
        Log.d("Playing");
      }
      if (Platform.isIOS && isIosPipActive.value) {
        IosPipService.updatePlaybackState(event);
      }
    });

    _completedSubscription = player.stream.completed.listen((event) {
      if (event) {
        mediaEnd();
      }
    });
    _logSubscription = player.stream.log.listen((event) {
      Log.d("播放器日志：$event");
    });
    _widthSubscription = player.stream.width.listen((event) {
      Log.d(
          'width:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      _handleVideoSizeChanged();
    });
    _heightSubscription = player.stream.height.listen((event) {
      Log.d(
          'height:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      _handleVideoSizeChanged();
    });
  }

  void _handleVideoSizeChanged() {
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    if (width <= 0 || height <= 0) {
      return;
    }
    videoAspectRatio.value = width / height;
    final nextVertical = height > width;
    final changed = isVertical.value != nextVertical;
    isVertical.value = nextVertical;
    if (changed &&
        fullScreenState.value &&
        !isZeekr &&
        !isTabletOrDesktop &&
        (Platform.isAndroid || Platform.isIOS)) {
      if (nextVertical) {
        setVerticalFullScreenOrientation();
      } else {
        setLandscapeOrientation();
      }
    }
    if (Platform.isIOS && isIosPipActive.value) {
      IosPipService.updateAspectRatio(
        width: width,
        height: height,
      );
    }
  }

  void disposeStream() {
    _errorSubscription?.cancel();
    _completedSubscription?.cancel();
    _widthSubscription?.cancel();
    _heightSubscription?.cancel();
    _logSubscription?.cancel();
    _pipSubscription?.cancel();
    _playingSubscription?.cancel();
  }

  void mediaEnd() {
    WakelockPlus.disable();
  }

  void mediaError(String error) {
    WakelockPlus.disable();
  }

  void showDebugInfo() {
    Utils.showBottomSheet(
      title: "播放信息",
      child: ListView(
        children: [
          ListTile(
            title: const Text("Resolution"),
            subtitle: Text('${player.state.width}x${player.state.height}'),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text:
                      "Resolution\n${player.state.width}x${player.state.height}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("VideoParams"),
            subtitle: Text(player.state.videoParams.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "VideoParams\n${player.state.videoParams}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioParams"),
            subtitle: Text(player.state.audioParams.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioParams\n${player.state.audioParams}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("Media"),
            subtitle: Text(player.state.playlist.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "Media\n${player.state.playlist}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioTrack"),
            subtitle: Text(player.state.track.audio.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioTrack\n${player.state.track.audio}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("VideoTrack"),
            subtitle: Text(player.state.track.video.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "VideoTrack\n${player.state.track.audio}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioBitrate"),
            subtitle: Text(player.state.audioBitrate.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioBitrate\n${player.state.audioBitrate}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("Volume"),
            subtitle: Text(player.state.volume.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "Volume\n${player.state.volume}",
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  /// 设置播放器音量
  ///
  /// 子窗口只改内存值，避免多开时各窗口互相覆盖全局设置。
  void setVolume(double value) {
    currentVolume.value = value;
    player.setVolume(value);
    if (!isIndependentVolume) {
      AppSettingsController.instance.setPlayerVolume(value);
    }
  }

  /// 关闭当前播放窗口
  ///
  /// 子窗口只关自己；主窗口与移动端保持原有 dart:io exit(0) 行为。
  Future<void> closeSelf() async {
    if (_isChildWindow) {
      await Get.find<MultiWindowService>().closeSelf();
      return;
    }
    exit(0);
  }

  bool _tornDown = false;

  /// 回收播放器与系统资源
  ///
  /// 幂等：子窗口关闭时由 WindowListener 显式调用，GetX 的 onClose 随后也会触发，
  /// 两者都会走到这里，必须避免重复 dispose。
  Future<void> teardown() async {
    if (_tornDown) return;
    _tornDown = true;
    if (isZeekr) ZeekrViewport.setFullscreen(_viewportSession, false);
    Log.w("播放器关闭");
    if (smallWindowState.value) {
      exitSmallWindow();
    }
    disposeStream();
    disposeDanmakuController();
    await cleanupIosPipBeforeDispose();
    await resetSystem();
    // 先停止播放并等待 mpv 渲染线程空闲，再释放播放器。
    // 否则 Windows 上 dispose 注销纹理时会与仍在渲染的 mpv 线程竞争，
    // 导致 flutter_windows.dll 访问冲突（0xc0000005）闪退
    try {
      await player.stop();
    } catch (e) {
      Log.logPrint(e);
    }
    await player.dispose();
  }

  @override
  void onClose() async {
    await teardown();
    super.onClose();
  }
}
