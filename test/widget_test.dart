import 'package:flutter/material.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/main.dart' as app;

void main() {
  group('Taj Mahal matching rules', () {
    test('matches only by total file price against client budget', () {
      final client = <String, dynamic>{
        'budget': '10 میلیارد',
        'area': '70',
        'location': 'پونک',
        'bedrooms': '2',
      };
      final matchingFile = <String, dynamic>{
        'price': '12 میلیارد',
        'area': '150',
        'address': 'جنت آباد',
        'bedrooms': '4',
      };
      final outsideRange = <String, dynamic>{'price': '13,100,000,000'};

      expect(app.matchesClientBudgetRecords(client, matchingFile), isTrue);
      expect(app.matchesClientBudgetRecords(client, outsideRange), isFalse);
    });

    test('does not match when budget or total price is missing', () {
      expect(
        app.matchesClientBudgetRecords({'budget': ''}, {'price': '5 میلیارد'}),
        isFalse,
      );
      expect(
        app.matchesClientBudgetRecords({'budget': '5 میلیارد'}, {'price': ''}),
        isFalse,
      );
    });
  });

  group('Phone contact classification', () {
    test('imports only explicit purchase and owner labels, never generic customer labels', () {
      expect(app.phoneContactCategory('مشتری علی رضایی'), isNull);
      expect(app.phoneContactCategory('خرید خانم رضایی'), 'مشتری');
      expect(app.phoneContactCategory('مالک آقای محمدی'), 'مالک');
      expect(app.phoneContactCategory('اجاره علی رضایی'), isNull);
      expect(app.phoneContactCategory('علی رضایی'), isNull);
    });
  });

  group('Persian voice classification', () {
    test('recognizes customer grade phrases', () {
      expect(app.customerGradeFromVoice('درجه مشتری طلایی'), 'طلایی');
      expect(app.customerGradeFromVoice('مشتری زرد'), 'زرد');
      expect(app.customerGradeFromVoice('این متن عادی است'), isNull);
    });
  });

  group('Neighborhood card colors', () {
    test('uses requested category colors', () {
      expect(app.fileCardColor('همیلا'), const Color(0xFFE5BD55));
      expect(app.fileCardColor('جنت آباد شمالی'), const Color(0xFF287A50));
      expect(app.fileCardColor('شهرک نفت'), const Color(0xFFE67E22));
      expect(app.fileCardColor('چهار دیواری'), const Color(0xFFE67E22));
      expect(app.fileCardColor('پونک'), const Color(0xFFE5BD55));
    });
  });
}
