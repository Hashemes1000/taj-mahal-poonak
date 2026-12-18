import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class _BackupJsonReader {
  final RandomAccessFile _file;
  List<int> _buffer = <int>[];
  int _offset = 0;
  _BackupJsonReader(this._file);
  int _readByte() {
    if (_offset >= _buffer.length) {
      _buffer = _file.readSync(64 * 1024);
      _offset = 0;
      if (_buffer.isEmpty) return -1;
    }
    return _buffer[_offset++];
  }
  int _peekByte() {
    final value = _readByte();
    if (value >= 0) _offset--;
    return value;
  }
  void skipWhitespace() {
    while (true) {
      final value = _readByte();
      if (value == 32 || value == 10 || value == 13 || value == 9) continue;
      if (value >= 0) _offset--;
      return;
    }
  }
  void expect(String character) {
    skipWhitespace();
    final value = _readByte();
    if (value != character.codeUnitAt(0)) throw FormatException('ساختار فایل پشتیبان نامعتبر است؛ انتظار $character وجود داشت.');
  }
  String readString() {
    expect('"');
    final bytes = BytesBuilder(copy: false);
    var escaped = false;
    while (true) {
      final value = _readByte();
      if (value < 0) throw const FormatException('رشته ناقص در فایل پشتیبان.');
      if (value == 34 && !escaped) break;
      bytes.addByte(value);
      if (value == 92 && !escaped) { escaped = true; } else { escaped = false; }
    }
    return jsonDecode('"${utf8.decode(bytes.takeBytes())}"') as String;
  }
  String readRawValue() {
    skipWhitespace();
    final first = _readByte();
    if (first < 0) throw const FormatException('مقدار ناقص در فایل پشتیبان.');
    final bytes = BytesBuilder(copy: false)..addByte(first);
    if (first == 34) {
      var escaped = false;
      while (true) {
        final value = _readByte();
        if (value < 0) throw const FormatException('رشته ناقص در فایل پشتیبان.');
        bytes.addByte(value);
        if (value == 34 && !escaped) break;
        if (value == 92 && !escaped) { escaped = true; } else { escaped = false; }
      }
    } else if (first == 123 || first == 91) {
      var depth = 1;
      var inString = false;
      var escaped = false;
      while (depth > 0) {
        final value = _readByte();
        if (value < 0) throw const FormatException('ساختار ناقص در فایل پشتیبان.');
        bytes.addByte(value);
        if (inString) {
          if (value == 34 && !escaped) inString = false;
          if (value == 92 && !escaped) { escaped = true; } else { escaped = false; }
        } else if (value == 34) { inString = true; }
        else if (value == 123 || value == 91) { depth++; }
        else if (value == 125 || value == 93) { depth--; }
      }
    } else {
      while (true) {
        final value = _peekByte();
        if (value < 0 || value == 44 || value == 125 || value == 93 || value == 32 || value == 10 || value == 13 || value == 9) break;
        bytes.addByte(_readByte());
      }
    }
    return utf8.decode(bytes.takeBytes());
  }
  void writeBase64String(File target) {
    expect('"');
    final output = target.openSync(mode: FileMode.writeOnly);
    final chunk = <int>[];
    try {
      while (true) {
        final value = _readByte();
        if (value < 0) throw const FormatException('رسانه ناقص در فایل پشتیبان.');
        if (value == 34) break;
        final valid = (value >= 65 && value <= 90) || (value >= 97 && value <= 122) || (value >= 48 && value <= 57) || value == 43 || value == 47 || value == 61;
        if (!valid) throw const FormatException('کدگذاری رسانه در نسخه پشتیبان معتبر نیست.');
        chunk.add(value);
        if (chunk.length == 64 * 1024) {
          output.writeFromSync(base64.decode(String.fromCharCodes(chunk)));
          chunk.clear();
        }
      }
      if (chunk.isNotEmpty) output.writeFromSync(base64.decode(String.fromCharCodes(chunk)));
      output.flushSync();
    } finally { output.closeSync(); }
  }
  void close() => _file.closeSync();
}

