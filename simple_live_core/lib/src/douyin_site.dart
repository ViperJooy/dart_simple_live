import 'dart:convert';
import 'dart:math';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/convert_helper.dart';
import 'package:simple_live_core/src/common/douyin_pace_parser.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/scripts/douyin_sign.dart';

class DouyinSite implements LiveSite {
  @override
  String id = "douyin";

  @override
  String name = "抖音直播";

  @override
  LiveDanmaku getDanmaku() => DouyinDanmaku();

  /// 使用 QQBrowser User-Agent（参考 DouyinLiveRecorder）
  static const String kDefaultUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/116.0.5845.97 Safari/537.36 Core/1.116.567.400 QQBrowser/19.7.6764.400";

  static const String kDefaultReferer = "https://live.douyin.com";

  static const String kDefaultAuthority = "live.douyin.com";

  /// 默认 Cookie - 只需要 ttwid 字段即可获取所有画质（包括蓝光）
  /// 经过测试验证，LOGIN_STATUS=1 等其他字段都是可选的
  static const String kDefaultCookie =
      "ttwid=1%7CB1qls3GdnZhUov9o2NxOMxxYS2ff6OSvEWbv0ytbES4%7C1680522049%7C280d802d6d478e3e78d0c807f7c487e7ffec0ae4e5fdd6a0fe74c3c6af149511";

  /// 用户设置的 cookie
  String cookie = "";

  void _logDebug(String msg) {
    // 同时使用 print 和 CoreLog 确保日志输出
    print("[Douyin] $msg");
    CoreLog.d("[Douyin] $msg");
  }

  Map<String, dynamic> headers = {
    "Authority": kDefaultAuthority,
    "Referer": kDefaultReferer,
    "User-Agent": kDefaultUserAgent,
  };

  /// 动态获取的 Cookie（ttwid 等），替代硬编码的过期 ttwid
  String _dynamicCookie = "";
  DateTime? _dynamicCookieTime;
  Future<String>? _cookieRefreshFuture;

  Future<Map<String, dynamic>> getRequestHeaders() async {
    // 如果用户已设置 cookie，直接使用用户的 cookie
    if (cookie.isNotEmpty) {
      headers["cookie"] = cookie;
      return headers;
    }

    // 优先使用动态获取的 ttwid cookie，硬编码 ttwid 仅作为兜底
    try {
      headers["cookie"] = await _getDynamicCookie();
    } catch (e) {
      CoreLog.error(e);
      if (!(headers["cookie"]?.toString().isNotEmpty ?? false)) {
        headers["cookie"] = kDefaultCookie;
      }
    }
    return headers;
  }

  /// 通过 HEAD 请求动态获取 ttwid 等 Cookie，缓存 12 小时
  /// - [forceRefresh] 强制刷新（接口疑似被风控拦截时使用）
  Future<String> _getDynamicCookie({bool forceRefresh = false}) {
    if (!forceRefresh &&
        _dynamicCookie.isNotEmpty &&
        _dynamicCookieTime != null &&
        DateTime.now().difference(_dynamicCookieTime!).inHours < 12) {
      return Future.value(_dynamicCookie);
    }
    // 防止并发请求时重复刷新
    return _cookieRefreshFuture ??= _fetchDynamicCookie()
        .whenComplete(() => _cookieRefreshFuture = null);
  }

  Future<String> _fetchDynamicCookie() async {
    var requestHeaders = Map<String, dynamic>.from(headers)..remove("cookie");
    var headResp = await HttpClient.instance.head(
      "https://live.douyin.com",
      header: requestHeaders,
    );
    var dyCookie = "";
    headResp.headers["set-cookie"]?.forEach((element) {
      var item = element.split(";")[0];
      if (item.contains("ttwid") ||
          item.contains("__ac_nonce") ||
          item.contains("msToken")) {
        dyCookie += "$item;";
      }
    });
    if (dyCookie.isEmpty) {
      throw Exception("未能从抖音获取到 Cookie");
    }
    _dynamicCookie = dyCookie;
    _dynamicCookieTime = DateTime.now();
    _logDebug("动态 Cookie 已更新");
    return dyCookie;
  }

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getText(
      "https://live.douyin.com/",
      queryParameters: {},
      header: await getRequestHeaders(),
    );

