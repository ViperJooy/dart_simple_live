import 'dart:convert';
import 'dart:typed_data';

/// 抖音直播网页（Next.js RSC `self.__pace_f.push([1, ...])`）静态分块解析器。
///
/// 对照 `simple_live_app/crates/simple_live_sites/src/douyin/pace.rs` 实现：
/// - 只解析静态 JSON 字符串分块，遇到非静态脚本表达式作为边界隔离；
/// - 正确处理跨分块截断的记录；
/// - 严格按 **UTF-8 字节长度**解析 `$1a` → `1a:T<hex_len>,...` 文本引用（兼容中文与 Emoji）。
class DouyinPaceParser {
  static const int _maxChunks = 128;
  static const int _maxTextBytes = 512 * 1024;
  static const String _pushMarker = 'self.__pace_f.push([1,';

  /// 解析 JSON 字符串字面量，返回 `(decodedString, nextIndex)`；若不是合法字符串返回 `null`。
  static (String, int)? parseJsonString(String source, int startIndex) {
    var i = startIndex;
    while (i < source.length && _isWhitespace(source.codeUnitAt(i))) {
      i++;
    }
    if (i >= source.length || source.codeUnitAt(i) != 0x22 /* " */) {
      return null;
    }
    final start = i;
    i++; // skip opening "
    while (i < source.length) {
      final c = source.codeUnitAt(i);
      if (c == 0x5C /* \ */) {
        i += 2;
        continue;
      }
      if (c == 0x22 /* " */) {
        final raw = source.substring(start, i + 1);
        try {
          final decoded = json.decode(raw);
          if (decoded is String) {
            return (decoded, i + 1);
          }
        } catch (_) {}
        return null;
      }
      i++;
    }
    return null;
  }

