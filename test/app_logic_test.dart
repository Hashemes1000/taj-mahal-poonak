import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/main.dart';

void main() {
  group('file card presentation', () {
    test('shows only the main neighborhood in the card label', () {
      expect(fileNeighborhoodLabel('همیلا، خیابان نمونه، پلاک ۲۱'), 'همیلا');
      expect(fileNeighborhoodLabel('شهرک نفت، خیابان اول'), 'شهرک نفت');
      expect(fileNeighborhoodLabel('جنت‌آباد شمالی، کوچه ۱۲'), 'جنت‌آباد شمالی');
    });

    test('uses fixed card colors for Poonak and other neighborhood groups', () {
      expect(fileCardColor('پونک، میرزابابایی'), const Color(0xFFE5BD55));
      expect(fileCardColor('همیلا'), const Color(0xFFE5BD55));
      expect(fileCardColor('شهرک هما'), const Color(0xFFE5BD55));
      expect(fileCardColor('جنت‌آباد جنوبی'), const Color(0xFF287A50));
      expect(fileCardColor('شهرک نفت'), const Color(0xFFE67E22));
      expect(fileCardColor('چهار دیواری'), const Color(0xFFE67E22));
      expect(fileCardColor('گیشا'), isNull);
    });

    test('summarizes only available unit amenities', () {
      expect(fileCardAmenities({'parking':'دارد','elevator':'دارد','storage':'ندارد','balcony':'دارد'}),
          'پارکینگ | آسانسور | بالکن');
      expect(fileCardAmenities({'parking':'ندارد'}), 'امکانات ثبت نشده');
    });

    test('merges legacy address details into the single address field', () {
      expect(mergeFileAddress('همیلا', 'خیابان نمونه، پلاک ۲۱'), 'همیلا، خیابان نمونه، پلاک ۲۱');
      expect(mergeFileAddress('همیلا، خیابان نمونه', 'خیابان نمونه'), 'همیلا، خیابان نمونه');
    });
  });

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
  group('customer preferred voice locations', () {
    test('recognizes all requested neighborhoods', () {
      expect(customerPreferredVoiceAreas, containsAll([
        'فردوس', 'اباذر', 'همیلا', 'هما', 'شهرک نفت', 'باغ فیض',
        'پونک', 'چهاردیواری', 'چهار دیواری', 'جنت آباد مرکزی',
        'جنت آباد شمالی', 'جنت آباد جنوبی',
      ]));
    });
  });

  group('incremental contact import rules', () {
    test('only purchase and owner keywords are classified', () {
      expect(phoneContactCategory('محمودی خرید'), 'مشتری');
      expect(phoneContactCategory('آقای رضایی مالک'), 'مالک');
      expect(phoneContactCategory('محمودی مشتری'), isNull);
      expect(phoneContactCategory('اجاره آپارتمان'), isNull);
      expect(phoneContactCategory('محمودی'), isNull);
    });
  });

  group('spoken real-estate amounts', () {
    test('keeps the spoken remainder after billion as millions', () {
      expect(spokenAmountToman('چهل و هفت میلیارد و پانصد'), 47500000000);
      expect(spokenAmountToman('چهل و پنج میلیارد و پانصد'), 45500000000);
      expect(spokenAmountToman('چهل و هفت میلیارد و پانصد میلیون'), 47500000000);
    });
    test('supports English and Persian digits with units', () {
      expect(spokenAmountToman('47 میلیارد و 500'), 47500000000);
      expect(spokenAmountToman('۴۵ میلیارد و ۵۰۰'), 45500000000);
    });
  });

  group('customer name and contact-title budget extraction', () {
    test('keeps first and last names from voice even when budget follows', () {
      expect(extractSpokenFullName('آقای علی رضایی، بودجه ۳۷ میلیارد خرید'), 'علی رضایی');
      expect(extractSpokenFullName('خانم مریم احمدی خرید پنج میلیارد'), 'مریم احمدی');
      expect(extractSpokenFullName('مشتری جدید علی رضایی خرید ۳۷ میلیارد'), 'علی رضایی');
    });

    test('extracts and formats billion budget from phone contact title', () {
      expect(extractCustomerBudgetToman('علی رضایی خرید ۳۷ میلیارد'), 37000000000);
      expect(formatCustomerBudgetToman(37000000000), '37 میلیارد تومان');
      expect(customerNameFromContactTitle('علی رضایی خرید ۳۷ میلیارد'), 'علی رضایی');
      expect(customerNameFromContactTitle('خرید ۳۷ میلیارد - علی رضایی'), 'علی رضایی');
    });
  });

  group('spoken customer names and budgets', () {
    test('captures both first and last name from the completed transcript', () {
      expect(
        extractSpokenFullName('مشتری جدید، آقای علی رضایی، بودجه پنج میلیارد خرید'),
        'علی رضایی',
      );
      expect(extractSpokenFullName('اسمش مریم احمدی هست و بودجه دو میلیارد'), 'مریم احمدی');
    });

    test('parses spoken budgets up to five billion toman', () {
      expect(spokenAmountToman('پنج میلیارد خرید'), 5000000000);
      expect(spokenAmountToman('۵ میلیارد تومان'), 5000000000);
      expect(spokenAmountToman('۳ میلیارد خرید'), 3000000000);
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
