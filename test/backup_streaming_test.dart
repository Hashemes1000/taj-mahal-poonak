import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/backup_streaming.dart';

void main() {
  group('streaming backup restore', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('taj_backup_test_');
    });

    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('restores media and rewrites record paths without loading media map as a record', () async {
      final originalBytes = List<int>.generate(4097, (i) => i % 251);
      final backup = <String, dynamic>{
        'format': 'taj-mahal-poonak-backup',
        'version': 1,
        'data': {
          'files': [
            {'recordId': 'file-1', 'media': ['old/photos/front.jpg']},
          ],
          'clients': <dynamic>[],
          'tasks': <dynamic>[],
        },
        'media': {
          'old/photos/front.jpg': base64Encode(originalBytes),
        },
      };
      final backupFile = File('${temp.path}/backup.json');
      await backupFile.writeAsString(jsonEncode(backup));

      final restored = await restoreBackupSnapshot({
        'backupPath': backupFile.path,
        'rootPath': temp.path,
      });

      final records = restored['files'] as List<Map<String, dynamic>>;
      expect(records, hasLength(1));
      final restoredPath = (records.single['media'] as List).single as String;
      expect(await File(restoredPath).readAsBytes(), originalBytes);
      expect(restored['mediaCount'], 1);
    });

    test('rejects unsupported backup format and removes staged media', () async {
      final backupFile = File('${temp.path}/invalid.json');
      await backupFile.writeAsString(jsonEncode({
        'format': 'wrong-format',
        'version': 1,
        'data': {'files': [], 'clients': [], 'tasks': []},
        'media': <String, String>{},
      }));

      await expectLater(
        restoreBackupSnapshot({
          'backupPath': backupFile.path,
          'rootPath': temp.path,
        }),
        throwsFormatException,
      );

      final mediaRoot = Directory('${temp.path}/taj_mahal_media');
      if (await mediaRoot.exists()) {
        expect(await mediaRoot.list().toList(), isEmpty);
      }
    });
  });
}
