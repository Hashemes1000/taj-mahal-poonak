import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/backup_stream_restore.dart';

void main() {
  group('streaming backup restore', () {
    late Directory sandbox;

    setUp(() async {
      sandbox = await Directory.systemTemp.createTemp('taj_backup_restore_test_');
    });

    tearDown(() async {
      if (await sandbox.exists()) await sandbox.delete(recursive: true);
    });

    test('restores a media payload across multiple read chunks and remaps paths', () async {
      final originalPath = '/old/media/large_clip.mp4';
      final bytes = Uint8List.fromList(
        List<int>.generate(220000, (index) => (index * 37) & 0xff),
      );
      final backup = File('${sandbox.path}/backup.json');
      final payload = <String, dynamic>{
        'media': {originalPath: base64Encode(bytes)},
        'createdAt': '2026-12-16T00:00:00.000',
        'data': {
          'files': [
            {'id': 'f1', 'media': [originalPath], 'description': 'واحد "آفتاب"'}
          ],
          'clients': <dynamic>[],
          'tasks': <dynamic>[],
        },
        'version': 1,
        'format': 'taj-mahal-poonak-backup',
      };
      await backup.writeAsString(jsonEncode(payload));

      final restored = await restoreBackupSnapshotStreaming({
        'backupPath': backup.path,
        'rootPath': sandbox.path,
      });

      expect(restored['mediaCount'], 1);
      final files = restored['files'] as List<Map<String, dynamic>>;
      expect(files.single['description'], 'واحد "آفتاب"');
      final mediaPath = (files.single['media'] as List).single as String;
      expect(await File(mediaPath).readAsBytes(), orderedEquals(bytes));
    });

    test('rejects invalid media and removes the incomplete staging directory', () async {
      final backup = File('${sandbox.path}/broken.json');
      await backup.writeAsString(jsonEncode({
        'format': 'taj-mahal-poonak-backup',
        'version': 1,
        'data': {
          'files': <dynamic>[],
          'clients': <dynamic>[],
          'tasks': <dynamic>[],
        },
        'media': {'/old/bad.bin': '%%%not-base64%%%'},
      }));

      await expectLater(
        restoreBackupSnapshotStreaming({
          'backupPath': backup.path,
          'rootPath': sandbox.path,
        }),
        throwsA(isA<FormatException>()),
      );

      final mediaRoot = Directory('${sandbox.path}/taj_mahal_media');
      if (await mediaRoot.exists()) {
        expect(await mediaRoot.list().toList(), isEmpty);
      }
    });

    test('accepts a legacy backup without a media property', () async {
      final backup = File('${sandbox.path}/legacy.json');
      await backup.writeAsString(jsonEncode({
        'format': 'taj-mahal-poonak-backup',
        'version': 1,
        'data': {
          'files': <dynamic>[],
          'clients': <dynamic>[],
          'tasks': <dynamic>[],
        },
      }));

      final restored = await restoreBackupSnapshotStreaming({
        'backupPath': backup.path,
        'rootPath': sandbox.path,
      });
      expect(restored['mediaCount'], 0);
      expect(restored['files'], isEmpty);
    });
  });
}
