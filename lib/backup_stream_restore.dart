import 'dart:convert';
import 'dart:io';

/// Reads the existing v1 JSON backup format incrementally. The media object
/// and its Base64 values are never materialized in memory.
Future<Map<String, dynamic>> restoreBackupSnapshotStreaming(
  Map<String, dynamic> args,
) async {
  final backupPath = args['backupPath'] as String;
  final rootPath = args['rootPath'] as String;
  final mediaDir = Directory(
    rootPath + '/taj_mahal_media/restored_batch_' +
        DateTime.now().microsecondsSinceEpoch.toString(),
  );
  await mediaDir.create(recursive: true);
  _JsonByteReader? reader;
  final restoredPaths = <String, String>{};
  Map<String, dynamic>? data;
  String? format;
  int? version;
  var mediaCount = 0;

  try {
    reader = _JsonByteReader(await File(backupPath).open(mode: FileMode.read));
    await reader.expectByte(0x7B);
    while (true) {
      await reader.skipWhitespace();
      final next = await reader.peekByte();
      if (next == 0x7D) {
        await reader.readByte();
        break;
      }
      if (next == null) throw const FormatException('پایان غیرمنتظره فایل پشتیبان.');
      final key = await reader.readSmallJsonString();
      await reader.skipWhitespace();
      await reader.expectByte(0x3A);
      await reader.skipWhitespace();

      switch (key) {
        case 'format':
          format = jsonDecode(utf8.decode(await reader.readRawValue())) as String?;
          break;
        case 'version':
          version = jsonDecode(utf8.decode(await reader.readRawValue())) as int?;
          break;
        case 'data':
          final decoded = jsonDecode(utf8.decode(await reader.readRawValue()));
          if (decoded is! Map) {
            throw const FormatException('بخش اطلاعات نسخه پشتیبان معتبر نیست.');
          }
          data = Map<String, dynamic>.from(decoded);
          break;
        case 'media':
          if (await reader.peekByte() == 0x6E) {
            await reader.skipRawValue();
          } else {
            mediaCount = await _readMediaObject(reader, mediaDir, restoredPaths);
          }
          break;
        default:
          await reader.skipRawValue();
      }

      await reader.skipWhitespace();
      final delimiter = await reader.readByte();
      if (delimiter == 0x7D) break;
      if (delimiter != 0x2C) {
        throw const FormatException('ساختار فایل پشتیبان معتبر نیست.');
      }
    }

    await reader.skipWhitespace();
    if (await reader.readByte() != null) {
      throw const FormatException('محتوای اضافه در انتهای فایل پشتیبان وجود دارد.');
    }
    if (format != 'taj-mahal-poonak-backup' || version != 1 || data == null) {
      throw const FormatException('قالب نسخه پشتیبان معتبر نیست.');
    }

    List<Map<String, dynamic>> restoreList(String key) {
      final raw = data![key];
      if (raw is! List) {
        throw FormatException('بخش ' + key + ' در نسخه پشتیبان معتبر نیست.');
      }
      return raw.map((item) {
        if (item is! Map) {
          throw FormatException('یکی از رکوردهای بخش ' + key + ' معتبر نیست.');
        }
        final record = Map<String, dynamic>.from(item);
        final media = record['media'];
        if (media is List) {
          final restoredRecordMedia = <String>[];
          for (final rawPath in media) {
            final oldPath = rawPath.toString();
            final restoredPath = restoredPaths[oldPath];
            if (restoredPath == null) {
              throw FormatException(
                'رسانه یکی از رکوردها در نسخه پشتیبان موجود نیست: ' + oldPath,
              );
            }
            restoredRecordMedia.add(restoredPath);
          }
          record['media'] = restoredRecordMedia;
        } else {
          record['media'] = <String>[];
        }
        return record;
      }).toList();
    }

    return <String, dynamic>{
      'files': restoreList('files'),
      'clients': restoreList('clients'),
      'tasks': restoreList('tasks'),
      'mediaDirPath': mediaDir.path,
      'mediaCount': mediaCount,
    };
  } catch (_) {
    if (await mediaDir.exists()) await mediaDir.delete(recursive: true);
    rethrow;
  } finally {
    await reader?.close();
  }
}

Future<int> _readMediaObject(
  _JsonByteReader reader,
  Directory mediaDir,
  Map<String, String> restoredPaths,
) async {
  await reader.expectByte(0x7B);
  var count = 0;
  while (true) {
    await reader.skipWhitespace();
    if (await reader.peekByte() == 0x7D) {
      await reader.readByte();
      return count;
    }
    final oldKey = await reader.readSmallJsonString();
    if (restoredPaths.containsKey(oldKey)) {
      throw FormatException('کلید رسانه تکراری است: ' + oldKey);
    }
    await reader.skipWhitespace();
    await reader.expectByte(0x3A);
    await reader.skipWhitespace();

    final oldName = oldKey.split(RegExp(r'[/\\]')).last;
    final safeName = oldName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final target = mediaDir.path + '/' +
        count.toString().padLeft(5, '0') + '_' + safeName;
    final output = File(target).openWrite();
    try {
      // The Base64 decoder owns and closes its output sink when decoder.close()
      // is called. Await IOSink.done rather than closing the same sink twice.
      final decoder = base64.decoder.startChunkedConversion(output);
      await reader.readBase64JsonString(decoder);
      decoder.close();
      await output.done;
    } catch (_) {
      await output.close();
      rethrow;
    }
    restoredPaths[oldKey] = target;
    count++;

    await reader.skipWhitespace();
    final delimiter = await reader.readByte();
    if (delimiter == 0x7D) return count;
    if (delimiter != 0x2C) {
      throw const FormatException('ساختار بخش رسانه معتبر نیست.');
    }
  }
}

