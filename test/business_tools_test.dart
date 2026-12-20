import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/business_tools.dart';

void main() {
  group('property ad generation', () {
    final file = <String, dynamic>{
      'area': '۸۰',
      'bedrooms': '۲',
      'address': 'پونک، میرزابابایی',
      'floor': '۵',
      'unitCount': '۲',
      'buildingAge': '۸',
      'parking': 'دارد',
      'elevator': 'دارد',
      'storage': 'دارد',
      'balcony': 'ندارد',
      'features': 'غرق نور، نقشه مهندسی',
      'price': '12,000,000,000',
    };

    test('calculates price per meter from total price and area', () {
      expect(propertyAskingPricePerMeter(file), 150000000);
    });

    test('generates a title from actual property facts', () {
      final title = generatePropertyAdTitle(file);
      expect(title, contains('پونک'));
      expect(title, contains('80 متر'));
      expect(title, contains('2 خواب'));
      expect(title, contains('غرق نور'));
    });

    test('includes only available amenities and English digits', () {
      final body = generatePropertyAdBody(file);
      expect(body, contains('پارکینگ، آسانسور، انباری'));
      expect(body, isNot(contains('بالکن')));
      expect(body, contains('متراژ: 80 متر'));
      expect(body, contains('قیمت هر متر: 150,000,000 تومان'));
      expect(body, contains('با یک تماس، چند فایل مشابه را هم بازدید کنید.'));
      expect(RegExp(r'[۰-۹]').hasMatch(body), isFalse);
    });
  });
}