/// Restores the v1 backup without loading the large base64 media map into RAM.
Future<Map<String, dynamic>> restoreBackupSnapshot(Map<String, dynamic> args) async {
  final backupPath = args['backupPath'] as String;
  final rootPath = args['rootPath'] as String;
  final mediaDir = Directory('$rootPath/taj_mahal_media/restored_batch_${DateTime.now().microsecondsSinceEpoch}');
  await mediaDir.create(recursive: true);
  final reader = _BackupJsonReader(File(backupPath).openSync());
  final data = <String, dynamic>{};
  final restoredPaths = <String, String>{};
  String? format;
  int? version;
  var mediaIndex = 0;
  try {
    reader.expect('{');
    while (true) {
      reader.skipWhitespace();
      if (reader._peekByte() == 125) { reader.expect('}'); break; }
      final key = reader.readString();
      reader.expect(':');
      if (key == 'media') {
        reader.expect('{');
        while (true) {
          reader.skipWhitespace();
          if (reader._peekByte() == 125) { reader.expect('}'); break; }
          final oldKey = reader.readString();
          reader.expect(':');
          final oldName = oldKey.split(RegExp(r'[/\\]')).last;
          final safeName = oldName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
          final target = File('${mediaDir.path}/${mediaIndex.toString().padLeft(5, '0')}_$safeName');
          reader.writeBase64String(target);
          restoredPaths[oldKey] = target.path;
          mediaIndex++;
          reader.skipWhitespace();
          final separator = reader._readByte();
          if (separator == 125) break;
          if (separator != 44) throw const FormatException('فهرست رسانه‌ها نامعتبر است.');
        }
      } else {
        final value = jsonDecode(reader.readRawValue());
        if (key == 'format') format = value?.toString();
        if (key == 'version') version = int.tryParse(value.toString());
        if (key == 'data') {
          if (value is! Map) throw const FormatException('اطلاعات اصلی پشتیبان معتبر نیست.');
          data.addAll(Map<String, dynamic>.from(value));
        }
      }
      reader.skipWhitespace();
      final separator = reader._readByte();
      if (separator == 125) break;
      if (separator != 44) throw const FormatException('ساختار اصلی فایل پشتیبان نامعتبر است.');
    }
    if (format != 'taj-mahal-poonak-backup' || version != 1) throw const FormatException('قالب نسخه پشتیبان معتبر نیست.');
    List<Map<String, dynamic>> restoreList(String key, {bool required = true}) {
      final raw = data[key];
      if (raw == null && !required) return <Map<String, dynamic>>[];
      if (raw is! List) throw FormatException('بخش $key در نسخه پشتیبان معتبر نیست.');
      return raw.map((item) {
        final record = Map<String, dynamic>.from(item as Map);
        final media = record['media'];
        if (media is List) {
          record['media'] = media.map((rawPath) {
            final oldPath = rawPath.toString();
            final restored = restoredPaths[oldPath];
            if (restored == null) throw FormatException('رسانه یکی از رکوردها موجود نیست: $oldPath');
            return restored;
          }).toList();
        } else { record['media'] = <String>[]; }
        return record;
      }).toList();
    }
    return <String, dynamic>{
      'files': restoreList('files'),
      'clients': restoreList('clients'),
      'owners': restoreList('owners', required: false),
      'ignoredContacts': restoreList('ignoredContacts', required: false),
      'dailyLogs': (data['dailyLogs'] as List? ?? []).map((item) => Map<String, dynamic>.from(item as Map)).toList(),
      'tasks': restoreList('tasks'),
      'mediaDirPath': mediaDir.path,
      'mediaCount': mediaIndex,
    };
  } catch (_) {
    if (await mediaDir.exists()) await mediaDir.delete(recursive: true);
    rethrow;
  } finally { reader.close(); }
}
