import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shamsi_date/shamsi_date.dart';
import 'package:taj_mahal_poonak/main.dart';

void main() {
  testWidgets('highlights only the requested neighborhoods in the file address field', (tester) async {
    final controller = NeighborhoodHighlightController(
      text: 'پونک، شهرک نفت، چهاردیواری، جنت‌آباد',
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: TextField(controller: controller)),
    ));
    final field = tester.element(find.byType(TextField));
    final span = controller.buildTextSpan(
      context: field,
      style: const TextStyle(),
      withComposing: false,
    );
    final highlighted = span.children!.whereType<TextSpan>()
        .where((part) => part.style?.backgroundColor != null).toList();
    expect(highlighted.map((part) => part.text).toList(),
        ['پونک', 'شهرک نفت', 'چهاردیواری']);
    expect(highlighted.first.style?.backgroundColor, const Color(0xFFE5BD55));
    expect(highlighted[1].style?.backgroundColor, const Color(0xFF7E57C2));
    expect(highlighted[2].style?.backgroundColor, const Color(0xFF7E57C2));
    controller.dispose();
  });

  group('spoken per-meter price detection', () {
    test('recognizes Persian per-meter price phrases', () {
      expect(isPerMeterPriceSpeech('قیمت هر متر ۱۵۰ میلیون تومان'), isTrue);
      expect(isPerMeterPriceSpeech('متری ۱۵۰ میلیون تومان'), isTrue);
      expect(isPerMeterPriceSpeech('هر متر قیمت ۱۵۰ میلیون تومان'), isTrue);
    });

    test('calculates total price from per-meter speech using Persian digits', () {
      expect(calculateTotalFilePriceFromSpeech(
        150000000,
        perMeter: true,
        areaText: '۸۰',
      ), 12000000000);
    });

    test('keeps total-price speech unchanged and rejects missing area', () {
      expect(calculateTotalFilePriceFromSpeech(
        12000000000,
        perMeter: false,
        areaText: '۸۰',
      ), 12000000000);
      expect(calculateTotalFilePriceFromSpeech(
        150000000,
        perMeter: true,
        areaText: '',
      ), 0);
    });

    test('does not classify total price as per-meter price', () {
      expect(isPerMeterPriceSpeech('قیمت کل ۱۲ میلیارد تومان'), isFalse);
      expect(isPerMeterPriceSpeech('قیمت فایل ۱۲ میلیارد تومان'), isFalse);
    });
  });

  group('file card presentation', () {
    test('shows only the main neighborhood in the card label', () {
      expect(fileNeighborhoodLabel('همیلا، خیابان نمونه، پلاک ۲۱'), 'همیلا');
      expect(fileNeighborhoodLabel('شهرک نفت، خیابان اول'), 'شهرک نفت');
      expect(fileNeighborhoodLabel('جنت‌آباد شمالی، کوچه ۱۲'), 'جنت‌آباد شمالی');
      expect(fileNeighborhoodLabel('پونک، سردار جنگل، خیابان بهار غربی'), 'پونک');
    });

    test('uses fixed card colors for Poonak and other neighborhood groups', () {
      expect(fileCardColor('پونک، میرزابابایی'), const Color(0xFFE5BD55));
      expect(fileCardColor('همیلا'), const Color(0xFFE5BD55));
      expect(fileCardColor('شهرک هما'), const Color(0xFFE5BD55));
      expect(fileCardColor('جنت‌آباد جنوبی'), const Color(0xFF287A50));
      expect(fileCardColor('جنت‌آباد'), const Color(0xFF287A50));
      expect(fileCardColor('شهرک نفت'), const Color(0xFF7E57C2));
      expect(fileCardColor('چهار دیواری'), const Color(0xFF7E57C2));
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

  test('formats Jalali dates without invalid formatter interpolation', () {
    expect(jalaliDateLabel(Jalali(1405, 9, 28)), '1405/09/28');
  });

  group('central phone search normalization', () {
    test('normalizes Persian digits and Iranian country codes', () {
      expect(normalizePhoneForSearch('۰۹۱۲-۳۴۵-۶۷۸۹'), '09123456789');
      expect(normalizePhoneForSearch('+989123456789'), '09123456789');
      expect(normalizePhoneForSearch('00989123456789'), '09123456789');
    });
  });

  group('phone contact title parsing', () {
    test('extracts the customer budget and preserves a clean full name', () {
      expect(parseContactTitle('آقای محمودی خرید ۳۸ میلیارد'), {
        'name': 'آقای محمودی',
        'budget': 38000000000,
        'gender': 'آقا',
      });
    });

    test('classifies owner labels without treating them as customer budgets', () {
      expect(parseContactTitle('مالک خانم احمدی'), {
        'name': 'خانم احمدی',
        'budget': 0,
        'gender': 'خانم',
      });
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
      expect(money('۶ میلیارد و ۹۰۰ میلیون'), 6900000000);
      expect(clientBudgetDifference(client, {'price': '۶ میلیارد و ۹۰۰ میلیون'}), 3100000000);
      expect(clientBudgetMatchRangeToman, 3000000000);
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

  group('voice customer grade intent', () {
    test('customer color commands change grade, not customer name', () {
      expect(customerGradeFromVoice('مشتری زرد'), 'زرد');
      expect(customerGradeFromVoice('رنگ مشتری قرمز'), 'قرمز');
      expect(customerGradeFromVoice('درجه مشتری طلایی'), 'طلایی');
      expect(customerGradeFromVoice('مشتری خاکستری'), 'خاکستری');
      expect(customerGradeFromVoice('آقای محمودی'), isNull);
    });
  });


  group('spoken file total price', () {
    test('extracts total price from the complete natural file-entry sentence', () {
      const transcript = 'هفتاد متر دو خواب طبقه سه فول امکانات، چهار طبقه دوواحدی چهل میلیارد';
      expect(spokenFilePriceFromVoice(transcript), 40000000000);
      expect(spokenFilePriceIsPerMeter(transcript), isFalse);
    });

    test('recognizes explicit total and per-meter price phrases', () {
      expect(spokenFilePriceFromVoice('قیمت کل فایل ۲۵ میلیارد تومان'), 25000000000);
      expect(spokenFilePriceFromVoice('قیمت هر متر ۱۲۰ میلیون'), 120000000);
      expect(spokenFilePriceFromVoice('قیمت کل فایل ۳ میلیارد و ۲۰۰ میلیون تومان'), 3200000000);
      expect(spokenFilePriceFromVoice('قیمت کل سه میلیارد و دویست میلیون تومان'), 3200000000);
      expect(spokenFilePriceIsPerMeter('قیمت هر متر ۱۲۰ میلیون'), isTrue);
      expect(spokenFilePriceIsPerMeter('قیمت واحد ۲۵ میلیارد'), isFalse);
    });

    test('does not interpret property measurements alone as a price', () {
      expect(spokenFilePriceFromVoice('۱۰۵ متر ۳ خواب طبقه ۴'), 0);
      expect(spokenFilePriceFromVoice('قیمت کل فایل نامشخص'), 0);
    });

    test('keeps Persian spoken billions and ignores ambiguous remainder', () {
      expect(spokenFilePriceFromVoice('چهل و پنج میلیارد و پانصد'), 45000000000);
      expect(spokenFilePriceFromVoice('نه میلیارد تومان'), 9000000000);
      expect(spokenFilePriceFromVoice('25000000000 تومان'), 25000000000);
    });
  });

  group('Persian file area and per-meter price', () {
    test('parses Persian and Arabic digits and decimal separators', () {
      expect(parseFileArea('۸۵'), 85);
      expect(parseFileArea('۸۵٫۵'), 85.5);
      expect(parseFileArea('85.5 متر'), 85.5);
      expect(parseFileArea('۸۵,۵'), 85.5);
      expect(parseFileArea('1,250'), 1250);
      expect(parseFileArea('٨٥'), 85);
    });
    test('calculates per-meter price without leaving the field empty', () {
      expect(calculateFilePricePerMeter('۸۵', '۴۵ میلیارد تومان'), 529411765);
      expect(calculateFilePricePerMeter('100', '۱۲,۵۰۰,۰۰۰,۰۰۰'), 125000000);
      expect(calculateFilePricePerMeter('۰', '۴۵ میلیارد'), 0);
      expect(calculateFilePricePerMeter('۸۵', ''), 0);
    });
  });

}
