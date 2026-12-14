import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/main.dart';

void main() {
  group('voice location extraction', () {
    test('customer explicit requested-area phrase captures multiple areas', () {
      final result = extractVoiceLocations(
        'محدوده درخواستی مشتری جنت آباد شمالی و پونک',
        customer: true,
      );
      expect(result, contains('جنت آباد شمالی و پونک'));
    });

    test('customer locations are found without an explicit label', () {
      final result = extractVoiceLocations(
        'مشتری جنت‌آباد شمالی و پونک را ترجیح می‌دهد',
        customer: true,
      );
      expect(result, contains('جنت آباد شمالی'));
      expect(result, contains('پونک'));
    });

    test('file محدوده ملک captures street and alley details', () {
      final result = extractVoiceLocations(
        'محدوده ملک همیلا، خیابان سردار جنگل، کوچه ۱۲، متراژ ۸۰ متر',
        customer: false,
      );
      expect(result, contains('همیلا، خیابان سردار جنگل، کوچه ۱۲'));
    });

    test('file لوکیشن ملک is recognized', () {
      final result = extractVoiceLocations(
        'لوکیشن ملک شهرک هما، خیابان اصلی',
        customer: false,
      );
      expect(result, contains('شهرک هما، خیابان اصلی'));
    });
  });
}
