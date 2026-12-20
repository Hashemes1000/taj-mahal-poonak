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
      final title = generatePropertyAdTitle(file, style: 'جذاب و کنجکاوی‌برانگیز');
      expect(title, contains('پونک'));
      expect(title, contains('80 متر'));
      expect(title, contains('2 خواب'));
      expect(title, contains('غرق نور'));
    });

    test('price comparisons exclude different bedrooms and archived files', () {
      final base = <String, dynamic>{
        'recordId': 'base', 'address': 'پونک', 'area': '80', 'bedrooms': '2',
        'price': '12000000000',
      };
      final files = <Map<String, dynamic>>[
        base,
        {'recordId': 'same-1', 'address': 'پونک', 'area': '78', 'bedrooms': '2', 'price': '10920000000'},
        {'recordId': 'same-2', 'address': 'پونک', 'area': '90', 'bedrooms': '۲', 'price': '12600000000'},
        {'recordId': 'other-bed', 'address': 'پونک', 'area': '80', 'bedrooms': '3', 'price': '16000000000'},
        {'recordId': 'archived', 'address': 'پونک', 'area': '80', 'bedrooms': '2', 'price': '9000000000', 'archived': true},
        {'recordId': 'other-area', 'address': 'جنت آباد', 'area': '80', 'bedrooms': '2', 'price': '8000000000'},
        {'recordId': 'too-large-difference', 'address': 'پونک', 'area': '94', 'bedrooms': '2', 'price': '14000000000'},
      ];
      final samples = propertyPriceComparisonSamples(base, files);
      expect(samples.map((f) => f['recordId']).toSet(), {'same-1', 'same-2'});
    });

    test('does not estimate when the base file has no bedroom count', () {
      final base = <String, dynamic>{
        'recordId': 'base', 'address': 'پونک', 'area': '80', 'price': '12000000000',
      };
      final files = <Map<String, dynamic>>[
        base,
        {'recordId': 'one', 'address': 'پونک', 'area': '80', 'bedrooms': '2', 'price': '12000000000'},
        {'recordId': 'two', 'address': 'پونک', 'area': '82', 'bedrooms': '2', 'price': '12300000000'},
      ];
      expect(propertyPriceComparisonSamples(base, files), isEmpty);
    });

    test('does not compare files outside recognized neighborhoods', () {
      final base = <String, dynamic>{
        'recordId': 'base', 'address': 'محدوده نامشخص', 'area': '80', 'bedrooms': '2', 'price': '12000000000',
      };
      final files = <Map<String, dynamic>>[
        base,
        {'recordId': 'one', 'address': 'محدوده نامشخص', 'area': '80', 'bedrooms': '2', 'price': '12000000000'},
      ];
      expect(propertyPriceComparisonSamples(base, files), isEmpty);
    });


    test('normalizes neighborhood spelling and address variants before comparison', () {
      final base = <String, dynamic>{
        'recordId': 'base', 'address': 'شهرک نفت، خیابان نمونه', 'area': '80',
        'bedrooms': '2', 'price': '12000000000',
      };
      final files = <Map<String, dynamic>>[
        base,
        {'recordId': 'oil-1', 'address': 'شهرکنفت', 'area': '82', 'bedrooms': '۲', 'price': '12300000000'},
        {'recordId': 'other', 'address': 'چهار دیواری', 'area': '80', 'bedrooms': '2', 'price': '12000000000'},
      ];
      expect(propertyPriceComparisonSamples(base, files).map((f) => f['recordId']).toSet(), {'oil-1'});
    });

    test('rejects negative price and area values instead of turning them positive', () {
      final base = <String, dynamic>{
        'recordId': 'base', 'address': 'پونک', 'area': '80', 'bedrooms': '2',
        'price': '12000000000',
      };
      final files = <Map<String, dynamic>>[
        base,
        {'recordId': 'negative-price', 'address': 'پونک', 'area': '80', 'bedrooms': '2', 'price': '-12000000000'},
        {'recordId': 'negative-area', 'address': 'پونک', 'area': '-80', 'bedrooms': '2', 'price': '12000000000'},
        {'recordId': 'valid', 'address': 'پونک', 'area': '82', 'bedrooms': '2', 'price': '12300000000'},
      ];
      expect(propertyPriceComparisonSamples(base, files).map((f) => f['recordId']).toSet(), {'valid'});
    });

    test('keeps the similar-files call to action in every writing style', () {
      for (final style in ['طبیعی و حرفه‌ای', 'جذاب و کنجکاوی‌برانگیز', 'رسمی و دقیق']) {
        expect(generatePropertyAdBody(file, style: style),
            contains('با یک تماس، چند فایل مشابه را هم بازدید کنید.'));
      }
    });

    test('includes only available amenities and English digits', () {
      final body = generatePropertyAdBody(file);
      expect(body, contains('پارکینگ، آسانسور، انباری'));
      expect(body, isNot(contains('بالکن')));
      expect(body, contains('یک واحد 80 متری'));
      expect(body, contains('قیمت هر متر: 150,000,000 تومان'));
      expect(body, contains('با یک تماس، چند فایل مشابه را هم بازدید کنید.'));
      expect(RegExp(r'[۰-۹]').hasMatch(body), isFalse);
    });
  });
}
