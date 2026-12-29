import 'dart:convert';
import 'dart:math';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/core_error.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:crypto/crypto.dart';
import 'package:simple_live_core/src/model/tars/get_cdn_token_ex_req.dart';
import 'package:simple_live_core/src/model/tars/get_cdn_token_ex_resp.dart';
import 'package:simple_live_core/src/model/tars/huya_user_id.dart';
import 'package:tars_dart/tars/net/base_tars_http.dart';

class HuyaSite implements LiveSite {
  static const baseUrl = "https://m.huya.com/";
  static const webBaseUrl = "https://www.huya.com/";
  static const String kWebUserAgent =
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
      "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
  final String kUserAgent =
      "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0";

  static const String HYSDK_UA =
      "HYSDK(Windows, 30000002)_APP(pc_exe&7060000&official)_SDK(trans&2.32.3.5646)";

  static Map<String, String> requestHeaders = {
    'Origin': baseUrl,
    'Referer': baseUrl,
    'User-Agent': HYSDK_UA,
  };

  final BaseTarsHttp tupClient = BaseTarsHttp(
    "http://wup.huya.com",
    "liveui",
    headers: requestHeaders,
  );

  String? playUserAgent;
  @override
  String id = "huya";

  @override
  String name = "虎牙直播";

  @override
  LiveDanmaku getDanmaku() => HuyaDanmaku();

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [
      LiveCategory(id: "1", name: "网游", children: []),
      LiveCategory(id: "2", name: "单机", children: []),
      LiveCategory(id: "8", name: "娱乐", children: []),
      LiveCategory(id: "3", name: "手游", children: []),
    ];

