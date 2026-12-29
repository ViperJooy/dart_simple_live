import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:simple_live_core/src/common/core_error.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/interface/live_danmaku.dart';
import 'package:simple_live_core/src/interface/live_site.dart';
import 'package:simple_live_core/src/model/live_anchor_item.dart';
import 'package:simple_live_core/src/model/live_category.dart';
import 'package:simple_live_core/src/model/live_category_result.dart';
import 'package:simple_live_core/src/model/live_message.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:simple_live_core/src/model/live_play_url.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_room_item.dart';
import 'package:simple_live_core/src/model/live_search_result.dart';

class DouyuSite implements LiveSite {
  static const String kWebUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const int _maxBackupCdns = 3;
  static const Duration _backupBudget = Duration(milliseconds: 2000);

  @override
  String id = "douyu";

  @override
  String name = "斗鱼直播";

  @override
  LiveDanmaku getDanmaku() => DouyuDanmaku();

  Map<String, String> _webHeaders(String roomId) => {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent': kWebUserAgent,
        'accept': 'application/json, text/plain, */*',
        'accept-language': 'zh-CN,zh;q=0.9',
      };

  static bool _isFlagTruthy(dynamic value) {
    if (value == null || value == false) return false;
    if (value == true) return true;
    if (value is num) return value != 0;
    final s = value.toString().trim().toLowerCase();
    if (s.isEmpty || s == 'false' || s == '0') return false;
    final parsed = int.tryParse(s);
    if (parsed != null) return parsed != 0;
    return s == 'true';
  }

  static bool _isRestricted(dynamic obj) {
    if (obj is! Map) return false;
    const keys = [
      'is_password',
      'ban_display',
      'need_login',
      'ticket_required',
      'is_paid',
      'drm',
      'drm_type',
      'is_drm',
      'encrypted',
      'is_encrypted',
      'need_sign',
      'diamondFan',
    ];
    for (final key in keys) {
      if (_isFlagTruthy(obj[key])) return true;
    }
    return false;
  }

  /// 对 rtmp_live 查询串做单次分隔符反转义，避免破坏签名值里的 %26。
  static String unescapeQuerySeparators(String input) {
    final parts = input.split('&');
    if (parts.length <= 1) return input;
    final out = StringBuffer(parts.first);
    const entities = ['amp;', '#38;', '#x26;', '#X26;'];
    for (var i = 1; i < parts.length; i++) {
      out.write('&');
      var part = parts[i];
      for (final entity in entities) {
        if (part.startsWith(entity)) {
          part = part.substring(entity.length);
          break;
        }
      }
      out.write(part);
    }
    return out.toString();
  }

  /// 解析 HTTP Date 响应头为 Unix 秒，缺失或解析失败时回退本机当前秒。
  static int parseServerTimestamp(Headers headers) {
    final dateHeader = headers.value('date');
    if (dateHeader != null && dateHeader.isNotEmpty) {
      try {
        return HttpDate.parse(dateHeader).millisecondsSinceEpoch ~/ 1000;
      } catch (_) {}
    }
    return DateTime.now().millisecondsSinceEpoch ~/ 1000;
  }

  /// 基于斗鱼公开 `getEncryption` 返回的参数，在纯 Dart 中计算 `getH5PlayV1` 表单。
  static Map<String, String> buildEncryptionForm({
    required Map params,
    required String roomId,
    required String did,
    required int timestamp,
    required int rate,
    required String cdn,
  }) {
    final encTime = int.tryParse(params['enc_time']?.toString() ?? '');
    if (encTime == null || encTime < 0 || encTime > 32) {
      throw CoreError('斗鱼加密参数 enc_time 异常');
    }
    final isSpecial = int.tryParse(params['is_special']?.toString() ?? '');
    if (isSpecial != 0 && isSpecial != 1) {
      throw CoreError('斗鱼加密参数 is_special 异常');
    }
    final key = params['key']?.toString() ?? '';
    final randStr = params['rand_str']?.toString() ?? '';
    final encData = params['enc_data']?.toString() ?? '';
    if (key.isEmpty || randStr.isEmpty || encData.isEmpty) {
      throw CoreError('斗鱼加密参数缺失');
    }

    var value = randStr;
    for (var i = 0; i < encTime; i++) {
      value = md5.convert(utf8.encode('$value$key')).toString();
    }
    final suffix = isSpecial == 0 ? '$roomId$timestamp' : '';
    final auth = md5.convert(utf8.encode('$value$key$suffix')).toString();

    return {
      'enc_data': encData,
      'auth': auth,
      'did': did,
      'tt': timestamp.toString(),
      'cdn': cdn,
      'ver': 'Douyu_new',
      'rate': rate.toString(),
      'hevc': '0',
      'iar': '0',
      'fa': '0',
      'ive': '0',
      'sov': '0',
    };
  }

