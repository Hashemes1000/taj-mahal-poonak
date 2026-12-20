import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/virtual_tour.dart';

void main() {
  group('virtual tour scene validation', () {
    test('recognizes supported video files without case sensitivity', () {
      expect(isTourVideoPath('/files/living-room.MP4'), isTrue);
      expect(isTourVideoPath('/files/room.mov'), isTrue);
      expect(isTourVideoPath('/files/photo.jpg'), isFalse);
    });

    test('normalizes scenes, removes invalid entries and limits to four', () {
      final scenes = normalizeTourScenes([
        {'path': '/a.mp4', 'title': 'پذیرایی'},
        {'path': '/b.jpg', 'title': 'عکس نامعتبر'},
        {'path': '/c.mp4', 'title': ''},
        {'path': '/d.mp4', 'title': 'اتاق'},
        {'path': '/e.mp4', 'title': 'آشپزخانه'},
        {'path': '/f.mp4', 'title': 'پنجم'},
      ]);
      expect(scenes, hasLength(4));
      expect(scenes[0]['title'], 'پذیرایی');
      expect(scenes[1]['title'], 'فضای 2');
      expect(scenes[3]['path'], '/e.mp4');
    });

    test('returns an empty list for malformed stored data', () {
      expect(normalizeTourScenes(null), isEmpty);
      expect(normalizeTourScenes('not a list'), isEmpty);
    });
  });
}