class _JsonByteReader {
  _JsonByteReader(this._file);

  final RandomAccessFile _file;
  List<int> _buffer = const [];
  int _offset = 0;
  int? _peeked;

  Future<int?> _nextUncached() async {
    if (_offset >= _buffer.length) {
      _buffer = await _file.read(64 * 1024);
      _offset = 0;
      if (_buffer.isEmpty) return null;
    }
    return _buffer[_offset++];
  }

  Future<int?> readByte() async {
    if (_peeked != null) {
      final value = _peeked;
      _peeked = null;
      return value;
    }
    return _nextUncached();
  }

  Future<int?> peekByte() async {
    _peeked ??= await _nextUncached();
    return _peeked;
  }

  Future<void> expectByte(int expected) async {
    final actual = await readByte();
    if (actual != expected) {
      throw FormatException('ساختار JSON نامعتبر است؛ بایت مورد انتظار: ' + expected.toString());
    }
  }

  Future<void> skipWhitespace() async {
    while (true) {
      final value = await peekByte();
      if (value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D) {
        await readByte();
      } else {
        return;
      }
    }
  }

  Future<String> readSmallJsonString() async {
    final bytes = BytesBuilder(copy: false);
    await expectByte(0x22);
    bytes.addByte(0x22);
    var escaped = false;
    while (true) {
      final value = await readByte();
      if (value == null) throw const FormatException('رشته JSON ناقص است.');
      bytes.addByte(value);
      if (escaped) {
        escaped = false;
      } else if (value == 0x5C) {
        escaped = true;
      } else if (value == 0x22) {
        break;
      }
    }
    final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (decoded is! String) throw const FormatException('کلید JSON معتبر نیست.');
    return decoded;
  }

  Future<void> readBase64JsonString(Sink<String> sink) async {
    await expectByte(0x22);
    final chunk = StringBuffer();
    while (true) {
      final value = await readByte();
      if (value == null) throw const FormatException('رسانه Base64 ناقص است.');
      if (value == 0x22) break;
      if (value == 0x5C || value < 0x20 || value > 0x7E) {
        throw const FormatException('رشته رسانه Base64 دارای نویسه نامعتبر است.');
      }
      chunk.writeCharCode(value);
      if (chunk.length >= 64 * 1024) {
        sink.add(chunk.toString());
        chunk.clear();
      }
    }
    if (chunk.isNotEmpty) sink.add(chunk.toString());
  }

  Future<List<int>> readRawValue() async {
    final bytes = BytesBuilder(copy: false);
    final first = await readByte();
    if (first == null) throw const FormatException('مقدار JSON وجود ندارد.');
    bytes.addByte(first);

    if (first == 0x22) {
      await _copyQuotedTail(bytes);
      return bytes.takeBytes();
    }
    if (first == 0x7B || first == 0x5B) {
      var depth = 1;
      var inString = false;
      var escaped = false;
      while (depth > 0) {
        final value = await readByte();
        if (value == null) throw const FormatException('ساختار JSON ناقص است.');
        bytes.addByte(value);
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (value == 0x5C) {
            escaped = true;
          } else if (value == 0x22) {
            inString = false;
          }
        } else if (value == 0x22) {
          inString = true;
        } else if (value == 0x7B || value == 0x5B) {
          depth++;
        } else if (value == 0x7D || value == 0x5D) {
          depth--;
        }
      }
      return bytes.takeBytes();
    }

    while (true) {
      final value = await peekByte();
      if (value == null || value == 0x2C || value == 0x7D ||
          value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D) {
        break;
      }
      bytes.addByte((await readByte())!);
    }
    return bytes.takeBytes();
  }

  Future<void> skipRawValue() async {
    final first = await readByte();
    if (first == null) throw const FormatException('مقدار JSON وجود ندارد.');
    if (first == 0x22) {
      final ignored = BytesBuilder(copy: false);
      await _copyQuotedTail(ignored);
      return;
    }
    if (first == 0x7B || first == 0x5B) {
      var depth = 1;
      var inString = false;
      var escaped = false;
      while (depth > 0) {
        final value = await readByte();
        if (value == null) throw const FormatException('ساختار JSON ناقص است.');
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (value == 0x5C) {
            escaped = true;
          } else if (value == 0x22) {
            inString = false;
          }
        } else if (value == 0x22) {
          inString = true;
        } else if (value == 0x7B || value == 0x5B) {
          depth++;
        } else if (value == 0x7D || value == 0x5D) {
          depth--;
        }
      }
      return;
    }
    while (true) {
      final value = await peekByte();
      if (value == null || value == 0x2C || value == 0x7D ||
          value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D) {
        return;
      }
      await readByte();
    }
  }

  Future<void> _copyQuotedTail(BytesBuilder bytes) async {
    var escaped = false;
    while (true) {
      final value = await readByte();
      if (value == null) throw const FormatException('رشته JSON ناقص است.');
      bytes.addByte(value);
      if (escaped) {
        escaped = false;
      } else if (value == 0x5C) {
        escaped = true;
      } else if (value == 0x22) {
        return;
      }
    }
  }

  Future<void> close() => _file.close();
}