  /// 从 `getH5PlayV1` 响应的 data 中提取主线及 p2pMeta 备用边缘节点。
  static List<String> extractPlayUrls(Map data) {
    final rtmpUrl = data['rtmp_url']?.toString() ?? '';
    final rtmpLiveRaw = data['rtmp_live']?.toString() ?? '';
    if (rtmpUrl.isEmpty || rtmpLiveRaw.isEmpty) {
      return [];
    }
    final rtmpLive = unescapeQuerySeparators(rtmpLiveRaw);
    final baseUrl = rtmpUrl.endsWith('/')
        ? rtmpUrl.substring(0, rtmpUrl.length - 1)
        : rtmpUrl;
    final mainUrl = '$baseUrl/$rtmpLive';
    final urls = <String>[mainUrl];

    // 保留 p2pMeta 边缘节点展开：备用节点与主节点共享同一 token，主线断开时可无缝切换。
    final p2pMeta = data['p2pMeta'];
    if (p2pMeta is Map) {
      final bakEdge = p2pMeta['dyxp2p_bak_edge']?.toString();
      final sugEdge = p2pMeta['dyxp2p_sug_egde']?.toString();
      final scheme = baseUrl.startsWith('http://') ? 'http' : 'https';
      for (final edge in [bakEdge, sugEdge]) {
        if (edge != null && edge.isNotEmpty) {
          final backupBase = baseUrl.replaceAll(
            RegExp(r'https?://[^/]+'),
            '$scheme://$edge',
          );
          final fullBackupUrl = '$backupBase/$rtmpLive';
          if (!urls.contains(fullBackupUrl)) {
            urls.add(fullBackupUrl);
          }
        }
      }
    }
    return urls;
  }

  /// 解析 `getH5PlayV1` 返回的可用 CDN 列表，排除受限/非法项并将 `scdn*` 排到最后。
  static List<String> extractCdns(Map data) {
    final raw = data['cdnsWithName'];
    if (raw is! List) return [];
    final cdns = <String>[];
    final seen = <String>{};
    for (final item in raw) {
      if (item is! Map || _isRestricted(item)) continue;
      final cdn = item['cdn']?.toString() ?? '';
      if (cdn.isEmpty ||
          cdn.length > 64 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(cdn)) {
        continue;
      }
      if (seen.add(cdn)) {
        cdns.add(cdn);
      }
    }
    cdns.sort((a, b) {
      final aScdn = a.startsWith('scdn');
      final bScdn = b.startsWith('scdn');
      if (aScdn == bScdn) return 0;
      return aScdn ? 1 : -1;
    });
    return cdns;
  }

  /// 解析 `getH5PlayV1` 返回的清晰度列表。
  /// 当请求 rate=0 时访客可能实际只获配较低档位，过滤未获配高档和受限档位。
  static List<LivePlayQuality> extractQualities(Map data, List<String> cdns) {
    final actualRate = int.tryParse(data['rate']?.toString() ?? '');
    final rawRates = data['multirates'];
    final rows = rawRates is List ? rawRates : const [];
    final blockedRates = <int>{};
    for (final row in rows) {
      if (row is Map && _isRestricted(row)) {
        final rate = int.tryParse(row['rate']?.toString() ?? '');
        if (rate != null) blockedRates.add(rate);
      }
    }

    final qualities = <LivePlayQuality>[];
    final seen = <int>{...blockedRates};
    var startIndex = 0;
    if (actualRate != null) {
      final found = rows.indexWhere(
        (row) =>
            row is Map &&
            int.tryParse(row['rate']?.toString() ?? '') == actualRate,
      );
      if (found >= 0) {
        startIndex = found;
      } else {
        qualities.add(
          LivePlayQuality(
            quality: '默认',
            data: DouyuPlayData(actualRate, cdns),
          ),
        );
        seen.add(actualRate);
      }
    }

    for (var i = startIndex; i < rows.length; i++) {
      final item = rows[i];
      if (item is! Map) continue;
      final rate = int.tryParse(item['rate']?.toString() ?? '');
      if (rate == null) continue;
      if (rate == 0 && actualRate != null && actualRate != 0) continue;
      if (!seen.add(rate)) continue;
      final rawName = item['name']?.toString().trim() ?? '';
      qualities.add(
        LivePlayQuality(
          quality: rawName.isNotEmpty ? rawName : '清晰度 $rate',
          data: DouyuPlayData(rate, cdns),
        ),
      );
    }
    return qualities;
  }