    var renderData =
        RegExp(
          r'\{\\"pathname\\":\\"\/\\",\\"categoryData.*?\]\\n',
        ).firstMatch(result)?.group(0) ??
        "";
    var renderDataJson = json.decode(
      renderData
          .trim()
          .replaceAll('\\"', '"')
          .replaceAll(r"\\", r"\")
          .replaceAll(']\\n', ""),
    );

    for (var item in renderDataJson["categoryData"]) {
      List<LiveSubCategory> subs = [];
      var id = '${item["partition"]["id_str"]},${item["partition"]["type"]}';
      for (var subItem in item["sub_partition"]) {
        var subCategory = LiveSubCategory(
          id: '${subItem["partition"]["id_str"]},${subItem["partition"]["type"]}',
          name: asT<String?>(subItem["partition"]["title"]) ?? "",
          parentId: id,
          pic: "",
        );
        subs.add(subCategory);
      }

      var category = LiveCategory(
        children: subs,
        id: id,
        name: asT<String?>(item["partition"]["title"]) ?? "",
      );
      subs.insert(
        0,
        LiveSubCategory(
          id: category.id,
          name: category.name,
          parentId: category.id,
          pic: "",
        ),
      );
      categories.add(category);
    }
    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var ids = category.id.split(',');
    var partitionId = ids[0];
    var partitionType = ids[1];

    String serverUrl =
        "https://live.douyin.com/webcast/web/partition/detail/room/v2/";
    var uri = Uri.parse(serverUrl).replace(
      scheme: "https",
      port: 443,
      queryParameters: {
        "aid": '6383',
        "app_name": "douyin_web",
        "live_id": '1',
        "device_platform": "web",
        "language": "zh-CN",
        "enter_from": "link_share",
        "cookie_enabled": "true",
        "screen_width": "1980",
        "screen_height": "1080",
        "browser_language": "zh-CN",
        "browser_platform": "Win32",
        "browser_name": "Edge",
        "browser_version": "125.0.0.0",
        "browser_online": "true",
        "count": '15',
        "offset": ((page - 1) * 15).toString(),
        "partition": partitionId,
        "partition_type": partitionType,
        "req_from": '2',
      },
    );
    var requestUrl = DouyinSign.getAbogusUrl(uri.toString(), kDefaultUserAgent);

    var result = await HttpClient.instance.getJson(
      requestUrl,
      header: await getRequestHeaders(),
    );

    var hasMore = (result["data"]["data"] as List).length >= 15;
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["data"]) {
      var roomItem = LiveRoomItem(
        roomId: item["web_rid"],
        title: item["room"]["title"].toString(),
        cover: item["room"]["cover"]["url_list"][0].toString(),
        userName: item["room"]["owner"]["nickname"].toString(),
        online:
            int.tryParse(
              item["room"]["room_view_stats"]["display_value"].toString(),
            ) ??
            0,
      );
      items.add(roomItem);
    }
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    String serverUrl =
        "https://live.douyin.com/webcast/web/partition/detail/room/v2/";
    var uri = Uri.parse(serverUrl).replace(
      scheme: "https",
      port: 443,
      queryParameters: {
        "aid": '6383',
        "app_name": "douyin_web",
        "live_id": '1',
        "device_platform": "web",
        "language": "zh-CN",
        "enter_from": "link_share",
        "cookie_enabled": "true",
        "screen_width": "1980",
        "screen_height": "1080",
        "browser_language": "zh-CN",
        "browser_platform": "Win32",
        "browser_name": "Edge",
        "browser_version": "125.0.0.0",
        "browser_online": "true",
        "count": '15',
        "offset": ((page - 1) * 15).toString(),
        "partition": '720',
        "partition_type": '1',
        "req_from": '2',
      },
    );
    var requestUrl = DouyinSign.getAbogusUrl(uri.toString(), kDefaultUserAgent);

    var result = await HttpClient.instance.getJson(
      requestUrl,
      header: await getRequestHeaders(),
    );

