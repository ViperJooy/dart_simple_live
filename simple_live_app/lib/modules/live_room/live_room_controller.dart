import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:share_plus/share_plus.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/event_bus.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/models/db/history.dart';
import 'package:simple_live_app/modules/live_room/player/player_controller.dart';
import 'package:simple_live_app/modules/settings/danmu_settings_page.dart';
import 'package:simple_live_app/services/db_service.dart';
import 'package:simple_live_app/services/follow_service.dart';
import 'package:simple_live_app/services/ios_pip_session_manager.dart';
import 'package:simple_live_app/widgets/desktop_refresh_button.dart';
import 'package:simple_live_app/widgets/follow_user_item.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class LiveRoomController extends PlayerController
    with WidgetsBindingObserver
    implements IosPipHostedRoom {
  final Site pSite;
  final String pRoomId;
  late LiveDanmaku liveDanmaku;
  LiveRoomController({
    required this.pSite,
    required this.pRoomId,
  }) {
    rxSite = pSite.obs;
    rxRoomId = pRoomId.obs;
    liveDanmaku = site.liveSite.getDanmaku();
  }

  late Rx<Site> rxSite;
  @override
  Site get site => rxSite.value;
  late Rx<String> rxRoomId;
  @override
  String get roomId => rxRoomId.value;

  Rx<LiveRoomDetail?> detail = Rx<LiveRoomDetail?>(null);
  var online = 0.obs;
  var followed = false.obs;
  var liveStatus = false.obs;
  RxList<LiveSuperChatMessage> superChats = RxList<LiveSuperChatMessage>();

  /// 滚动控制
  final ScrollController scrollController = ScrollController();

  /// 聊天信息
  RxList<LiveMessage> messages = RxList<LiveMessage>();

  /// 清晰度数据
  RxList<LivePlayQuality> qualites = RxList<LivePlayQuality>();

  /// 当前清晰度
  var currentQuality = -1;
  var currentQualityInfo = "".obs;

  /// 线路数据
  RxList<String> playUrls = RxList<String>();

  Map<String, String>? playHeaders;

  /// 当前线路
  var currentLineIndex = -1;
  var currentLineInfo = "".obs;

  /// 退出倒计时
  var countdown = 60.obs;

  Timer? autoExitTimer;

  /// 设置的自动关闭时间（分钟）
  var autoExitMinutes = 60.obs;

  ///是否延迟自动关闭
  var delayAutoExit = false.obs;

  /// 是否启用自动关闭
  var autoExitEnable = false.obs;

  /// 是否禁用自动滚动聊天栏
  /// - 当用户向上滚动聊天栏时，不再自动滚动
  var disableAutoScroll = false.obs;

  /// 是否处于后台
  var isBackground = false;

  /// 播放恢复监听（用于重置断流重试计数）
  StreamSubscription? _playingRetrySubscription;

  /// 缓冲状态监听与看门狗定时器
  StreamSubscription? _bufferingSubscription;
  Timer? _bufferingWatchdog;

  /// 直播间加载失败
  var loadError = false.obs;
  Error? error;

  // 开播时长状态变量
  var liveDuration = "00:00:00".obs;
  Timer? _liveDurationTimer;

  /// 斗鱼签名地址定期刷新定时器
  ///
  /// 斗鱼 CDN 的 FLV 长连接会被服务端掐断（实测约 300 秒），且 token 一次性，
  /// ffmpeg 的 reconnect 用旧 token 重连会失败。在到期前主动刷新签名，
  /// 拿到新 token 后重新 open，避免卡在断流时刻。
  ///
  /// 刷新周期：280 秒（留 20 秒余量，避免刚好卡在 300 秒边界）
  /// 仅对斗鱼生效，其他平台不启动此定时器。
  Timer? _douyuRefreshTimer;

  /// 斗鱼签名刷新周期（秒）
  static const _douyuRefreshInterval = 280;

  @override
  void onInit() {
    WidgetsBinding.instance.addObserver(this);
    if (FollowService.instance.followList.isEmpty) {
      FollowService.instance.loadData();
    }
    initAutoExit();
    showDanmakuState.value = AppSettingsController.instance.danmuEnable.value;
    followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
    loadData();

    scrollController.addListener(scrollListener);

    //播放成功恢复后，重置重试计数，保证长时间观看时每次断流都有完整的重试次数
    _playingRetrySubscription = player.stream.playing.listen((playing) {
      if (playing) {
        mediaErrorRetryCount = 0;
      }
    });

    //缓冲看门狗：CDN 掐断连接时播放器可能收不到 EOF 而永久卡在缓冲状态，
    //缓冲持续超过10秒则主动重新获取播放地址恢复播放。
    //统一走 handleStreamStall，由它做串行化与冷却控制。
    _bufferingSubscription = player.stream.buffering.listen((buffering) {
      _bufferingWatchdog?.cancel();
      if (buffering) {
        _bufferingWatchdog = Timer.periodic(const Duration(seconds: 10), (_) {
          Log.d("缓冲超时，尝试恢复播放");
          handleStreamStall();
        });
      }
    });

    super.onInit();
  }

  void scrollListener() {
    if (!scrollController.hasClients || scrollController.positions.length != 1) {
      return;
    }
    if (scrollController.position.userScrollDirection ==
        ScrollDirection.forward) {
      disableAutoScroll.value = true;
    }
  }

  /// 初始化自动关闭倒计时
  void initAutoExit() {
    if (AppSettingsController.instance.autoExitEnable.value) {
      autoExitEnable.value = true;
      autoExitMinutes.value =
          AppSettingsController.instance.autoExitDuration.value;
      setAutoExit();
    } else {
      autoExitMinutes.value =
          AppSettingsController.instance.roomAutoExitDuration.value;
    }
  }

  void setAutoExit() {
    if (!autoExitEnable.value) {
      autoExitTimer?.cancel();
      return;
    }
    autoExitTimer?.cancel();
    countdown.value = autoExitMinutes.value * 60;
    autoExitTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      countdown.value -= 1;
      if (countdown.value <= 0) {
        timer = Timer(const Duration(seconds: 10), () async {
          await WakelockPlus.disable();
          await closeSelf();
        });
        autoExitTimer?.cancel();
        var delay = await Utils.showAlertDialog("定时关闭已到时,是否延迟关闭?",
            title: "延迟关闭", confirm: "延迟", cancel: "关闭", selectable: true);
        if (delay) {
          timer.cancel();
          delayAutoExit.value = true;
          showAutoExitSheet();
          setAutoExit();
        } else {
          delayAutoExit.value = false;
          await WakelockPlus.disable();
          await closeSelf();
        }
      }
    });
  }
  // 弹窗逻辑

  void refreshRoom() {
    //messages.clear();
    superChats.clear();
    liveDanmaku.stop();

    loadData();
  }

  /// 聊天栏始终滚动到底部
  void chatScrollToBottom() {
    if (scrollController.hasClients) {
      // 如果手动上拉过，就不自动滚动到底部
      if (disableAutoScroll.value) {
        return;
      }
      scrollController.jumpTo(scrollController.position.maxScrollExtent);
    }
  }

  /// 初始化弹幕接收事件
  void initDanmau() {
    liveDanmaku.onMessage = onWSMessage;
    liveDanmaku.onClose = onWSClose;
    liveDanmaku.onReady = onWSReady;
  }

  /// 接收到WebSocket信息
  void onWSMessage(LiveMessage msg) {
    if (msg.type == LiveMessageType.chat) {
      if (messages.length > 200 && !disableAutoScroll.value) {
        messages.removeAt(0);
      }

      // 关键词屏蔽检查
      for (var keyword in AppSettingsController.instance.shieldList) {
        Pattern? pattern;
        if (Utils.isRegexFormat(keyword)) {
          String removedSlash = Utils.removeRegexFormat(keyword);
          try {
            pattern = RegExp(removedSlash);
          } catch (e) {
            // should avoid this during add keyword
            Log.d("关键词：$keyword 正则格式错误");
          }
        } else {
          pattern = keyword;
        }
        if (pattern != null && msg.message.contains(pattern)) {
          Log.d("关键词：$keyword\n已屏蔽消息内容：${msg.message}");
          return;
        }
      }

      messages.add(msg);

      WidgetsBinding.instance.addPostFrameCallback(
        (_) => chatScrollToBottom(),
      );
      if (!liveStatus.value || isBackground) {
        return;
      }

      addDanmaku([
        DanmakuContentItem(
          msg.message,
          color: Color.fromARGB(
            255,
            msg.color.r,
            msg.color.g,
            msg.color.b,
          ),
        ),
      ]);
    } else if (msg.type == LiveMessageType.online) {
      online.value = msg.data;
    } else if (msg.type == LiveMessageType.superChat) {
      superChats.add(msg.data);
    }
  }

  /// 添加一条系统消息
  void addSysMsg(String msg) {
    messages.add(
      LiveMessage(
        type: LiveMessageType.chat,
        userName: "LiveSysMessage",
        message: msg,
        color: LiveMessageColor.white,
      ),
    );
  }

  /// 接收到WebSocket关闭信息
  void onWSClose(String msg) {
    addSysMsg(msg);
  }

  /// WebSocket准备就绪
  void onWSReady() {
    addSysMsg("弹幕服务器连接正常");
  }

  /// 加载直播间信息
  void loadData() async {
    try {
      SmartDialog.showLoading(msg: "");
      loadError.value = false;
      error = null;
      update();
      addSysMsg("正在读取直播间信息");
      detail.value = await site.liveSite.getRoomDetail(roomId: roomId);

      if (site.id == Constant.kDouyin) {
        // 1.6.0之前收藏的WebRid
        // 1.6.0收藏的RoomID
        // 1.6.0之后改回WebRid
        if (detail.value!.roomId != roomId) {
          var oldId = roomId;
          rxRoomId.value = detail.value!.roomId;
          if (followed.value) {
            // 更新关注列表
            DBService.instance.deleteFollow("${site.id}_$oldId");
            DBService.instance.addFollow(
              FollowUser(
                id: "${site.id}_$roomId",
                roomId: roomId,
                siteId: site.id,
                userName: detail.value!.userName,
                face: detail.value!.userAvatar,
                addTime: DateTime.now(),
              ),
            );
          } else {
            followed.value =
                DBService.instance.getFollowExist("${site.id}_$roomId");
          }
        }
      }

      getSuperChatMessage();

      addHistory();
      // 确认房间关注状态
      followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
      online.value = detail.value!.online;
      liveStatus.value = detail.value!.status || detail.value!.isRecord;
      if (liveStatus.value) {
        getPlayQualites();
      }
      if (detail.value!.isRecord) {
        addSysMsg("当前主播未开播，正在轮播录像");
      }
      addSysMsg("开始连接弹幕服务器");
      initDanmau();
      liveDanmaku.start(detail.value?.danmakuData);
      startLiveDurationTimer(); // 启动开播时长定时器
    } catch (e) {
      Log.logPrint(e);
      //SmartDialog.showToast(e.toString());
      loadError.value = true;
      error = e as Error;
    } finally {
      // 若 showLoading 未真正生效（例如子窗口里 FlutterSmartDialog 尚未初始化），
      // dismiss 会访问未赋值的 late 字段 loadingWidget 而抛异常。
      // 此时本就没有 loading 需要关闭，忽略即可。
      try {
        SmartDialog.dismiss(status: SmartStatus.loading);
      } catch (e) {
        Log.logPrint(e);
      }
    }
  }

  /// 初始化播放器
  void getPlayQualites() async {
    qualites.clear();
    currentQuality = -1;

    try {
      var playQualites =
          await site.liveSite.getPlayQualites(detail: detail.value!);

      if (playQualites.isEmpty) {
        SmartDialog.showToast("无法读取播放清晰度");
        return;
      }
      qualites.value = playQualites;
      var qualityLevel = await getQualityLevel();
      if (qualityLevel == 2) {
        //最高
        currentQuality = 0;
      } else if (qualityLevel == 0) {
        //最低
        currentQuality = playQualites.length - 1;
      } else {
        //中间值
        int middle = (playQualites.length / 2).floor();
        currentQuality = middle;
      }

      getPlayUrl();
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("无法读取播放清晰度");
    }
  }

  Future<int> getQualityLevel() async {
    var qualityLevel = AppSettingsController.instance.qualityLevel.value;
    try {
      var connectivityResult = await (Connectivity().checkConnectivity());
      if (connectivityResult.first == ConnectivityResult.mobile) {
        qualityLevel =
            AppSettingsController.instance.qualityLevelCellular.value;
      }
    } catch (e) {
      Log.logPrint(e);
    }
    return qualityLevel;
  }

  Future<void> getPlayUrl() async {
    playUrls.clear();
    currentQualityInfo.value = qualites[currentQuality].quality;
    currentLineInfo.value = "";
    currentLineIndex = -1;
    try {
      var playUrl = await site.liveSite.getPlayUrls(
          detail: detail.value!, quality: qualites[currentQuality]);
      if (playUrl.urls.isEmpty) {
        SmartDialog.showToast("无法读取播放地址");
        return;
      }
      playUrls.value = playUrl.urls;
      playHeaders = playUrl.headers;
      currentLineIndex = 0;
      currentLineInfo.value = "线路${currentLineIndex + 1}";
      //重置错误次数
      mediaErrorRetryCount = 0;
      initPlaylist();
      // 斗鱼：启动定期刷新定时器，在签名到期前主动续期
      _startDouyuRefreshTimer();
    } catch (e, stackTrace) {
      Log.e("获取播放地址失败：$e", stackTrace);
      SmartDialog.showToast("获取播放地址失败，请查看日志");
    }
  }

  /// 启动斗鱼签名定期刷新定时器
  ///
  /// 斗鱼 CDN 的 FLV 连接约 300 秒被掐断，token 一次性。在 280 秒时主动
  /// 重新签名并 open 新地址，避免 ffmpeg 用旧 token 重连失败。
  /// 仅对斗鱼生效；每次刷新成功后重置定时器，形成循环。
  /// 统一走 handleStreamStall，由它做串行化与冷却控制。
  void _startDouyuRefreshTimer() {
    if (site.id != "douyu") return;
    _douyuRefreshTimer?.cancel();
    _douyuRefreshTimer = Timer(
      const Duration(seconds: _douyuRefreshInterval),
      () async {
        if (_streamRecoveryStopped || !liveStatus.value) return;
        Log.d("斗鱼签名即将到期，主动刷新播放地址");
        // 取消定时器，避免刷新期间重复触发；刷新成功后重启
        _cancelDouyuRefreshTimer();
        final refreshed = await handleStreamStall();
        if (refreshed && !_streamRecoveryStopped && liveStatus.value) {
          _startDouyuRefreshTimer();
        }
      },
    );
  }

  /// 取消斗鱼签名定期刷新定时器
  void _cancelDouyuRefreshTimer() {
    _douyuRefreshTimer?.cancel();
    _douyuRefreshTimer = null;
  }

  /// 切换线路
  ///
  /// 与断流重试共用 [_refreshingPlayUrls] 这把锁：切线路同样会触发
  /// player.jump，若与重试并发会把 mpv 的 playlist 状态搅乱。
  Future<void> changePlayLine(int index) async {
    if (_streamRecoveryStopped || _refreshingPlayUrls) {
      return;
    }
    _retryPending = false;
    _refreshingPlayUrls = true;
    try {
      currentLineIndex = index;
      //重置错误次数
      mediaErrorRetryCount = 0;
      await setPlayer();
    } finally {
      _refreshingPlayUrls = false;
    }
  }

  /// 是否正在刷新播放地址（避免断流重试与缓冲看门狗并发刷新）
  var _refreshingPlayUrls = false;

  /// 冷却期间的断流信号合并为一次延后重试，不再跳转回已失效的旧地址。
  Timer? _retryCooldownTimer;
  var _retryPending = false;
  var _streamRecoveryStopped = false;

  bool get _streamRecoveryPaused =>
      !isIosPipActive.value &&
      isBackground &&
      AppSettingsController.instance.playerAutoPause.value;

  /// 重试冷却时间
  ///
  /// 斗鱼签名地址 expire=300 秒，但 CDN 可能在签名真正到期前就掐断连接。
  /// 没有冷却时，mediaEnd / mediaError / 缓冲看门狗会在同一秒内连续触发多次
  /// player.open，把 mpv 的 playlist 状态搅乱，表现为播放几分钟后画面卡死、
  /// 不报错、也没有 EOF。
  static const _retryCooldown = Duration(seconds: 10);

  /// 断流/缓冲停滞的统一处理入口
  ///
  /// 所有触发源（mediaEnd、mediaError、缓冲看门狗）都必须汇聚到这里，
  /// 由 [_refreshingPlayUrls] 串行化，并经过 [_retryCooldown] 冷却。
  /// 返回 true 表示已发起、合并或安排重拉流，不应再重放旧地址。
  Future<bool> handleStreamStall() async {
    if (_streamRecoveryStopped ||
        !liveStatus.value ||
        detail.value == null ||
        qualites.isEmpty) {
      return false;
    }
    if (_streamRecoveryPaused) {
      _retryPending = true;
      return true;
    }
    if (_refreshingPlayUrls) {
      Log.d("已有重拉流在进行，忽略本次断流信号");
      return true;
    }
    if (_retryCooldownTimer?.isActive ?? false) {
      Log.d("重试冷却中，已安排冷却结束后重拉");
      _retryPending = true;
      return true;
    }
    _retryPending = false;
    _startRetryCooldown();
    final refreshed = await refreshPlayUrls();
    if (!refreshed && !_streamRecoveryStopped && liveStatus.value) {
      // EOF 后可能已没有缓冲事件；接口暂时失败也必须保留下一次恢复机会。
      _retryPending = true;
      if (!(_retryCooldownTimer?.isActive ?? false)) {
        _startRetryCooldown();
      }
    }
    return refreshed;
  }

  void _startRetryCooldown() {
    _retryCooldownTimer?.cancel();
    _retryCooldownTimer = Timer(_retryCooldown, () {
      if (_retryPending) {
        _retryPending = false;
        handleStreamStall();
      }
    });
  }

  /// 重新请求播放地址并刷新播放
  ///
  /// 部分平台（如斗鱼）的流地址带时效签名，到期后 CDN 会主动断开连接，
  /// 此时重放旧地址会立刻失败，必须重新获取新签名的地址。
  ///
  /// [_refreshingPlayUrls] 在 player.open 真正完成后才解锁：open 是异步的，
  /// 若在 open 调用前后立刻解锁，三个断流触发源会各自并发拉一次地址、
  /// 各自 open 一次，mpv 的 playlist 状态会被搅乱。
  Future<bool> refreshPlayUrls() async {
    if (_streamRecoveryStopped || _refreshingPlayUrls) {
      return false;
    }
    _refreshingPlayUrls = true;
    try {
      LiveRoomDetail currentDetail;
      if (site.id == "huya") {
        final ok = await _refreshHuyaDetail();
        if (!ok) return false;
        currentDetail = detail.value!;
      } else {
        currentDetail = detail.value!;
      }
      var playUrl = await site.liveSite.getPlayUrls(
        detail: currentDetail,
        quality: qualites[currentQuality],
      );
      if (_streamRecoveryStopped || playUrl.urls.isEmpty) {
        return false;
      }
      if (_streamRecoveryPaused) {
        _retryPending = true;
        return true;
      }
      playUrls.value = playUrl.urls;
      playHeaders = playUrl.headers;
      if (currentLineIndex >= playUrls.length) {
        currentLineIndex = playUrls.length - 1;
      }
      // 等待 open 真正完成后再解锁，避免并发 open
      await initPlaylist();
      return true;
    } catch (e) {
      Log.logPrint(e);
      return false;
    } finally {
      _refreshingPlayUrls = false;
    }
  }

  /// 虎牙断流时重新获取房间详情与清晰度
  ///
  /// 返回 false 表示已下播或需要中止刷新。
  Future<bool> _refreshHuyaDetail() async {
    final newDetail = await site.liveSite.getRoomDetail(roomId: roomId);
    if (_streamRecoveryStopped) return false;
    // 空线路可能是正常下播，不能丢弃接口明确返回的直播状态。
    if (!newDetail.status) {
      detail.value = newDetail;
      liveStatus.value = false;
      _retryPending = false;
      _retryCooldownTimer?.cancel();
      _bufferingWatchdog?.cancel();
      errorMsg.value = "主播已下播";
      return false;
    }
    final newData = newDetail.data as HuyaUrlDataModel;
    // 如果新 detail 的线路为空，保留旧 detail 的线路（虎牙接口有时会返回空）
    if (newData.lines.isNotEmpty) {
      detail.value = newDetail;
      // 重新获取清晰度列表，确保 qualites 和新 detail 匹配
      final newQualites =
          await site.liveSite.getPlayQualites(detail: newDetail);
      if (newQualites.isNotEmpty) {
        qualites.value = newQualites;
        if (currentQuality >= qualites.length) {
          currentQuality = qualites.length - 1;
        }
      }
    } else {
      // 新 detail 线路为空，沿用旧 detail，只重新生成签名
      Log.d("虎牙房间接口返回空线路，沿用旧线路重新签名");
    }
    return true;
  }

  Future<void> initPlaylist() async {
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";

    final mediaList = playUrls.map((url) {
      var finalUrl = url;
      if (AppSettingsController.instance.playerForceHttps.value) {
        finalUrl = finalUrl.replaceAll("http://", "https://");
      }
      return Media(finalUrl, httpHeaders: playHeaders);
    }).toList();

    // 初始化播放器并设置 ao 参数
    await initializePlayer();
    if (_streamRecoveryStopped) return;
    if (_streamRecoveryPaused) {
      _retryPending = true;
      return;
    }

    await player.open(Playlist(mediaList, index: currentLineIndex));
  }

  Future<void> setPlayer() async {
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";

    await player.jump(currentLineIndex);
  }

  @override
  void mediaEnd() async {
    // open 过程中旧流也可能发出 EOF，不得再 jump 打断正在加载的新流。
    if (_streamRecoveryStopped || _refreshingPlayUrls) return;
    super.mediaEnd();
    // 虎牙断流后需要更多重试，因为 CDN 节点恢复需要时间
    final maxRetry = site.id == "huya" ? 5 : 2;
    if (mediaErrorRetryCount < maxRetry) {
      Log.d("播放结束，尝试第${mediaErrorRetryCount + 1}次刷新");
      if (mediaErrorRetryCount >= 1) {
        //延迟一秒再刷新
        await Future.delayed(const Duration(seconds: 1));
      }
      mediaErrorRetryCount += 1;
      // 失败和冷却都由统一入口安排重试，不能重放旧地址或关闭后的播放器。
      await handleStreamStall();
      return;
    }

    Log.d("播放结束");
    // 所有播放线路断开不等于主播已经下播。尤其是斗鱼签名地址到期时，
    // 若在这里把 liveStatus 置为 false，缓冲看门狗会被永久禁用，页面一直转圈。
    // 是否下播应以房间接口状态为准，这里保留直播状态以便继续拉取新地址。
    if (playUrls.length - 1 != currentLineIndex) {
      changePlayLine(currentLineIndex + 1);
    } else {
      await handleStreamStall();
    }
  }

  int mediaErrorRetryCount = 0;
  @override
  void mediaError(String error) async {
    if (_streamRecoveryStopped || _refreshingPlayUrls) return;
    super.mediaError(error);
    // 虎牙断流后需要更多重试，因为 CDN 节点恢复需要时间
    final maxRetry = site.id == "huya" ? 5 : 2;
    if (mediaErrorRetryCount < maxRetry) {
      Log.d("播放失败，尝试第${mediaErrorRetryCount + 1}次刷新");
      if (mediaErrorRetryCount >= 1) {
        //延迟一秒再刷新
        await Future.delayed(const Duration(seconds: 1));
      }
      mediaErrorRetryCount += 1;
      // 失败和冷却都由统一入口安排重试，不能重放旧地址或关闭后的播放器。
      await handleStreamStall();
      return;
    }

    if (playUrls.length - 1 == currentLineIndex) {
      // 所有线路都失败：尝试降低清晰度（部分房间高码率流不稳定）
      if (currentQuality > 0) {
        Log.d("所有线路失败，尝试降低清晰度");
        SmartDialog.showToast("当前清晰度不稳定，尝试降低清晰度");
        currentQuality -= 1;
        mediaErrorRetryCount = 0;
        await getPlayUrl();
        return;
      }
      // 已经是被低清晰度，给出明确提示
      errorMsg.value = "播放失败";
      SmartDialog.showToast("播放失败：当前房间流不稳定，请稍后重试");
      await handleStreamStall();
    } else {
      changePlayLine(currentLineIndex + 1);
    }
  }

  /// 读取SC
  void getSuperChatMessage() async {
    try {
      var sc =
          await site.liveSite.getSuperChatMessage(roomId: detail.value!.roomId);
      superChats.addAll(sc);
    } catch (e) {
      Log.logPrint(e);
      addSysMsg("SC读取失败");
    }
  }

  /// 移除掉已到期的SC
  void removeSuperChats() async {
    var now = DateTime.now().millisecondsSinceEpoch;
    superChats.value = superChats
        .where((x) => x.endTime.millisecondsSinceEpoch > now)
        .toList();
  }

  /// 添加历史记录
  void addHistory() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    var history = DBService.instance.getHistory(id);
    if (history != null) {
      history.updateTime = DateTime.now();
    }
    history ??= History(
      id: id,
      roomId: roomId,
      siteId: site.id,
      userName: detail.value?.userName ?? "",
      face: detail.value?.userAvatar ?? "",
      updateTime: DateTime.now(),
    );

    DBService.instance.addOrUpdateHistory(history);
  }

  /// 关注用户
  void followUser() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    DBService.instance.addFollow(
      FollowUser(
        id: id,
        roomId: roomId,
        siteId: site.id,
        userName: detail.value?.userName ?? "",
        face: detail.value?.userAvatar ?? "",
        addTime: DateTime.now(),
      ),
    );
    followed.value = true;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  /// 取消关注用户
  void removeFollowUser() async {
    if (detail.value == null) {
      return;
    }
    if (!await Utils.showAlertDialog("确定要取消关注该用户吗？", title: "取消关注")) {
      return;
    }

    var id = "${site.id}_$roomId";
    DBService.instance.deleteFollow(id);
    followed.value = false;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  void share() {
    if (detail.value == null) {
      return;
    }
    SharePlus.instance.share(ShareParams(uri: Uri.parse(detail.value!.url)));
  }

  void copyUrl() {
    if (detail.value == null) {
      return;
    }
    Utils.copyToClipboard(detail.value!.url);
    SmartDialog.showToast("已复制直播间链接");
  }

  /// 复制新生成的直播流
  void copyPlayUrl() async {
    // 未开播不复制
    if (!liveStatus.value) {
      return;
    }
    var playUrl = await site.liveSite
        .getPlayUrls(detail: detail.value!, quality: qualites[currentQuality]);
    if (playUrl.urls.isEmpty) {
      SmartDialog.showToast("无法读取播放地址");
      return;
    }
    Utils.copyToClipboard(playUrl.urls.first);
    SmartDialog.showToast("已复制播放直链");
  }

  /// 底部打开播放器设置
  void showDanmuSettingsSheet() {
    Utils.showBottomSheet(
      title: "弹幕设置",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          DanmuSettingsView(
            danmakuController: danmakuController,
            onTapDanmuShield: () {
              Get.back();
              showDanmuShield();
            },
          ),
        ],
      ),
    );
  }

  void showVolumeSlider(BuildContext targetContext) {
    SmartDialog.showAttach(
      targetContext: targetContext,
      alignment: Alignment.topCenter,
      displayTime: const Duration(seconds: 3),
      maskColor: const Color(0x00000000),
      builder: (context) {
        return Container(
          decoration: BoxDecoration(
            borderRadius: AppStyle.radius12,
            color: Theme.of(context).cardColor,
          ),
          padding: AppStyle.edgeInsetsA4,
          child: Obx(
            () => SizedBox(
              width: 200,
              child: Slider(
                min: 0,
                max: 100,
                value: currentVolume.value,
                onChanged: (newValue) {
                  setVolume(newValue);
                },
              ),
            ),
          ),
        );
      },
    );
  }

  void showQualitySheet() {
    Utils.showBottomSheet(
      title: "切换清晰度",
      child: RadioGroup(
        groupValue: currentQuality,
        onChanged: (e) {
          Get.back();
          currentQuality = e ?? 0;
          getPlayUrl();
        },
        child: ListView.builder(
          itemCount: qualites.length,
          itemBuilder: (_, i) {
            var item = qualites[i];
            return RadioListTile(
              value: i,
              title: Text(item.quality),
            );
          },
        ),
      ),
    );
  }

  void showPlayUrlsSheet() {
    Utils.showBottomSheet(
      title: "切换线路",
      child: RadioGroup(
        groupValue: currentLineIndex,
        onChanged: (e) {
          Get.back();
          //currentLineIndex = i;
          //setPlayer();
          changePlayLine(e ?? 0);
        },
        child: ListView.builder(
          itemCount: playUrls.length,
          itemBuilder: (_, i) {
            return RadioListTile(
              value: i,
              title: Text("线路${i + 1}"),
              secondary: Text(
                playUrls[i].contains(".flv") ? "FLV" : "HLS",
              ),
            );
          },
        ),
      ),
    );
  }

  void showPlayerSettingsSheet() {
    Utils.showBottomSheet(
      title: "画面尺寸",
      child: Obx(
        () => RadioGroup(
          groupValue: AppSettingsController.instance.scaleMode.value,
          onChanged: (e) {
            AppSettingsController.instance.setScaleMode(e ?? 0);
            updateScaleMode();
          },
          child: ListView(
            padding: AppStyle.edgeInsetsV12,
            children: const [
              RadioListTile(
                value: 0,
                title: Text("适应"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 1,
                title: Text("拉伸"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 2,
                title: Text("铺满"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 3,
                title: Text("16:9"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 4,
                title: Text("4:3"),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void showDanmuShield() {
    TextEditingController keywordController = TextEditingController();

    void addKeyword() {
      if (keywordController.text.isEmpty) {
        SmartDialog.showToast("请输入关键词");
        return;
      }

      AppSettingsController.instance
          .addShieldList(keywordController.text.trim());
      keywordController.text = "";
    }

    Utils.showBottomSheet(
      title: "关键词屏蔽",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          TextField(
            controller: keywordController,
            decoration: InputDecoration(
              contentPadding: AppStyle.edgeInsetsH12,
              border: const OutlineInputBorder(),
              hintText: "请输入关键词",
              suffixIcon: TextButton.icon(
                onPressed: addKeyword,
                icon: const Icon(Icons.add),
                label: const Text("添加"),
              ),
            ),
            onSubmitted: (e) {
              addKeyword();
            },
          ),
          AppStyle.vGap12,
          Obx(
            () => Text(
              "已添加${AppSettingsController.instance.shieldList.length}个关键词（点击移除）",
              style: Get.textTheme.titleSmall,
            ),
          ),
          AppStyle.vGap12,
          Obx(
            () => Wrap(
              runSpacing: 12,
              spacing: 12,
              children: AppSettingsController.instance.shieldList
                  .map(
                    (item) => InkWell(
                      borderRadius: AppStyle.radius24,
                      onTap: () {
                        AppSettingsController.instance.removeShieldList(item);
                      },
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border.all(color: Colors.grey),
                          borderRadius: AppStyle.radius24,
                        ),
                        padding: AppStyle.edgeInsetsH12.copyWith(
                          top: 4,
                          bottom: 4,
                        ),
                        child: Text(
                          item,
                          style: Get.textTheme.bodyMedium,
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }

  void showFollowUserSheet() {
    Utils.showBottomSheet(
      title: "关注列表",
      child: Obx(
        () => Stack(
          children: [
            RefreshIndicator(
              onRefresh: FollowService.instance.loadData,
              child: ListView.builder(
                itemCount: FollowService.instance.liveList.length,
                itemBuilder: (_, i) {
                  var item = FollowService.instance.liveList[i];
                  return Obx(
                    () => FollowUserItem(
                      item: item,
                      playing: rxSite.value.id == item.siteId &&
                          rxRoomId.value == item.roomId,
                      onTap: () {
                        Get.back();
                        resetRoom(
                          Sites.allSites[item.siteId]!,
                          item.roomId,
                        );
                      },
                    ),
                  );
                },
              ),
            ),
            if (Platform.isLinux || Platform.isWindows || Platform.isMacOS)
              Positioned(
                right: 12,
                bottom: 12,
                child: Obx(
                  () => DesktopRefreshButton(
                    refreshing: FollowService.instance.updating.value,
                    onPressed: FollowService.instance.loadData,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void showAutoExitSheet() {
    if (AppSettingsController.instance.autoExitEnable.value &&
        !delayAutoExit.value) {
      SmartDialog.showToast("已设置了全局定时关闭");
      return;
    }
    Utils.showBottomSheet(
      title: "定时关闭",
      child: ListView(
        children: [
          Obx(
            () => SwitchListTile(
              title: Text(
                "启用定时关闭",
                style: Get.textTheme.titleMedium,
              ),
              value: autoExitEnable.value,
              onChanged: (e) {
                autoExitEnable.value = e;

                setAutoExit();
                //controller.setAutoExitEnable(e);
              },
            ),
          ),
          Obx(
            () => ListTile(
              enabled: autoExitEnable.value,
              title: Text(
                "自动关闭时间：${autoExitMinutes.value ~/ 60}小时${autoExitMinutes.value % 60}分钟",
                style: Get.textTheme.titleMedium,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                var value = await showTimePicker(
                  context: Get.context!,
                  initialTime: TimeOfDay(
                    hour: autoExitMinutes.value ~/ 60,
                    minute: autoExitMinutes.value % 60,
                  ),
                  initialEntryMode: TimePickerEntryMode.inputOnly,
                  builder: (_, child) {
                    return MediaQuery(
                      data: Get.mediaQuery.copyWith(
                        alwaysUse24HourFormat: true,
                      ),
                      child: child!,
                    );
                  },
                );
                if (value == null || (value.hour == 0 && value.minute == 0)) {
                  return;
                }
                var duration =
                    Duration(hours: value.hour, minutes: value.minute);
                autoExitMinutes.value = duration.inMinutes;
                AppSettingsController.instance
                    .setRoomAutoExitDuration(autoExitMinutes.value);
                //setAutoExitDuration(duration.inMinutes);
                setAutoExit();
              },
            ),
          ),
        ],
      ),
    );
  }

  void openNaviteAPP() async {
    var naviteUrl = "";
    var webUrl = "";
    if (site.id == Constant.kBiliBili) {
      naviteUrl = "bilibili://live/${detail.value?.roomId}";
      webUrl = "https://live.bilibili.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyin) {
      var args = detail.value?.danmakuData as DouyinDanmakuArgs;
      naviteUrl = "snssdk1128://webcast_room?room_id=${args.roomId}";
      webUrl = "https://live.douyin.com/${args.webRid}";
    } else if (site.id == Constant.kHuya) {
      var args = detail.value?.danmakuData as HuyaDanmakuArgs;
      naviteUrl =
          "yykiwi://homepage/index.html?banneraction=https%3A%2F%2Fdiy-front.cdn.huya.com%2Fzt%2Ffrontpage%2Fcc%2Fupdate.html%3Fhyaction%3Dlive%26channelid%3D${args.subSid}%26subid%3D${args.subSid}%26liveuid%3D${args.subSid}%26screentype%3D1%26sourcetype%3D0%26fromapp%3Dhuya_wap%252Fclick%252Fopen_app_guide%26&fromapp=huya_wap/click/open_app_guide";
      webUrl = "https://www.huya.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyu) {
      naviteUrl =
          "douyulink://?type=90001&schemeUrl=douyuapp%3A%2F%2Froom%3FliveType%3D0%26rid%3D${detail.value?.roomId}";
      webUrl = "https://www.douyu.com/${detail.value?.roomId}";
    }
    try {
      await launchUrlString(naviteUrl, mode: LaunchMode.externalApplication);
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("无法打开APP，将使用浏览器打开");
      await launchUrlString(webUrl, mode: LaunchMode.externalApplication);
    }
  }

  void resetRoom(Site site, String roomId) async {
    if (this.site == site && this.roomId == roomId) {
      return;
    }

    rxSite.value = site;
    rxRoomId.value = roomId;

    // 清除全部消息
    liveDanmaku.stop();
    messages.clear();
    superChats.clear();
    danmakuController?.clear();

    // 重新设置LiveDanmaku
    liveDanmaku = site.liveSite.getDanmaku();

    // 重置方向和比例，避免切换房间时沿用上一个房间的竖屏状态
    isVertical.value = false;
    videoAspectRatio.value = 16 / 9;

    // 停止播放
    await player.stop();

    // 刷新信息
    loadData();
  }

  void copyErrorDetail() {
    Utils.copyToClipboard('''直播平台：${rxSite.value.name}
房间号：${rxRoomId.value}
错误信息：
${error?.toString()}
----------------
${error?.stackTrace}''');
    SmartDialog.showToast("已复制错误信息");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      Log.d("进入后台");
      //进入后台，关闭弹幕
      danmakuController?.clear();
      isBackground = true;
    } else
    //返回前台
    if (state == AppLifecycleState.resumed) {
      Log.d("返回前台");
      isBackground = false;
      if (_retryPending) handleStreamStall();
    }
  }

  @override
  void onIosManualPipStarted() {
    IosPipSessionManager.instance.onManualPipStarted(this);
  }

  @override
  Future<bool> onIosPipRestoreUserInterface(int? handle) {
    return IosPipSessionManager.instance.handleRestoreUserInterface(handle);
  }

  @override
  void onIosPipStopped({
    required bool restored,
    required bool inBackground,
  }) {
    unawaited(
      IosPipSessionManager.instance.handlePipStopped(
        this,
        restored: restored,
        inBackground: inBackground,
      ),
    );
  }

  // 用于启动开播时长计算和更新的函数
  void startLiveDurationTimer() {
    // 如果不是直播状态或者 showTime 为空，则不启动定时器
    if (!(detail.value?.status ?? false) || detail.value?.showTime == null) {
      liveDuration.value = "00:00:00"; // 未开播时显示 00:00:00
      _liveDurationTimer?.cancel();
      return;
    }

    try {
      int startTimeStamp = int.parse(detail.value!.showTime!);
      // 取消之前的定时器
      _liveDurationTimer?.cancel();
      // 创建新的定时器，每秒更新一次
      _liveDurationTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        liveDuration.value = formattedDuration;
      });
    } catch (e) {
      liveDuration.value = "--:--:--"; // 错误时显示 --:--:--
    }
  }

  @override
  void disposeStream() {
    _streamRecoveryStopped = true;
    _retryPending = false;
    _retryCooldownTimer?.cancel();
    _playingRetrySubscription?.cancel();
    _bufferingSubscription?.cancel();
    _bufferingWatchdog?.cancel();
    _cancelDouyuRefreshTimer();
    super.disposeStream();
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    scrollController.removeListener(scrollListener);
    autoExitTimer?.cancel();
    _cancelDouyuRefreshTimer();

    liveDanmaku.stop();
    danmakuController = null;
    _liveDurationTimer?.cancel(); // 页面关闭时取消定时器
    IosPipSessionManager.instance.clearIfHosted(this);
    super.onClose();
  }
}