  /// 调用 `getEncryption` 获取签名参数并请求 `getH5PlayV1`。
  Future<Map> _fetchH5PlayV1(
    String roomId, {
    required String did,
    required int rate,
    required String cdn,
  }) async {
    final headers = _webHeaders(roomId);
    final encResp = await HttpClient.instance.getResponse(
      'https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption',
      queryParameters: {'did': did},
      header: headers,
      responseType: ResponseType.json,
    );
    final timestamp = parseServerTimestamp(encResp.headers);
    final encJson = encResp.data is String
        ? json.decode(encResp.data as String)
        : encResp.data;
    if (encJson is! Map) {
      throw CoreError('斗鱼加密参数响应异常');
    }
    final encError = int.tryParse(
          (encJson['error'] ?? encJson['code'] ?? '').toString(),
        ) ??
        -1;
    if (encError != 0) {
      throw CoreError(
        encJson['msg']?.toString() ?? '斗鱼加密参数请求失败',
        statusCode: encError == 403 || encError == 429 ? encError : 0,
      );
    }
    final encParams = encJson['data'];
    if (encParams is! Map) {
      throw CoreError('斗鱼加密参数数据为空');
    }

    final form = buildEncryptionForm(
      params: encParams,
      roomId: roomId,
      did: did,
      timestamp: timestamp,
      rate: rate,
      cdn: cdn,
    );
    final result = await HttpClient.instance.postJson(
      'https://www.douyu.com/lapi/live/getH5PlayV1/$roomId',
      data: form,
      header: headers,
      formUrlEncoded: true,
    );
    final playJson = result is String ? json.decode(result) : result;
    if (playJson is! Map) {
      throw CoreError('斗鱼取流响应异常');
    }
    final playError = int.tryParse(
          (playJson['error'] ?? playJson['code'] ?? '').toString(),
        ) ??
        -1;
    if (playError != 0) {
      throw CoreError(
        playJson['msg']?.toString() ?? '斗鱼取流失败($playError)',
        statusCode: playError == 401 || playError == 403 || playError == 429
            ? playError
            : 0,
      );
    }
    final data = playJson['data'];
    if (data is! Map) {
      throw CoreError('斗鱼取流数据为空');
    }
    return data;
  }