    var hasMore = (result["data"]["data"] as List).length >= 15;
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["data"]) {
      var roomItem = LiveRoomItem(
        roomId: item["web_rid"],
        title: item["room"]["title"].toString(),
        cover: item["room"]["cover"]["url_list"][0].toString(),
        userName: item["room"]["owner"]["nickname"].toString(),
        online:
            int.tryParse(
              item["room"]["room_view_stats"]["display_value"].toString(),
            ) ??
            0,
      );
      items.add(roomItem);
    }
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    // 有两种roomId，一种是webRid，一种是roomId
    // roomId是一次性的，用户每次重新开播都会生成一个新的roomId
    // roomId一般长度为19位，例如：7376429659866598196
    // webRid是固定的，用户每次开播都是同一个webRid
    // webRid一般长度为11-12位，例如：416144012050
    // 这里简单进行判断，如果roomId长度小于15，则认为是webRid
    if (roomId.length <= 16) {
      var webRid = roomId;
      return await getRoomDetailByWebRid(webRid);
    }

    return await getRoomDetailByRoomId(roomId);
  }

  /// 通过roomId获取直播间信息
  /// - [roomId] 直播间ID
  /// - 返回直播间信息
  Future<LiveRoomDetail> getRoomDetailByRoomId(String roomId) async {
    // 读取房间信息
    var roomData = await _getRoomDataByRoomId(roomId);

    // 通过房间信息获取WebRid
    var webRid = roomData["data"]["room"]["owner"]["web_rid"].toString();

    // 读取用户唯一ID，用于弹幕连接
    // 似乎这个参数不是必须的，先随机生成一个
    //var userUniqueId = await _getUserUniqueId(webRid);
    var userUniqueId = generateRandomNumber(12).toString();

    var room = roomData["data"]["room"];
    var owner = room["owner"];

    var status = asT<int?>(room["status"]) ?? 0;

    // roomId是一次性的，用户每次重新开播都会生成一个新的roomId
    // 所以如果roomId对应的直播间状态不是直播中，就通过webRid获取直播间信息
    if (status == 4) {
      var result = await getRoomDetailByWebRid(webRid);
      return result;
    }

    var roomStatus = status == 2;
    // 主要是为了获取cookie,用于弹幕websocket连接
    var headers = await getRequestHeaders();

    return LiveRoomDetail(
      roomId: webRid,
      title: room["title"].toString(),
      cover: roomStatus ? room["cover"]["url_list"][0].toString() : "",
      userName: owner["nickname"].toString(),
      userAvatar: owner["avatar_thumb"]["url_list"][0].toString(),
      online: roomStatus
          ? asT<int?>(room["room_view_stats"]["display_value"]) ?? 0
          : 0,
      status: roomStatus,
      url: "https://live.douyin.com/$webRid",
      introduction: owner["signature"].toString(),
      notice: "",
      danmakuData: DouyinDanmakuArgs(
        webRid: webRid,
        roomId: roomId,
        userId: userUniqueId,
        cookie: headers["cookie"],
      ),
      data: room["stream_url"],
    );
  }

  /// 通过WebRid获取直播间信息
  /// 优先走轻量 `web/enter` JSON API（秒开），失败或被风控拦截时自动降级至
  /// 新版网页 `self.__pace_f.push` 静态分块解析（免 a_bogus 与额外 HEAD 请求）。
  Future<LiveRoomDetail> getRoomDetailByWebRid(String webRid) async {
    try {
      return await _getRoomDetailByWebRidApi(webRid);
    } catch (e) {
      _logDebug("enter API 失败，回退网页 Pace 解析: $e");
      CoreLog.error(e);
    }
    return await _getRoomDetailByWebRidPace(webRid);
  }

  /// 优先通过 `GET https://live.douyin.com/$webRid` 的 Pace 静态分块获取直播间信息，
  /// 并从同一响应头 `set-cookie` 提取 `ttwid` 供弹幕复用。
  Future<LiveRoomDetail> _getRoomDetailByWebRidPace(String webRid) async {
    final requestHeaders = <String, dynamic>{
      'Authority': kDefaultAuthority,
      'Referer': kDefaultReferer,
      'User-Agent': kDefaultUserAgent,
    };
    if (cookie.isNotEmpty) {
      requestHeaders['Cookie'] = cookie;
    } else if (_dynamicCookie.isNotEmpty) {
      requestHeaders['Cookie'] = _dynamicCookie;
    }

    final resp = await HttpClient.instance.getResponse(
      'https://live.douyin.com/$webRid',
      header: requestHeaders,
    );
    final result = resp.data?.toString() ?? '';
    if (result.isEmpty) {
      throw Exception('抖音直播页返回为空');
    }

    // 检查是否触发安全验证/验证码页面
    final titleMatch = RegExp(r'<title>([\s\S]*?)</title>').firstMatch(result);
    final pageTitle = titleMatch?.group(1) ?? '';
    if (result.contains('__ac_nonce') ||
        pageTitle.contains('安全验证') ||
        pageTitle.contains('验证码')) {
      throw Exception('抖音直播页触发安全验证');
    }

    // 直接从当前响应提取 ttwid，无需额外 HEAD 请求
    var dyCookie = cookie.isNotEmpty ? cookie : _dynamicCookie;
    final setCookies = resp.headers['set-cookie'];
    if (cookie.isEmpty && setCookies != null && setCookies.isNotEmpty) {
      final extracted = StringBuffer();
      for (final element in setCookies) {
        final item = element.split(';').first.trim();
        if (item.startsWith('ttwid=') ||
            item.startsWith('__ac_nonce=') ||
            item.startsWith('msToken=')) {
          extracted.write('$item;');
        }
      }
      if (extracted.isNotEmpty) {
        dyCookie = extracted.toString();
        _dynamicCookie = dyCookie;
        _dynamicCookieTime = DateTime.now();
      }
    }

    final roomStore = DouyinPaceParser.extractField(
      result,
      'roomStore',
      accept: (value) {
        if (value is! Map) return false;
        final room = value['roomInfo']?['room'];
        return room is Map && (room['status'] != null || room['id_str'] != null);
      },
    );
    if (roomStore is! Map || roomStore['roomInfo'] is! Map) {
      throw Exception('抖音直播页未找到 roomStore');
    }

    final roomInfo = Map<String, dynamic>.from(roomStore['roomInfo'] as Map);
    final room = roomInfo['room'];
    if (room is! Map) {
      throw Exception('抖音直播页 roomInfo.room 缺失');
    }
    final roomId = room['id_str']?.toString() ?? '';
    final owner = room['owner'] as Map?;
    final anchor = roomInfo['anchor'] as Map?;
    final roomStatus = (asT<int?>(room['status']) ?? 0) == 2;

    if (roomStatus) {
      _resolvePaceStreamReferences(result, room, roomInfo);
    }

    final userStore = DouyinPaceParser.extractField(result, 'userStore');
    final odin = userStore is Map ? userStore['odin'] : null;
    final userUniqueId = (odin is Map ? odin['user_unique_id']?.toString() : null) ??
        generateRandomNumber(12).toString();

    final streamData = roomStatus
        ? (room['stream_url'] ?? roomInfo['web_stream_url'] ?? {})
        : {};

    final profile = roomStatus ? (owner ?? anchor) : (anchor ?? owner);
    _logDebug("网页 Pace 解析成功: webRid=$webRid, status=$roomStatus");
    return LiveRoomDetail(
      roomId: webRid,
      title: room['title']?.toString() ?? '',
      cover: roomStatus ? (room['cover']?['url_list']?[0]?.toString() ?? '') : '',
      userName: profile?['nickname']?.toString() ?? '',
      userAvatar: profile?['avatar_thumb']?['url_list']?[0]?.toString() ?? '',
      online: roomStatus
          ? asT<int?>(room['room_view_stats']?['display_value']) ?? 0
          : 0,
      status: roomStatus,
      url: 'https://live.douyin.com/$webRid',
      introduction: owner?['signature']?.toString() ?? '',
      notice: '',
      danmakuData: DouyinDanmakuArgs(
        webRid: webRid,
        roomId: roomId,
        userId: userUniqueId,
        cookie: dyCookie,
      ),
      data: streamData,
    );
  }

  /// 将 `stream_url` 与 `web_stream_url` 中的 `$1a` 文本引用还原为真实 JSON 字符串。
  static void _resolvePaceStreamReferences(
    String doc,
    Map room,
    Map roomInfo,
  ) {
    for (final root in [room['stream_url'], roomInfo['web_stream_url']]) {
      if (root is! Map) continue;
      final pullData = root['live_core_sdk_data']?['pull_data'];
      if (pullData is! Map) continue;
      final raw = pullData['stream_data'];
      if (raw is String && raw.startsWith(r'$')) {
        final resolved = DouyinPaceParser.resolveTextReference(doc, raw);
        if (resolved != null && resolved.isNotEmpty) {
          pullData['stream_data'] = resolved;
        }
      }
    }
  }

  /// 通过WebRid访问直播间API，从API中获取直播间信息
  /// - [webRid] 直播间RID
  /// - 返回直播间信息
  Future<LiveRoomDetail> _getRoomDetailByWebRidApi(String webRid) async {
    // 读取房间信息
    var data = await _getRoomDataByApi(webRid);

    var roomData = data["data"][0];
    var userData = data["user"];
    var roomId = roomData["id_str"].toString();

    // 读取用户唯一ID，用于弹幕连接
    // 似乎这个参数不是必须的，先随机生成一个
    //var userUniqueId = await _getUserUniqueId(webRid);
    var userUniqueId = generateRandomNumber(12).toString();

    var owner = roomData["owner"];

    var roomStatus = (asT<int?>(roomData["status"]) ?? 0) == 2;

    // 主要是为了获取cookie,用于弹幕websocket连接
    var headers = await getRequestHeaders();
    return LiveRoomDetail(
      roomId: webRid,
      title: roomData["title"].toString(),
      cover: roomStatus ? roomData["cover"]["url_list"][0].toString() : "",
      userName: roomStatus
          ? owner["nickname"].toString()
          : userData["nickname"].toString(),
      userAvatar: roomStatus
          ? owner["avatar_thumb"]["url_list"][0].toString()
          : userData["avatar_thumb"]["url_list"][0].toString(),
      online: roomStatus
          ? asT<int?>(roomData["room_view_stats"]["display_value"]) ?? 0
          : 0,
      status: roomStatus,
      url: "https://live.douyin.com/$webRid",
      introduction: owner?["signature"]?.toString() ?? "",
      notice: "",
      danmakuData: DouyinDanmakuArgs(
        webRid: webRid,
        roomId: roomId,
        userId: userUniqueId,
        cookie: headers["cookie"],
      ),
      data: roomStatus ? roomData["stream_url"] : {},
    );
  }

  /// 通过WebRid访问直播间网页，从网页HTML中获取直播间信息（旧版 RENDER_DATA 回退）
  // ignore: unused_element
  Future<LiveRoomDetail> _getRoomDetailByWebRidHtml(String webRid) async {
    var roomData = await _getRoomDataByHtml(webRid);
    var roomId = roomData["roomStore"]["roomInfo"]["room"]["id_str"].toString();
    var userUniqueId = roomData["userStore"]["odin"]["user_unique_id"]
        .toString();

    var room = roomData["roomStore"]["roomInfo"]["room"];
    var owner = room["owner"];
    var anchor = roomData["roomStore"]["roomInfo"]["anchor"];
    var roomStatus = (asT<int?>(room["status"]) ?? 0) == 2;

    // 主要是为了获取cookie,用于弹幕websocket连接
    var headers = await getRequestHeaders();

    return LiveRoomDetail(
      roomId: webRid,
      title: room["title"].toString(),
      cover: roomStatus ? room["cover"]["url_list"][0].toString() : "",
      userName: roomStatus
          ? owner["nickname"].toString()
          : anchor["nickname"].toString(),
      userAvatar: roomStatus
          ? owner["avatar_thumb"]["url_list"][0].toString()
          : anchor["avatar_thumb"]["url_list"][0].toString(),
      online: roomStatus
          ? asT<int?>(room["room_view_stats"]["display_value"]) ?? 0
          : 0,
      status: roomStatus,
      url: "https://live.douyin.com/$webRid",
      introduction: owner?["signature"]?.toString() ?? "",
      notice: "",
      danmakuData: DouyinDanmakuArgs(
        webRid: webRid,
        roomId: roomId,
        userId: userUniqueId,
        cookie: headers["cookie"],
      ),
      data: roomStatus ? room["stream_url"] : {},
    );
  }

  /// 读取用户的唯一ID
  /// - [webRid] 直播间RID
  // ignore: unused_element
  Future<String> _getUserUniqueId(String webRid) async {
    try {
      var webInfo = await _getRoomDataByHtml(webRid);
      return webInfo["userStore"]["odin"]["user_unique_id"].toString();
    } catch (e) {
      return generateRandomNumber(12).toString();
    }
  }

  /// 进入直播间前需要先获取cookie
  /// - [webRid] 直播间RID
  Future<String> _getWebCookie(String webRid) async {
    var headResp = await HttpClient.instance.head(
      "https://live.douyin.com/$webRid",
      header: headers,
    );
    var dyCookie = "";
    headResp.headers["set-cookie"]?.forEach((element) {
      var cookie = element.split(";")[0];
      if (cookie.contains("ttwid")) {
        dyCookie += "$cookie;";
      }
      if (cookie.contains("__ac_nonce")) {
        dyCookie += "$cookie;";
      }
      if (cookie.contains("msToken")) {
        dyCookie += "$cookie;";
      }
    });
    return dyCookie;
  }

  /// 通过webRid获取直播间Web信息
  /// - [webRid] 直播间RID
  Future<Map> _getRoomDataByHtml(String webRid) async {
    var dyCookie = await _getWebCookie(webRid);
    var result = await HttpClient.instance.getText(
      "https://live.douyin.com/$webRid",
      queryParameters: {},
      header: {
        "Authority": kDefaultAuthority,
        "Referer": kDefaultReferer,
        "Cookie": dyCookie,
        "User-Agent": kDefaultUserAgent,
      },
    );

    var renderData =
        RegExp(
          r'\{\\"state\\":\{\\"appStore.*?\]\\n',
        ).firstMatch(result)?.group(0) ??
        "";
    if (renderData.isEmpty) {
      _logDebug(
        "RENDER_DATA 匹配失败，页面长度: ${result.length}，片段: ${result.substring(0, min(result.length, 200))}",
      );
      throw Exception("抖音直播页解析失败，可能触发验证码或页面结构已变更");
    }
    var str = renderData
        .trim()
        .replaceAll('\\"', '"')
        .replaceAll(r"\\", r"\")
        .replaceAll(']\\n', "");
    var renderDataJson = json.decode(str);
    return renderDataJson["state"];
  }

  /// 通过webRid获取直播间Web信息
  /// - [webRid] 直播间RID
  /// - [isRetry] 是否为刷新 Cookie 后的重试
  Future<Map> _getRoomDataByApi(String webRid, {bool isRetry = false}) async {
    String serverUrl = "https://live.douyin.com/webcast/room/web/enter/";

    // 提前获取 headers
    var requestHeader = await getRequestHeaders();

    // 使用动态 Referer（包含房间号，参考 DouyinLiveRecorder）
    requestHeader["Referer"] = "https://live.douyin.com/$webRid";

    var uri = Uri.parse(serverUrl).replace(
      scheme: "https",
      port: 443,
      queryParameters: {
        "aid": '6383',
        "app_name": "douyin_web",
        "live_id": '1',
        "device_platform": "web",
        "language": "zh-CN",
        "browser_language": "zh-CN",
        "browser_platform": "Win32",
        "browser_name": "Chrome",
        "browser_version": "125.0.0.0",
        "web_rid": webRid,
        "msToken": "",
      },
    );
    var requestUrl = DouyinSign.getAbogusUrl(uri.toString(), kDefaultUserAgent);

    var result = await HttpClient.instance.getJson(
      requestUrl,
      header: requestHeader,
    );

    if (result is! Map) {
      throw Exception("抖音接口返回格式异常");
    }

    var data = result["data"];
    var roomList = data is Map ? data["data"] : null;
    if (roomList is! List || roomList.isEmpty) {
      // 接口未返回房间数据，大概率是签名失效或触发风控，记录响应片段便于诊断
      var snippet = json.encode(result);
      _logDebug(
        "enter 接口返回异常: ${snippet.substring(0, min(snippet.length, 300))}",
      );
      // 使用动态 Cookie 时，强制刷新后重试一次；用户自带 Cookie 时重试无意义
      if (!isRetry && cookie.isEmpty) {
        _logDebug("强制刷新 Cookie 后重试 enter 接口");
        await _getDynamicCookie(forceRefresh: true);
        return _getRoomDataByApi(webRid, isRetry: true);
      }
      throw Exception("抖音接口未返回直播间数据，可能触发风控验证");
    }

    return data;
  }

  /// 通过roomId获取直播间信息
  /// - [roomId] 直播间ID
  Future<Map> _getRoomDataByRoomId(String roomId) async {
    var result = await HttpClient.instance.getJson(
      'https://webcast.amemv.com/webcast/room/reflow/info/',
      queryParameters: {
        "type_id": 0,
        "live_id": 1,
        "room_id": roomId,
        "sec_user_id": "",
        "version_code": "99.99.99",
        "app_id": 6383,
      },
      header: await getRequestHeaders(),
    );
    return result;
  }

  /// 直链回退画质显式映射表（替代旧的 length - level 下标反推）
  static const List<({String id, String key, String name})> _directLevels = [
    (id: 'origin', key: 'ORIGIN', name: '原画'),
    (id: 'uhd', key: 'FULL_HD1', name: '蓝光'),
    (id: 'hd', key: 'HD1', name: '超清'),
    (id: 'sd', key: 'SD2', name: '高清'),
    (id: 'ld', key: 'SD1', name: '标清'),
  ];

  static int _codecRank(String? name) {
    final lower = name?.toLowerCase() ?? '';
    if (lower == 'h264' || lower == 'avc' || lower == 'avc1') return 0;
    if (lower == 'hevc' || lower == 'h265' || lower == 'hvc1' || lower == 'hev1') {
      return 1;
    }
    return 2;
  }

  static int _lineCodecRank(Map? line) {
    if (line == null) return 2;
    dynamic params = line['sdk_params'];
    if (params is String && params.trim().startsWith('{')) {
      try {
        params = json.decode(params);
      } catch (_) {}
    }
    for (final scope in [if (params is Map) params, line]) {
      for (final key in const ['VCodec', 'v_codec', 'video_codec']) {
        final raw = scope[key]?.toString();
        if (raw != null && raw.isNotEmpty) {
          final rank = _codecRank(raw);
          if (rank < 2) return rank;
        }
      }
    }
    return 2;
  }

  static bool _isQualityDisabled(Map entry) {
    final disable = entry['disable'];
    if (disable == true) return true;
    if (disable is num && disable != 0) return true;
    if (disable is String && disable.isNotEmpty && disable != '0' && disable != 'false') {
      return true;
    }
    return false;
  }

  /// 从 `stream_url` 数据解析画质列表与线路（同时提取 main 与 backup，按 FLV + AVC 优先排序）。
  static List<LivePlayQuality> extractPlayQualities(dynamic streamUrl) {
    final qualities = <LivePlayQuality>[];
    if (streamUrl is! Map) return qualities;

    try {
      final liveCoreData = streamUrl['live_core_sdk_data'];
      final pullData = liveCoreData is Map ? liveCoreData['pull_data'] : null;
      final options = pullData is Map ? pullData['options'] : null;
      final qualityList = options is Map ? options['qualities'] as List? : null;
      final streamDataStr =
          pullData is Map ? (pullData['stream_data']?.toString() ?? '') : '';

      if (streamDataStr.trimLeft().startsWith('{') && qualityList != null) {
        final qualityData = json.decode(streamDataStr)['data'];
        if (qualityData is Map) {
          final sortedEntries = qualityList.whereType<Map>().toList()
            ..sort((a, b) {
              final la = int.tryParse(a['level']?.toString() ?? '') ?? 0;
              final lb = int.tryParse(b['level']?.toString() ?? '') ?? 0;
              return lb.compareTo(la);
            });
          final seenKeys = <String>{};
          for (final quality in sortedEntries) {
            if (_isQualityDisabled(quality)) continue;
            final sdkKey = quality['sdk_key']?.toString() ?? '';
            if (sdkKey.isEmpty || !seenKeys.add(sdkKey)) continue;
            final group = qualityData[sdkKey];
            if (group is! Map) continue;

            final candidates = <({bool hls, int codec, String url})>[];
            for (final slot in const ['main', 'backup']) {
              final line = group[slot];
              if (line is! Map) continue;
              final codec = _lineCodecRank(line);
              for (final field in const ['flv', 'hls', 'm3u8', 'hls_url', 'm3u8_url']) {
                final addr = line[field]?.toString() ?? '';
                if (addr.isNotEmpty) {
                  candidates.add((
                    hls: field != 'flv',
                    codec: codec,
                    url: addr,
                  ));
                }
              }
            }
            candidates.sort((a, b) {
              if (a.hls != b.hls) return a.hls ? 1 : -1;
              return a.codec.compareTo(b.codec);
            });

            final urls = <String>[];
            final seenUrls = <String>{};
            for (final c in candidates) {
              final dedupKey = c.url
                  .replaceFirst(RegExp(r'^https?://'), '');
              if (seenUrls.add(dedupKey)) {
                urls.add(c.url);
              }
            }
            if (urls.isNotEmpty) {
              final name = quality['name']?.toString() ?? sdkKey;
              final level = int.tryParse(quality['level']?.toString() ?? '') ?? 0;
              qualities.add(
                LivePlayQuality(
                  quality: name,
                  sort: level,
                  data: urls,
                ),
              );
            }
          }
        }
      }

      // 回退：直链映射表（ORIGIN / FULL_HD1 / HD1 / SD2 / SD1）
      if (qualities.isEmpty) {
        final flvMap = streamUrl['flv_pull_url'] as Map?;
        final hlsMap = streamUrl['hls_pull_url_map'] as Map?;
        for (var i = 0; i < _directLevels.length; i++) {
          final levelDef = _directLevels[i];
          Map? meta;
          if (qualityList != null) {
            for (final item in qualityList) {
              if (item is Map && item['sdk_key']?.toString() == levelDef.id) {
                meta = item;
                break;
              }
            }
            if (meta != null && _isQualityDisabled(meta)) continue;
          }
          final urls = <String>[];
          final flvUrl = flvMap?[levelDef.key]?.toString() ?? '';
          if (flvUrl.isNotEmpty) urls.add(flvUrl);
          final hlsUrl = hlsMap?[levelDef.key]?.toString() ?? '';
          if (hlsUrl.isNotEmpty) urls.add(hlsUrl);
          if (urls.isNotEmpty) {
            final label = meta?['name']?.toString();
            qualities.add(
              LivePlayQuality(
                quality: (label != null && label.isNotEmpty) ? label : levelDef.name,
                sort: _directLevels.length - i,
                data: urls,
              ),
            );
          }
        }
      }
    } catch (e, stackTrace) {
      CoreLog.error(e);
      CoreLog.error(stackTrace);
    }

    qualities.sort((a, b) => b.sort.compareTo(a.sort));
    return qualities;
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final qualities = extractPlayQualities(detail.data);
    _logDebug("获取到的画质列表: ${qualities.map((q) => q.quality).toList()}");
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    // 返回列表的副本，防止外部 clear() 影响原始数据（不传额外 headers，避免 media_kit 异步 FFI hook 开销）
    return LivePlayUrl(urls: List<String>.from(quality.data));
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    String serverUrl = "https://www.douyin.com/aweme/v1/web/live/search/";
    var uri = Uri.parse(serverUrl).replace(
      scheme: "https",
      port: 443,
      queryParameters: {
        "device_platform": "webapp",
        "aid": "6383",
        "channel": "channel_pc_web",
        "search_channel": "aweme_live",
        "keyword": keyword,
        "search_source": "switch_tab",
        "query_correct_type": "1",
        "is_filter_search": "0",
        "from_group_id": "",
        "offset": ((page - 1) * 10).toString(),
        "count": "10",
        "pc_client_type": "1",
        "version_code": "170400",
        "version_name": "17.4.0",
        "cookie_enabled": "true",
        "screen_width": "1980",
        "screen_height": "1080",
        "browser_language": "zh-CN",
        "browser_platform": "Win32",
        "browser_name": "Edge",
        "browser_version": "125.0.0.0",
        "browser_online": "true",
        "engine_name": "Blink",
        "engine_version": "125.0.0.0",
        "os_name": "Windows",
        "os_version": "10",
        "cpu_core_num": "12",
        "device_memory": "8",
        "platform": "PC",
        "downlink": "10",
        "effective_type": "4g",
        "round_trip_time": "100",
        "webid": "7382872326016435738",
      },
    );
    //var requlestUrl = await getAbogusUrl(uri.toString());
    var requlestUrl = uri.toString();
    var headResp = await HttpClient.instance.head(
      'https://live.douyin.com',
      header: headers,
    );
    var dyCookie = "";
    headResp.headers["set-cookie"]?.forEach((element) {
      var cookie = element.split(";")[0];
      if (cookie.contains("ttwid")) {
        dyCookie += "$cookie;";
      }
      if (cookie.contains("__ac_nonce")) {
        dyCookie += "$cookie;";
      }
    });

    var result = await HttpClient.instance.getJson(
      requlestUrl,
      queryParameters: {},
      header: {
        "Authority": 'www.douyin.com',
        'accept': 'application/json, text/plain, */*',
        'accept-language': 'zh-CN,zh;q=0.9,en;q=0.8',
        'cookie': dyCookie,
        'priority': 'u=1, i',
        'referer':
            'https://www.douyin.com/search/${Uri.encodeComponent(keyword)}?type=live',
        'sec-ch-ua':
            '"Microsoft Edge";v="125", "Chromium";v="125", "Not.A/Brand";v="24"',
        'sec-ch-ua-mobile': '?0',
        'sec-ch-ua-platform': '"Windows"',
        'sec-fetch-dest': 'empty',
        'sec-fetch-mode': 'cors',
        'sec-fetch-site': 'same-origin',
        'user-agent': kDefaultUserAgent,
      },
    );
    if (result == "" || result == 'blocked') {
      throw Exception("抖音直播搜索被限制，请稍后再试");
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"] ?? []) {
      var itemData = json.decode(item["lives"]["rawdata"].toString());
      var roomItem = LiveRoomItem(
        roomId: itemData["owner"]["web_rid"].toString(),
        title: itemData["title"].toString(),
        cover: itemData["cover"]["url_list"][0].toString(),
        userName: itemData["owner"]["nickname"].toString(),
        online: int.tryParse(itemData["stats"]["total_user"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    return LiveSearchRoomResult(hasMore: items.length >= 10, items: items);
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    throw Exception("抖音暂不支持搜索主播，请直接搜索直播间");
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var result = await getRoomDetail(roomId: roomId);
    return result.status;
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    return Future.value(<LiveSuperChatMessage>[]);
  }

  //生成指定长度的16进制随机字符串
  String generateRandomString(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(16));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item.toRadixString(16));
    }
    return stringBuffer.toString();
  }

  // 生成随机的数字
  int generateRandomNumber(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(10));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item);
    }
    return int.tryParse(stringBuffer.toString()) ??
        Random().nextInt(1000000000);
  }
}