    for (var item in categories) {
      var items = await getSubCategores(item.id);
      item.children.addAll(items);
    }
    return categories;
  }

  Future<List<LiveSubCategory>> getSubCategores(String id) async {
    var result = await HttpClient.instance.getJson(
      "https://live.cdn.huya.com/liveconfig/game/bussLive",
      queryParameters: {"bussType": id},
    );

    List<LiveSubCategory> subs = [];
    for (var item in result["data"]) {
      var gid = "";

      if (item["gid"] is Map) {
        gid = item["gid"]["value"].toString().split(",").first;
      } else if (item["gid"] is double) {
        gid = item["gid"].toInt().toString();
      } else if (item["gid"] is int) {
        gid = item["gid"].toString();
      } else {
        gid = item["gid"].toString();
      }

      var subCategory = LiveSubCategory(
        id: gid,
        name: item["gameFullName"].toString(),
        parentId: id,
        pic: "https://huyaimg.msstatic.com/cdnimage/game/$gid-MS.jpg",
      );
      subs.add(subCategory);
    }

    return subs;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var resultText = await HttpClient.instance.getJson(
      "https://www.huya.com/cache.php",
      queryParameters: {
        "m": "LiveList",
        "do": "getLiveListByPage",
        "tagAll": 0,
        "gameId": category.id,
        "page": page,
      },
    );
    var result = json.decode(resultText);
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["datas"]) {
      var cover = item["screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }
      var title = item["introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["profileRoom"].toString(),
        title: title,
        cover: cover,
        userName: item["nick"].toString(),
        online: int.tryParse(item["totalCount"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["page"] < result["data"]["totalPage"];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) {
    List<LivePlayQuality> qualities = <LivePlayQuality>[];
    var urlData = detail.data as HuyaUrlDataModel;
    if (urlData.bitRates.isEmpty) {
      urlData.bitRates = [
        HuyaBitRateModel(name: "原画", bitRate: 0),
        HuyaBitRateModel(name: "高清", bitRate: 2000),
      ];
    }
    // if (urlData.lines.isEmpty) {
    //   urlData.lines = [
    //     HuyaLineModel(line: "tx.flv.huya.com", lineType: HuyaLineType.flv,),
    //     HuyaLineModel(line: "bd.flv.huya.com", lineType: HuyaLineType.flv),
    //     HuyaLineModel(line: "al.flv.huya.com", lineType: HuyaLineType.flv),
    //     HuyaLineModel(line: "hw.flv.huya.com", lineType: HuyaLineType.flv),
    //   ];
    // }
    //var url = getRealUrl(urlData.url);

    for (var item in urlData.bitRates) {
      // var urls = <String>[];
      // for (var line in urlData.lines) {
      //   var src = line.line;
      //   src += "/${line.streamName}";
      //   if (line.lineType == HuyaLineType.flv) {
      //     //src = src.replaceAll(".m3u8", ".flv");
      //     src += ".flv";
      //   }
      //   if (line.lineType == HuyaLineType.hls) {
      //     src += ".m3u8";
      //   }
      //   var parms = processAnticode(
      //     line.lineType == HuyaLineType.flv
      //         ? line.flvAntiCode
      //         : line.hlsAntiCode,
      //     urlData.uid,
      //     line.streamName,
      //   );
      //   src += "?$parms";
      //   if (item.bitRate > 0) {
      //     src += "&ratio=${item.bitRate}";
      //   }
      //   urls.add(src);
      // }

      qualities.add(
        LivePlayQuality(
          data: {"urls": urlData.lines, "bitRate": item.bitRate},
          quality: item.name,
        ),
      );
    }

    return Future.value(qualities);
  }

  // 每次访问播放虎牙都需要获取一次，不太合理，倾向于在客户端获取保存替换
  Future<String> getHuYaUA() async {
    if (playUserAgent != null) {
      return playUserAgent!;
    }
    try {
      var result = await HttpClient.instance.getJson(
        "https://github.iill.moe/xiaoyaocz/dart_simple_live/master/assets/play_config.json",
        queryParameters: {"ts": DateTime.now().millisecondsSinceEpoch},
      );
      playUserAgent = json.decode(result)['huya']['user_agent'];
    } catch (e) {
      CoreLog.error(e);
    }
    return playUserAgent ?? HYSDK_UA;
  }

  /// 按 CDN 类型排序：HS (0) -> TX (1) -> 其他 (2) -> AL (3)
  static int cdnPriority(String cdnType) {
    switch (cdnType.toUpperCase()) {
      case 'HS':
        return 0;
      case 'TX':
        return 1;
      case 'AL':
        return 3;
      default:
        return 2;
    }
  }

  /// 从文本指定位置提取一个平衡的 JSON 对象（跳过字符串字面量内的括号与转义）。
  static Map<String, dynamic>? extractJsonObject(String source, int startIndex) {
    var i = startIndex;
    while (i < source.length) {
      final c = source.codeUnitAt(i);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        i++;
      } else {
        break;
      }
    }
    if (i >= source.length || source.codeUnitAt(i) != 0x7B /* { */) {
      return null;
    }
    var depth = 0;
    var inString = false;
    var escaped = false;
    final start = i;
    while (i < source.length) {
      final c = source.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == 0x5C /* \ */) {
          escaped = true;
        } else if (c == 0x22 /* " */) {
          inString = false;
        }
      } else {
        if (c == 0x22 /* " */) {
          inString = true;
        } else if (c == 0x7B /* { */) {
          depth++;
        } else if (c == 0x7D /* } */) {
          depth--;
          if (depth == 0) {
            try {
              final decoded = json.decode(source.substring(start, i + 1));
              if (decoded is Map<String, dynamic>) return decoded;
              if (decoded is Map) return Map<String, dynamic>.from(decoded);
            } catch (_) {}
            return null;
          }
        }
      }
      i++;
    }
    return null;
  }

  /// 从虎牙 PC 网页 HTML 中提取 `var <marker> = {...}` 对应的 JSON 对象。
  static Map<String, dynamic>? extractJsVarObject(String doc, String marker) {
    final idx = doc.indexOf(marker);
    if (idx < 0) return null;
    var pos = idx + marker.length;
    while (pos < doc.length) {
      final c = doc.codeUnitAt(pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        pos++;
      } else {
        break;
      }
    }
    if (pos >= doc.length || doc.codeUnitAt(pos) != 0x3D /* = */) {
      return null;
    }
    return extractJsonObject(doc, pos + 1);
  }

  /// 从虎牙 PC 网页 HTML 中提取 `var hyPlayerConfig = { ... stream: {...} }` 中的 stream 对象。
  static Map<String, dynamic>? extractPlayerStreamObject(String doc) {
    final cfgIdx = doc.indexOf('var hyPlayerConfig');
    if (cfgIdx < 0) return null;
    final streamIdx = doc.indexOf('stream:', cfgIdx);
    if (streamIdx < 0) return null;
    return extractJsonObject(doc, streamIdx + 'stream:'.length);
  }

  /// 从 `vMultiStreamInfo` 提取清晰度：先过滤 `iCodecType != 0` 和 HDR，再按码率去重。
  static List<HuyaBitRateModel> extractBitRatesFromWeb(Map stream) {
    final raw = stream['vMultiStreamInfo'];
    if (raw is! List) return [];
    final result = <HuyaBitRateModel>[];
    final seen = <int>{};
    for (final entry in raw.take(32)) {
      if (entry is! Map) continue;
      final codecType = int.tryParse(entry['iCodecType']?.toString() ?? '');
      if (codecType != 0) continue;
      final name = entry['sDisplayName']?.toString().trim() ?? '';
      if (name.isEmpty || name.toUpperCase().contains('HDR')) continue;
      final bitRate = int.tryParse(entry['iBitRate']?.toString() ?? '');
      if (bitRate == null || bitRate < 0 || bitRate > 0x7FFFFFFF) continue;
      if (seen.add(bitRate)) {
        result.add(HuyaBitRateModel(bitRate: bitRate, name: name));
      }
    }
    return result;
  }

  /// 从 `gameStreamInfoList` 提取有效 FLV 线路并按 HS -> TX -> 其他 -> AL 排序。
  static List<HuyaLineModel> extractLinesFromWeb(Map stream) {
    final dataList = stream['data'];
    if (dataList is! List || dataList.isEmpty || dataList.first is! Map) {
      return [];
    }
    final rawLines = dataList.first['gameStreamInfoList'];
    if (rawLines is! List) return [];
    final lines = <HuyaLineModel>[];
    for (final item in rawLines.take(16)) {
      if (item is! Map) continue;
      final flvUrl = item['sFlvUrl']?.toString() ?? '';
      final flvSuffix = item['sFlvUrlSuffix']?.toString() ?? 'flv';
      if (flvUrl.isEmpty || flvSuffix != 'flv') continue;
      final flvAntiCode = item['sFlvAntiCode']?.toString() ?? '';
      final streamName = item['sStreamName']?.toString() ?? '';
      if (flvAntiCode.isEmpty || streamName.isEmpty) continue;
      final channelId = int.tryParse(item['lChannelId']?.toString() ?? '') ?? 0;
      lines.add(
        HuyaLineModel(
          line: flvUrl,
          hlsLine: item['sHlsUrl']?.toString() ?? '',
          hlsAntiCode: item['sHlsAntiCode']?.toString() ?? '',
          flvAntiCode: flvAntiCode,
          lineType: HuyaLineType.flv,
          streamName: streamName,
          cdnType: item['sCdnType']?.toString() ?? '',
          presenterUid: channelId,
        ),
      );
    }
    return lines;
  }

  /// 虎牙 PC Web FLV AntiCode 模板展开（对齐 `simple_live_app/crates/simple_live_sites/src/huya/template.rs`）。
  /// 保留页面返回的 `wsTime`/`ctype`/`fs`/`fm`，仅用 `channelId` 展开 `u`/`seqid`/`wsSecret`/`codec=264`。
  /// 若传入的是移动端模板（`t=103`），回退至 [processAnticode]。
  String expandWebAntiCode(
    String antiCode,
    String streamName,
    int channelId, {
    int? nowMillis,
  }) {
    final cleaned = antiCode.replaceAll('&amp;', '&');
    final fields = Uri.splitQueryString(cleaned);
    final fmRaw = fields['fm'];
    if (fmRaw == null || fmRaw.isEmpty || fields.containsKey('seqid')) {
      return cleaned;
    }
    final tParam = fields['t'];
    if (tParam == '103') {
      final fallbackUid =
          channelId > 0 ? channelId.toString() : getUid(t: 13, e: 10);
      return processAnticode(cleaned, fallbackUid, streamName);
    }
    if (tParam != null && tParam.isNotEmpty && tParam != '0') {
      return cleaned;
    }
    final ctype = fields['ctype'] ?? '';
    final wsTime = fields['wsTime'] ?? '';
    final fs = fields['fs'] ?? '';
    if (ctype.isEmpty || wsTime.isEmpty || fs.isEmpty || channelId <= 0) {
      return cleaned;
    }
    final fm = fmRaw.replaceAll(' ', '+');
    String decoded;
    try {
      decoded = utf8.decode(base64.decode(fm));
    } catch (_) {
      return cleaned;
    }
    final prefix = decoded.endsWith(r'_$0_$1_$2_$3')
        ? decoded.substring(0, decoded.length - r'_$0_$1_$2_$3'.length)
        : decoded.split('_').first;
    if (prefix.isEmpty) return cleaned;

    final millis = nowMillis ?? DateTime.now().millisecondsSinceEpoch;
    final seqId = millis + channelId;
    final rotated = rotl64(channelId);
    final tag = md5.convert(utf8.encode('$seqId|$ctype|0')).toString();
    final wsSecret = md5
        .convert(
          utf8.encode('${prefix}_${rotated}_${streamName}_${tag}_$wsTime'),
        )
        .toString();

    return Uri(
      queryParameters: {
        'wsSecret': wsSecret,
        'wsTime': wsTime,
        'seqid': seqId.toString(),
        'ctype': ctype,
        'ver': '1',
        'fs': fs,
        'fm': fm,
        't': '0',
        'u': rotated.toString(),
        'codec': '264',
      },
    ).query;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    var ls = <String>[];
    final urlData = detail.data as HuyaUrlDataModel;
    var hasMobileLine = false;
    for (var element in quality.data["urls"]) {
      var line = element as HuyaLineModel;
      if (Uri.splitQueryString(line.flvAntiCode.replaceAll('&amp;', '&'))['t'] ==
          '103') {
        hasMobileLine = true;
      }
      var url = await getPlayUrl(line, quality.data["bitRate"], urlData.uid);
      ls.add(url);
    }
    final headers = hasMobileLine
        ? {"user-agent": kUserAgent}
        : {"user-agent": kWebUserAgent};
    return LivePlayUrl(
      urls: ls,
      headers: headers,
    );
  }

  Future<String> getPlayUrl(HuyaLineModel line, int bitRate, String uid) async {
    // 固定使用 FLV：
    // - FLV 长连接配合播放器 stream-lavf-o reconnect 参数可自动续流；
    // - HLS 列表刷新有累积次数配额（约 20 次后 403），无法自动恢复。
    final cleaned = line.flvAntiCode.replaceAll('&amp;', '&');
    final fields = Uri.splitQueryString(cleaned);
    final isMobileTemplate = fields['t'] == '103';

    final String antiCode;
    if (isMobileTemplate) {
      antiCode = processAnticode(cleaned, uid, line.streamName);
    } else if (line.presenterUid > 0) {
      antiCode = expandWebAntiCode(cleaned, line.streamName, line.presenterUid);
    } else {
      antiCode = processAnticode(cleaned, uid, line.streamName);
    }

    final base = line.line.endsWith('/')
        ? line.line.substring(0, line.line.length - 1)
        : line.line;
    var url = '$base/${line.streamName}.flv?$antiCode';
    if (!url.contains('codec=')) {
      url += '&codec=264';
    }
    // PC Web 模板下实测多码率/高码率房间追加 ratio 均返回 HTTP 200（可确保切换清晰度生效）；
    // 移动端 t=103 回退模板保留不追加 ratio，避免部分 4K 赛事房间 403。
    if (!isMobileTemplate && bitRate > 0) {
      url += '&ratio=$bitRate';
    }
    return url;
  }

  // 构造 anticode, python转写
  /// [stream] streamname [presenterUid] 用户id [antiCode] 页面anti
  ///
  /// return ture anticode
  String buildAntiCode(String stream, int presenterUid, String antiCode) {
    var mapAnti = Uri(query: antiCode).queryParametersAll;
    if (!mapAnti.containsKey("fm")) {
      return antiCode;
    }

    var ctype = mapAnti["ctype"]?.first ?? "huya_pc_exe";
    var platformId = int.tryParse(mapAnti["t"]?.first ?? "0");

    bool isWap = platformId == 103;
    var clacStartTime = DateTime.now().millisecondsSinceEpoch;

    CoreLog.i(
      "using $presenterUid | ctype-{$ctype} | platformId - {$platformId} | isWap - {$isWap} | $clacStartTime",
    );

    var seqId = presenterUid + clacStartTime;
    final secretHash = md5
        .convert(utf8.encode('$seqId|$ctype|$platformId'))
        .toString();

    final convertUid = rotl64(presenterUid);
    final calcUid = isWap ? presenterUid : convertUid;
    final fm = Uri.decodeComponent(mapAnti['fm']!.first);
    final secretPrefix = utf8.decode(base64.decode(fm)).split('_').first;
    var wsTime = mapAnti['wsTime']!.first;
    final secretStr =
        '${secretPrefix}_${calcUid}_${stream}_${secretHash}_$wsTime';

    final wsSecret = md5.convert(utf8.encode(secretStr)).toString();

    final rnd = Random();
    final ct = ((int.parse(wsTime, radix: 16) + rnd.nextDouble()) * 1000)
        .toInt();
    final uuid = (((ct % 1e10) + rnd.nextDouble()) * 1e3 % 0xffffffff)
        .toInt()
        .toString();
    final Map<String, dynamic> antiCodeRes = {
      'wsSecret': wsSecret,
      'wsTime': wsTime,
      'seqid': seqId,
      'ctype': ctype,
      'ver': '1',
      'fs': mapAnti['fs']!.first,
      'fm': Uri.encodeComponent(mapAnti['fm']!.first),
      't': platformId,
    };
    if (isWap) {
      antiCodeRes.addAll({'uid': presenterUid, 'uuid': uuid});
    } else {
      antiCodeRes['u'] = convertUid;
    }

    return antiCodeRes.entries.map((e) => '${e.key}=${e.value}').join('&');
  }

  /// return sFlvToken
  Future<String> getCndTokenInfoEx(String stream) async {
    var func = "getCdnTokenInfoEx";
    var tid = HuyaUserId();
    tid.sHuYaUA = "pc_exe&7060000&official";
    var tReq = GetCdnTokenExReq();
    tReq.tId = tid;
    tReq.sStreamName = stream;
    var resp = await tupClient.tupRequest(func, tReq, GetCdnTokenExResp());
    return resp.sFlvToken;
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var resultText = await HttpClient.instance.getJson(
      "https://www.huya.com/cache.php",
      queryParameters: {
        "m": "LiveList",
        "do": "getLiveListByPage",
        "tagAll": 0,
        "page": page,
      },
    );
    var result = json.decode(resultText);
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["datas"]) {
      var cover = item["screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }
      var title = item["introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["profileRoom"].toString(),
        title: title,
        cover: cover,
        userName: item["nick"].toString(),
        online: int.tryParse(item["totalCount"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["page"] < result["data"]["totalPage"];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    try {
      return await _getRoomDetailFromWeb(roomId);
    } catch (e) {
      CoreLog.error(e);
    }
    return await _getRoomDetailFromMobile(roomId);
  }

  /// 优先从 PC 网页 `https://www.huya.com/{roomId}` 解析房间与流信息。
  Future<LiveRoomDetail> _getRoomDetailFromWeb(String roomId) async {
    final doc = await HttpClient.instance.getText(
      '$webBaseUrl$roomId',
      queryParameters: {},
      header: {
        'user-agent': kWebUserAgent,
        'referer': webBaseUrl,
      },
    );
    final roomData = extractJsVarObject(doc, 'var TT_ROOM_DATA');
    final profileInfo = extractJsVarObject(doc, 'var TT_PROFILE_INFO');
    if (roomData == null || profileInfo == null) {
      throw CoreError('虎牙 PC 页面缺少房间数据');
    }

    final isReplay =
        roomData['isReplay'] == true || roomData['isReplay'] == 1;
    final isOn = roomData['isOn'] == true || roomData['isOn'] == 1;
    final isLive = isOn && !isReplay;

    final realRoomId = roomData['profileRoom']?.toString() ?? roomId;
    var title = roomData['introduction']?.toString() ?? '';
    if (title.isEmpty) {
      title = '直播间 $realRoomId';
    }

    final huyaLines = <HuyaLineModel>[];
    final huyaBitRates = <HuyaBitRateModel>[];
    var topSid = 0;
    var subSid = 0;

    if (isLive) {
      final stream = extractPlayerStreamObject(doc);
      if (stream == null) {
        throw CoreError('虎牙 PC 页面缺少播放流配置');
      }
      huyaLines.addAll(extractLinesFromWeb(stream));
      huyaBitRates.addAll(extractBitRatesFromWeb(stream));
      final dataList = stream['data'];
      if (dataList is List && dataList.isNotEmpty && dataList.first is Map) {
        final rawLines = dataList.first['gameStreamInfoList'];
        if (rawLines is List) {
          for (final line in rawLines.take(16)) {
            if (line is! Map) continue;
            final ch = int.tryParse(line['lChannelId']?.toString() ?? '') ?? 0;
            final sub =
                int.tryParse(line['lSubChannelId']?.toString() ?? '') ?? 0;
            if (ch > 0 && sub > 0) {
              topSid = ch;
              subSid = sub;
              break;
            }
          }
        }
      }
      if (huyaLines.isEmpty) {
        throw CoreError('虎牙 PC 页面未找到有效 FLV 线路');
      }
    }

    final ayyuid = int.tryParse(profileInfo['yyid']?.toString() ?? '') ?? 0;
    return LiveRoomDetail(
      cover: roomData['screenshot']?.toString() ?? '',
      online: int.tryParse(roomData['totalCount']?.toString() ?? '') ?? 0,
      roomId: realRoomId,
      title: title,
      userName: profileInfo['nick']?.toString() ?? '',
      userAvatar: profileInfo['avatar']?.toString() ?? '',
      introduction: roomData['introduction']?.toString() ?? '',
      notice: '',
      status: isLive,
      data: HuyaUrlDataModel(
        url: '',
        lines: huyaLines,
        bitRates: huyaBitRates,
        uid: getUid(t: 13, e: 10),
      ),
      danmakuData: HuyaDanmakuArgs(
        ayyuid: ayyuid,
        topSid: topSid,
        subSid: subSid,
      ),
      url: 'https://www.huya.com/$roomId',
    );
  }

  Future<LiveRoomDetail> _getRoomDetailFromMobile(String roomId) async {
    var roomInfo = await _getRoomInfo(roomId);
    var tLiveInfo = roomInfo["roomInfo"]["tLiveInfo"];
    var tProfileInfo = roomInfo["roomInfo"]["tProfileInfo"];

    var title = tLiveInfo["sIntroduction"]?.toString() ?? "";
    if (title.isEmpty) {
      title = tLiveInfo["sRoomName"]?.toString() ?? "";
    }
    var huyaLines = <HuyaLineModel>[];
    var huyaBiterates = <HuyaBitRateModel>[];
    //读取可用线路
    var lines = tLiveInfo["tLiveStreamInfo"]["vStreamInfo"]["value"];
    for (var item in lines) {
      if ((item["sFlvUrl"]?.toString() ?? "").isNotEmpty) {
        huyaLines.add(
          HuyaLineModel(
            line: item["sFlvUrl"].toString(),
            // 保存房间原始 HLS 域名（如 hs.hls.huya.com），
            // 不能从 FLV 域名（hs-game.flv.huya.com）替换推导，会导致 403/空响应
            hlsLine: item["sHlsUrl"]?.toString() ?? "",
            hlsAntiCode: item["sHlsAntiCode"].toString(),
            flvAntiCode: item["sFlvAntiCode"].toString(),
            lineType: HuyaLineType.flv,
            streamName: item["sStreamName"].toString(),
            cdnType: item["sCdnType"].toString(),
            presenterUid: roomInfo["topSid"] ?? 0,
          ),
        );
      }
    }
    //清晰度
    var biterates = tLiveInfo["tLiveStreamInfo"]["vBitRateInfo"]["value"];
    final seenRates = <int>{};
    for (var item in biterates) {
      var name = item["sDisplayName"].toString();
      if (name.toUpperCase().contains("HDR")) {
        continue;
      }
      final bitRate = int.tryParse(item["iBitRate"].toString()) ?? 0;
      if (seenRates.add(bitRate)) {
        huyaBiterates.add(
          HuyaBitRateModel(bitRate: bitRate, name: name),
        );
      }
    }

    var topSid = roomInfo["topSid"];
    var subSid = roomInfo["subSid"];

    return LiveRoomDetail(
      cover: tLiveInfo["sScreenshot"].toString(),
      online: tLiveInfo["lTotalCount"],
      roomId: tLiveInfo["lProfileRoom"].toString(),
      title: title,
      userName: tProfileInfo["sNick"].toString(),
      userAvatar: tProfileInfo["sAvatar180"].toString(),
      introduction: tLiveInfo["sIntroduction"].toString(),
      notice: roomInfo["welcomeText"].toString(),
      status: roomInfo["roomInfo"]["eLiveStatus"] == 2,
      data: HuyaUrlDataModel(
        url:
            "https:${utf8.decode(base64.decode(roomInfo["roomProfile"]["liveLineUrl"].toString()))}",
        lines: huyaLines,
        bitRates: huyaBiterates,
        uid: getUid(t: 13, e: 10),
      ),
      danmakuData: HuyaDanmakuArgs(
        ayyuid: tLiveInfo["lYyid"] ?? 0,
        topSid: topSid ?? 0,
        subSid: subSid ?? 0,
      ),
      url: "https://www.huya.com/$roomId",
    );
  }

  Future<Map> _getRoomInfo(String roomId) async {
    var resultText = await HttpClient.instance.getText(
      "https://m.huya.com/$roomId",
      queryParameters: {},
      header: {"user-agent": kUserAgent},
    );
    var text = RegExp(
      r"window\.HNF_GLOBAL_INIT.=.\{[\s\S]*?\}[\s\S]*?</script>",
      multiLine: false,
    ).firstMatch(resultText)?.group(0);
    var jsonText = text!
        .replaceAll(RegExp(r"window\.HNF_GLOBAL_INIT.=."), '')
        .replaceAll("</script>", "")
        .replaceAllMapped(RegExp(r'function.*?\(.*?\).\{[\s\S]*?\}'), (match) {
          return '""';
        });

    var jsonObj = json.decode(jsonText);
    var topSid = int.tryParse(
      RegExp(r'lChannelId":([0-9]+)').firstMatch(resultText)?.group(1) ?? "0",
    );
    var subSid = int.tryParse(
      RegExp(r'lSubChannelId":([0-9]+)').firstMatch(resultText)?.group(1) ??
          "0",
    );
    jsonObj["topSid"] = topSid;
    jsonObj["subSid"] = subSid;
    return jsonObj;
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    // 虎牙的直播间结果在 start 非零时会重复返回前 40 条。
    // 从头请求到当前页末尾，再切出这一页。
    const pageSize = 20;
    final end = page * pageSize;
    var resultText = await HttpClient.instance.getJson(
      "https://search.cdn.huya.com/",
      queryParameters: {
        "m": "Search",
        "do": "getSearchContent",
        "q": keyword,
        "uid": 0,
        "v": 4,
        "typ": -5,
        "livestate": 0,
        "rows": end,
        "start": 0,
      },
    );
    final rooms = json.decode(resultText)["response"]["3"];
    final docs = rooms["docs"] as List;
    var items = <LiveRoomItem>[];
    for (var item in docs.skip(end - pageSize).take(pageSize)) {
      var cover = item["game_screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }

      var title = item["game_introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["game_roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["room_id"].toString(),
        title: title,
        cover: cover,
        userName: item["game_nick"].toString(),
        online: int.tryParse(item["game_total_count"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    final hasMore = items.isNotEmpty && rooms["numFound"] > end;
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    // 主播结果按 40 条分组，使用 20 条的偏移会跳过或重复一组。
    const pageSize = 40;
    var resultText = await HttpClient.instance.getJson(
      "https://search.cdn.huya.com/",
      queryParameters: {
        "m": "Search",
        "do": "getSearchContent",
        "q": keyword,
        "uid": 0,
        "v": 1,
        "typ": -5,
        "livestate": 0,
        "rows": pageSize,
        "start": (page - 1) * pageSize,
      },
    );
    var result = json.decode(resultText);
    var items = <LiveAnchorItem>[];
    for (var item in result["response"]["1"]["docs"]) {
      var anchorItem = LiveAnchorItem(
        roomId: item["room_id"].toString(),
        avatar: item["game_avatarUrl180"].toString(),
        userName: item["game_nick"].toString(),
        liveStatus: item["gameLiveOn"],
      );
      items.add(anchorItem);
    }
    var hasMore = result["response"]["1"]["numFound"] > page * pageSize;
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["roomInfo"]["eLiveStatus"] == 2;
  }

  /// 匿名登录获取uid
  Future<String> getAnonymousUid() async {
    var result = await HttpClient.instance.postJson(
      "https://udblgn.huya.com/web/anonymousLogin",
      data: {
        "appId": 5002,
        "byPass": 3,
        "context": "",
        "version": "2.4",
        "data": {},
      },
      header: {"user-agent": kUserAgent},
    );
    return result["data"]["uid"].toString();
  }

  int rotl64(int t) {
    final low = t & 0xFFFFFFFF;
    final rotatedLow = ((low << 8) | (low >>> 24)) & 0xFFFFFFFF;
    final high = t & ~0xFFFFFFFF;
    return high | rotatedLow;
  }

  String getUUid() {
    var currentTime = DateTime.now().millisecondsSinceEpoch;
    var randomValue = Random().nextInt(4294967295);
    var result = (currentTime % 10000000000 * 1000 + randomValue) % 4294967295;
    return result.toString();
  }

  String getUid({int? t, int? e}) {
    var n = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        .split("");
    var o = List.filled(36, '');
    if (t != null) {
      for (var i = 0; i < t; i++) {
        o[i] = n[Random().nextInt(e ?? n.length)];
      }
    } else {
      o[8] = o[13] = o[18] = o[23] = "-";
      o[14] = "4";
      for (var i = 0; i < 36; i++) {
        if (o[i].isEmpty) {
          var r = Random().nextInt(16);
          o[i] = n[19 == i ? 3 & r | 8 : r];
        }
      }
    }
    return o.join("");
  }

  // String getRealUrl(String e) {
  //   //https://github.com/wbt5/real-url/blob/master/huya.py
  //   //使用ChatGPT转换的Dart代码,ChatGPT真好用
  //   List<String> iAndB = e.split('?');
  //   String i = iAndB[0];
  //   String b = iAndB[1];
  //   List<String> r = i.split('/');
  //   String s = r[r.length - 1].replaceAll(RegExp(r'.(flv|m3u8)'), '');
  //   List<String> bs = b.split('&');
  //   List<String> c = [];
  //   c.addAll(bs.take(3));
  //   c.add(bs.skip(3).join("&"));
  //   Map<String, String> n = {};
  //   for (var str in c) {
  //     List<String> keyValue = str.split('=');
  //     n[keyValue[0]] = keyValue[1];
  //   }
  //   String fm = Uri.decodeFull(n['fm'] ?? "").split("&")[0];
  //   String u = utf8.decode(base64Decode(fm));
  //   String p = u.split('_')[0];
  //   String f = (DateTime.now().millisecondsSinceEpoch * 1000).toString();
  //   String l = n['wsTime'] ?? "";
  //   String t = '0';
  //   String h = [p, t, s, f, l].join("_");
  //   String m = md5.convert(utf8.encode(h)).toString();
  //   String y = c[c.length - 1];
  //   String url = "$i?wsSecret=$m&wsTime=$l&u=$t&seqid=$f&$y";
  //   url = url.replaceAll("&ctype=tars_mobile", "");
  //   url = url.replaceAll(RegExp(r"ratio=\d+&"), "");
  //   url = url.replaceAll(RegExp(r"imgplus_\d+"), "imgplus");
  //   return url;
  // }

  String processAnticode(String anticode, String uid, String streamname) {
    // 来源：https://github.com/iceking2nd/real-url/blob/master/huya.py
    // https://github.com/SeaHOH/ykdl/blob/master/ykdl/extractors/huya/live.py
    // 通过ChatGPT转换的Dart代码
    var query = Uri.splitQueryString(anticode);

    query["t"] = "103";
    query["ctype"] = "tars_mobile";

    final wsTime = (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 21600)
        .toRadixString(16);
    final seqId = (DateTime.now().millisecondsSinceEpoch + int.parse(uid))
        .toString();

    final fm = utf8.decode(base64.decode(Uri.decodeComponent(query['fm']!)));
    final wsSecretPrefix = fm.split('_').first;
    final wsSecretHash = md5
        .convert(utf8.encode('$seqId|${query["ctype"]}|${query["t"]}'))
        .toString();
    final wsSecret = md5
        .convert(
          utf8.encode(
            '${wsSecretPrefix}_${uid}_${streamname}_${wsSecretHash}_$wsTime',
          ),
        )
        .toString();

    return Uri(
      queryParameters: {
        "wsSecret": wsSecret,
        "wsTime": wsTime,
        "seqid": seqId,
        "ctype": query["ctype"]!,
        "ver": "1",
        "fs": query["fs"]!,
        // "sphdcdn": query["sphdcdn"] ?? "",
        // "sphdDC": query["sphdDC"] ?? "",
        // "sphd": query["sphd"] ?? "",
        // "exsphd": query["exsphd"] ?? "",
        "dMod": "mseh-0",
        "sdkPcdn": "1_1",
        "uid": uid,
        "uuid": getUUid(),
        "t": query["t"]!,
        "sv": "202411221719",
        "sdk_sid": "1732862566708",
        "a_block": "0",
      },
    ).query;
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    //尚不支持
    return Future.value([]);
  }
}

class HuyaUrlDataModel {
  final String url;
  final String uid;
  List<HuyaLineModel> lines;
  List<HuyaBitRateModel> bitRates;

  HuyaUrlDataModel({
    required this.bitRates,
    required this.lines,
    required this.url,
    required this.uid,
  });

  @override
  String toString() {
    return json.encode({
      "url": url,
      "uid": uid,
      "lines": lines.map((e) => e.toString()).toList(),
      "bitRates": bitRates.map((e) => e.toString()).toList(),
    });
  }
}

enum HuyaLineType { flv, hls }

class HuyaLineModel {
  final String line;
  final String hlsLine; // 房间原始 HLS 域名（如 hs.hls.huya.com）
  final String cdnType;
  final String flvAntiCode;
  final String hlsAntiCode;
  final String streamName;
  final HuyaLineType lineType;
  int bitRate;
  final int presenterUid; // topSid = subSid = presenterUid

  HuyaLineModel({
    required this.line,
    this.hlsLine = "",
    required this.lineType,
    required this.flvAntiCode,
    required this.hlsAntiCode,
    required this.streamName,
    required this.cdnType,
    this.bitRate = 0,
    required this.presenterUid,
  });

  @override
  String toString() {
    return json.encode({
      "line": line,
      "hlsLine": hlsLine,
      "cdnType": cdnType,
      "flvAntiCode": flvAntiCode,
      "hlsAntiCode": hlsAntiCode,
      "streamName": streamName,
      "lineType": lineType.toString(),
      "presenterUid": presenterUid,
    });
  }
}

class HuyaBitRateModel {
  final String name;
  final int bitRate;

  HuyaBitRateModel({required this.bitRate, required this.name});

  @override
  String toString() {
    return json.encode({"name": name, "bitRate": bitRate});
  }
}
