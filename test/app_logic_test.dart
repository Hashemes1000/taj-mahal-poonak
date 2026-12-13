import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/main.dart';

void main() {
  group('money parsing', () {
    test('parses Persian digits and separators', () {
      expect(money('۱,۲۵۰,۰۰۰ تومان'), 1250000);
    });

    test('parses spoken price units', () {
      expect(money('۲ میلیارد'), 2000000000);
      expect(money('۸۵۰ میلیون'), 850000000);
    });
  });

  group('customer/file budget matching', () {
    test('matches only when total price is positive and within budget', () {
      expect(matchesClientBudgetRecords({'budget': '۵ میلیارد'}, {'price': '۴ میلیارد'}), isTrue);
      expect(matchesClientBudgetRecords({'budget': '۵ میلیارد'}, {'price': '۵ میلیارد'}), isTrue);
      expect(matchesClientBudgetRecords({'budget': '۵ میلیارد'}, {'price': '۵ میلیارد و ۱۰۰ میلیون'}), isFalse);
      expect(matchesClientBudgetRecords({'budget': '۰'}, {'price': '۱ میلیارد'}), isFalse);
      expect(matchesClientBudgetRecords({'budget': '۱ میلیارد'}, {'price': ''}), isFalse);
    });
  });
}
