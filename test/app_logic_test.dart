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
    test('includes files up to 3 billion below and above customer budget', () {
      final client = {'budget': '۱۰ میلیارد'};
      expect(matchesClientBudgetRecords(client, {'price': '۷ میلیارد'}), isTrue);
      expect(matchesClientBudgetRecords(client, {'price': '۱۳ میلیارد'}), isTrue);
      expect(matchesClientBudgetRecords(client, {'price': '۶ میلیارد و ۹۰۰ میلیون'}), isFalse);
      expect(matchesClientBudgetRecords(client, {'price': '۱۳ میلیارد و ۱۰۰ میلیون'}), isFalse);
      expect(matchesClientBudgetRecords(client, {'price': '۱۰ میلیارد'}), isTrue);
      expect(matchesClientBudgetRecords({'budget': '۰'}, {'price': '۱ میلیارد'}), isFalse);
      expect(matchesClientBudgetRecords({'budget': '۱ میلیارد'}, {'price': ''}), isFalse);
    });

    test('ranks matches by the smallest absolute budget difference', () {
      final client = {'budget': '۱۰ میلیارد'};
      final farther = {'price': '۱۴ میلیارد'};
      final nearer = {'price': '۱۱ میلیارد'};
      final exact = {'price': '۱۰ میلیارد'};
      expect(clientBudgetDifference(client, exact), 0);
      expect(clientBudgetDifference(client, nearer), 1000000000);
      expect(clientBudgetDifference(client, farther), 4000000000);
    });
  });
  group('voice customer grade intent', () {
    test('customer color commands change grade, not customer name', () {
      expect(customerGradeFromVoice('مشتری زرد'), 'زرد');
      expect(customerGradeFromVoice('رنگ مشتری قرمز'), 'قرمز');
      expect(customerGradeFromVoice('درجه مشتری طلایی'), 'طلایی');
      expect(customerGradeFromVoice('مشتری خاکستری'), 'خاکستری');
      expect(customerGradeFromVoice('آقای محمودی'), isNull);
    });
  });

}