  /// 按括号/字符串平衡提取从 [startIndex] 开始的一个完整 JSON 值。
  /// 返回 `(decodedValue, endIndex)`，失败返回 `null`。
  static (dynamic, int)? extractJsonValue(String source, int startIndex) {
    var i = startIndex;
    while (i < source.length && _isWhitespace(source.codeUnitAt(i))) {
      i++;
    }
    if (i >= source.length) return null;
    final first = source.codeUnitAt(i);
    if (first == 0x7B /* { */ || first == 0x5B /* [ */) {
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
          } else if (c == 0x7B || c == 0x5B) {
            depth++;
          } else if (c == 0x7D || c == 0x5D) {
            depth--;
            if (depth == 0) {
              final raw = source.substring(start, i + 1);
              try {
                return (json.decode(raw), i + 1);
              } catch (_) {
                return null;
              }
            }
          }
        }
        i++;
      }
      return null;
    }
    if (first == 0x22 /* " */) {
      return parseJsonString(source, i);
    }
    // primitive: true, false, null, number
    final match = RegExp(
      r'^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)',
    ).firstMatch(source.substring(i));
    if (match == null) return null;
    final raw = match.group(0)!;
    try {
      return (json.decode(raw), i + raw.length);
    } catch (_) {
      return null;
    }
  }

  /// 提取 `self.__pace_f.push([1,"..."])` 静态字符串分块。
  /// 遇到非静态表达式时产出 `null` 作为边界标记。
  static List<String?> chunks(String doc) {
    final result = <String?>[];
    var searchFrom = 0;
    while (result.length < _maxChunks) {
      final idx = doc.indexOf(_pushMarker, searchFrom);
      if (idx < 0) break;
      final argStart = idx + _pushMarker.length;
      searchFrom = argStart;
      final parsed = parseJsonString(doc, argStart);
      if (parsed == null) {
        result.add(null);
        continue;
      }
      final (value, afterStr) = parsed;
      var i = afterStr;
      while (i < doc.length && _isWhitespace(doc.codeUnitAt(i))) {
        i++;
      }
      if (i >= doc.length || doc.codeUnitAt(i) != 0x5D /* ] */) {
        result.add(null);
        continue;
      }
      i++;
      while (i < doc.length && _isWhitespace(doc.codeUnitAt(i))) {
        i++;
      }
      if (i >= doc.length || doc.codeUnitAt(i) != 0x29 /* ) */) {
        result.add(null);
        continue;
      }
      result.add(value);
      searchFrom = i + 1;
    }
    return result;
  }

  /// 将连续的静态分块拼合到换行符 `\n` 结尾，形成完整记录列表。
  static List<String> records(String doc) {
    final parts = chunks(doc);
    final out = <String>[];
    var i = 0;
    while (i < parts.length) {
      final first = parts[i++];
      if (first == null) continue;
      final buf = StringBuffer(first);
      var current = first;
      while (!current.endsWith('\n') && i < parts.length) {
        final next = parts[i++];
        if (next == null) break;
        buf.write(next);
        current = next;
      }
      out.add(buf.toString());
    }
    return out;
  }

  /// 从 Pace 静态记录中提取指定字段名对应的 JSON 值。
  /// 可通过 [accept] 跳过空壳对象（如 `roomStore` 中缺少 `status`/`id_str` 的占位块）。
  static dynamic extractField(
    String doc,
    String fieldName, {
    bool Function(dynamic value)? accept,
  }) {
    final marker = '"$fieldName"';
    for (final line in records(doc)) {
      var searchFrom = 0;
      while (searchFrom < line.length) {
        final idx = line.indexOf(marker, searchFrom);
        if (idx < 0) break;
        var afterKey = idx + marker.length;
        while (afterKey < line.length &&
            _isWhitespace(line.codeUnitAt(afterKey))) {
          afterKey++;
        }
        if (afterKey >= line.length ||
            line.codeUnitAt(afterKey) != 0x3A /* : */) {
          searchFrom = idx + marker.length;
          continue;
        }
        final extracted = extractJsonValue(line, afterKey + 1);
        if (extracted == null) {
          searchFrom = afterKey + 1;
          continue;
        }
        final (value, endIndex) = extracted;
        if (accept == null || accept(value)) {
          return value;
        }
        searchFrom = endIndex;
      }
    }
    return null;
  }

  /// 解析形如 `"$1a"` 的 RSC 文本引用，匹配按 UTF-8 字节计长的 `1a:T<hex_len>,<payload>` 记录。
  static String? resolveTextReference(String doc, String reference) {
    if (!reference.startsWith(r'$')) return null;
    final id = reference.substring(1);
    if (id.isEmpty ||
        id.length > 8 ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(id)) {
      return null;
    }
    final idBytes = utf8.encode(id);
    final pending = <int>[];

    for (final part in chunks(doc)) {
      if (part == null) {
        // 非静态表达式隔断了尚未读完的文本引用，不能跨边界拼接。
        if (_bytesStartWith(pending, idBytes) &&
            pending.length >= idBytes.length + 2 &&
            pending[idBytes.length] == 0x3A /* : */ &&
            pending[idBytes.length + 1] == 0x54 /* T */) {
          return null;
        }
        pending.clear();
        continue;
      }
      pending.addAll(utf8.encode(part));

      var offset = 0;
      while (offset < pending.length) {
        var n = 0;
        while (n < 9 &&
            offset + n < pending.length &&
            _isHexByte(pending[offset + n])) {
          n++;
        }
        if (n >= 1 &&
            n <= 8 &&
            offset + n + 1 < pending.length &&
            pending[offset + n] == 0x3A /* : */ &&
            pending[offset + n + 1] == 0x54 /* T */) {
          // 查找逗号分隔符
          var commaIdx = -1;
          final lenStart = offset + n + 2;
          for (var j = lenStart; j < pending.length && j < lenStart + 9; j++) {
            if (pending[j] == 0x2C /* , */) {
              commaIdx = j;
              break;
            }
            if (!_isHexByte(pending[j])) {
              return null;
            }
          }
          if (commaIdx < 0) {
            // 长度头可能跨分块截断，等待下一块
            break;
          }
          final lenStr = ascii.decode(pending.sublist(lenStart, commaIdx));
          if (lenStr.isEmpty || lenStr.length > 8) return null;
          final size = int.tryParse(lenStr, radix: 16);
          if (size == null) return null;

          final selected =
              n == idBytes.length && _bytesMatchAt(pending, offset, idBytes);
          if (selected && (size < 1 || size > _maxTextBytes)) return null;

          final bodyStart = commaIdx + 1;
          if (pending.length - bodyStart < size) {
            // 正文未收齐，等待下一块
            break;
          }
          if (selected) {
            final payload = Uint8List.fromList(
              pending.sublist(bodyStart, bodyStart + size),
            );
            try {
              return utf8.decode(payload);
            } catch (_) {
              return null;
            }
          }
          offset = bodyStart + size;
        } else {
          // 普通记录以换行结尾
          final nlIdx = pending.indexOf(0x0A /* \n */, offset);
          if (nlIdx < 0) break;
          offset = nlIdx + 1;
        }
      }
      if (offset > 0) {
        pending.removeRange(0, offset);
      }
    }
    return null;
  }

  static bool _isWhitespace(int codeUnit) =>
      codeUnit == 0x20 ||
      codeUnit == 0x09 ||
      codeUnit == 0x0A ||
      codeUnit == 0x0D;

  static bool _isHexByte(int byte) =>
      (byte >= 0x30 && byte <= 0x39) ||
      (byte >= 0x41 && byte <= 0x46) ||
      (byte >= 0x61 && byte <= 0x66);

  static bool _bytesStartWith(List<int> haystack, List<int> prefix) {
    if (haystack.length < prefix.length) return false;
    return _bytesMatchAt(haystack, 0, prefix);
  }

  static bool _bytesMatchAt(List<int> haystack, int offset, List<int> needle) {
    for (var i = 0; i < needle.length; i++) {
      if (haystack[offset + i] != needle[i]) return false;
    }
    return true;
  }
}