  String _resolveDid(LiveRoomDetail detail) {
    final raw = detail.data?.toString() ?? '';
    if (raw.isNotEmpty &&
        raw.length <= 36 &&
        RegExp(r'^[a-zA-Z0-9]+$').hasMatch(raw)) {
      return raw;
    }
    return generateRandomString(32);
  }

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://m.douyu.com/api/cate/list",
    );
    var subCateList = result["data"]["cate2Info"] as List;
    for (var item in result["data"]["cate1Info"]) {
      var cate1Id = item["cate1Id"];
      var cate1Name = item["cate1Name"];
      List<LiveSubCategory> subCategories = [];
      subCateList.where((x) => x["cate1Id"] == cate1Id).forEach((element) {
        subCategories.add(
          LiveSubCategory(
            pic: element["icon"],
            id: element["cate2Id"].toString(),
            parentId: cate1Id.toString(),
            name: element["cate2Name"].toString(),
          ),
        );
      });
      categories.add(
        LiveCategory(
          id: cate1Id.toString(),
          name: cate1Name.toString(),
          children: subCategories,
        ),
      );
    }
    // 根据ID排序
    categories.sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));

    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/gapi/rkc/directory/mixList/2_${category.id}/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final did = _resolveDid(detail);
    final data = await _fetchH5PlayV1(
      detail.roomId,
      did: did,
      rate: 0,
      cdn: '',
    );
    final cdns = extractCdns(data);
    return extractQualities(data, cdns);
  }

  /// 对斗鱼播放 URL 做稳定分组排序：直连域名（如 `.douyucdn.cn` / `.douyucdn2.cn`）
  /// 排在 `.edgesrv.com` 等边缘 P2P 中继节点之前，组内保持原有 CDN 与 p2pMeta 顺序。
  static List<String> sortUrlsDirectFirst(List<String> urls) {
    final indexed = urls.indexed.toList()
      ..sort((a, b) {
        final aHost = Uri.tryParse(a.$2)?.host.toLowerCase() ?? '';
        final bHost = Uri.tryParse(b.$2)?.host.toLowerCase() ?? '';
        final aEdge = aHost.endsWith('.edgesrv.com') || aHost == 'edgesrv.com';
        final bEdge = bHost.endsWith('.edgesrv.com') || bHost == 'edgesrv.com';
        if (aEdge != bEdge) return aEdge ? 1 : -1;
        return a.$1.compareTo(b.$1);
      });
    return [for (final entry in indexed) entry.$2];
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    // 每次取流都重新走 getEncryption + getH5PlayV1，避免复用过期 tt/auth。
    final did = _resolveDid(detail);
    final playData = quality.data as DouyuPlayData;

    // 按已排好序的 CDN（非 scdn* 在前）取前 3 个并行请求，消除串行阻塞，
    // 也不再先发 cdn: '' 避免把慢的 edgesrv.com 顶在第一条。
    final seenCdns = <String>{};
    final targets = <String>[];
    for (final cdn in playData.cdns) {
      if (cdn.isNotEmpty && seenCdns.add(cdn)) {
        targets.add(cdn);
        if (targets.length >= _maxBackupCdns) break;
      }
    }
    if (targets.isEmpty) {
      targets.add('');
    }

    final directTargets = <String>[];
    final scdnTargets = <String>[];
    for (final cdn in targets) {
      if (cdn.startsWith('scdn')) {
        scdnTargets.add(cdn);
      } else {
        directTargets.add(cdn);
      }
    }

    Future<List<String>> fetchOne(String cdn) async {
      try {
        final data = await _fetchH5PlayV1(
          detail.roomId,
          did: did,
          rate: playData.rate,
          cdn: cdn,
        ).timeout(_backupBudget);
        return extractPlayUrls(data);
      } catch (_) {
        return const <String>[];
      }
    }

    final directFutures = directTargets.map(fetchOne).toList();
    final scdnResults = List<List<String>?>.filled(scdnTargets.length, null);
    final scdnFutures = <Future<void>>[
      for (var i = 0; i < scdnTargets.length; i++)
        fetchOne(scdnTargets[i]).then((value) {
          scdnResults[i] = value;
        }),
    ];

    final directResults = await Future.wait(directFutures);
    final hasDirect = directResults.any((list) => list.isNotEmpty);
    if (scdnFutures.isNotEmpty) {
      if (hasDirect) {
        // 直连 CDN 已成功拿到地址，仅再给并行中的 scdn* 最多 100ms，不拖慢起播。
        try {
          await Future.wait(scdnFutures)
              .timeout(const Duration(milliseconds: 100));
        } catch (_) {}
      } else {
        await Future.wait(scdnFutures);
      }
    }

    final urls = <String>[];
    final seenUrls = <String>{};
    void appendUnique(List<String> candidates) {
      for (final url in candidates) {
        if (url.isNotEmpty && seenUrls.add(url)) {
          urls.add(url);
        }
      }
    }

    for (final list in directResults) {
      appendUnique(list);
    }
    for (final list in scdnResults) {
      if (list != null) appendUnique(list);
    }

    // 若指定 CDN 并行结果全空，兜底请求一次默认 cdn: ''
    if (urls.isEmpty && playData.cdns.isNotEmpty) {
      final fallbackData = await _fetchH5PlayV1(
        detail.roomId,
        did: did,
        rate: playData.rate,
        cdn: '',
      );
      appendUnique(extractPlayUrls(fallbackData));
    }

    return LivePlayUrl(
      urls: sortUrlsDirectFirst(urls),
    );
  }

  /// 兼容旧调用方的单 CDN 取流方法，走 getEncryption + getH5PlayV1。
  Future<String> getPlayUrl(
    String roomId,
    String did,
    int rate,
    String cdn,
  ) async {
    final data = await _fetchH5PlayV1(
      roomId,
      did: did,
      rate: rate,
      cdn: cdn,
    );
    final urls = extractPlayUrls(data);
    return urls.join('|');
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/weblist/apinc/allpage/6/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);
    final realRoomId = roomInfo['room_id'].toString();

    String? showTime = roomInfo['show_time']?.toString();
    if (showTime == null || showTime.isEmpty || showTime == '0') {
      try {
        final h5RoomInfo = await HttpClient.instance.getJson(
          "https://www.douyu.com/swf_api/h5room/$realRoomId",
          queryParameters: {},
          header: _webHeaders(realRoomId),
        );
        showTime = h5RoomInfo["data"]?["show_time"]?.toString();
      } catch (_) {}
    }

    if (showTime != null && showTime.isNotEmpty && showTime != '0') {
      try {
        int startTimeStamp = int.parse(showTime);
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        print('斗鱼直播间 $roomId 开播时长: $formattedDuration');
      } catch (e) {
        print('计算开播时长出错: $e');
      }
    }

    final did = generateRandomString(32);

    return LiveRoomDetail(
      cover: roomInfo["room_pic"].toString(),
      online: int.tryParse(roomInfo["room_biz_all"]["hot"].toString()) ?? 0,
      roomId: realRoomId,
      title: roomInfo["room_name"].toString(),
      userName: roomInfo["owner_name"].toString(),
      userAvatar: roomInfo["owner_avatar"].toString(),
      introduction: roomInfo["show_details"].toString(),
      notice: "",
      status: roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1,
      danmakuData: realRoomId,
      data: did,
      url: "https://www.douyu.com/$roomId",
      isRecord: roomInfo["videoLoop"] == 1,
      showTime: showTime,
    );
  }

  static const _searchPageSize = 20;

  static bool _hasMoreSearchResults(Map data, int page, int count) {
    final total = int.tryParse(data["total"].toString());
    if (total == null) return count >= _searchPageSize;
    return count > 0 && page * _searchPageSize < total;
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchShow",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": _searchPageSize,
      },
      header: {
        'User-Agent': kWebUserAgent,
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );
    if (result['error'] != 0) {
      throw Exception(result['msg']);
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["relateShow"]) {
      var roomItem = LiveRoomItem(
        roomId: item["rid"].toString(),
        title: item["roomName"].toString(),
        cover: item["roomSrc"].toString(),
        userName: item["nickName"].toString(),
        online: parseHotNum(item["hot"].toString()),
      );
      items.add(roomItem);
    }
    final hasMore = _hasMoreSearchResults(result["data"], page, items.length);
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  Future<Map> _getRoomInfo(String roomId) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/betard/$roomId",
      queryParameters: {},
      header: _webHeaders(roomId),
    );
    Map roomInfo;
    if (result is String) {
      roomInfo = json.decode(result)["room"];
    } else {
      roomInfo = result["room"];
    }
    return roomInfo;
  }

  // 生成指定长度的16进制随机字符串
  String generateRandomString(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(16));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item.toRadixString(16));
    }
    return stringBuffer.toString();
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchUser",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": _searchPageSize,
        "filterType": 1,
      },
      header: {
        'User-Agent': kWebUserAgent,
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["relateUser"]) {
      var liveStatus =
          (int.tryParse(item["anchorInfo"]["isLive"].toString()) ?? 0) == 1;
      var roomType =
          (int.tryParse(item["anchorInfo"]["roomType"].toString()) ?? 0);
      var roomItem = LiveAnchorItem(
        roomId: item["anchorInfo"]["rid"].toString(),
        avatar: item["anchorInfo"]["avatar"].toString(),
        userName: item["anchorInfo"]["nickName"].toString(),
        liveStatus: liveStatus && roomType == 0,
      );
      items.add(roomItem);
    }
    final hasMore = _hasMoreSearchResults(result["data"], page, items.length);
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1;
  }

  int parseHotNum(String hn) {
    try {
      var num = double.parse(hn.replaceAll("万", ""));
      if (hn.contains("万")) {
        num *= 10000;
      }
      return num.round();
    } catch (_) {
      return -999;
    }
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    // 尚不支持
    return Future.value([]);
  }
}

class DouyuPlayData {
  final int rate;
  final List<String> cdns;
  DouyuPlayData(this.rate, this.cdns);
}
