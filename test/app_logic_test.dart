import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:taj_mahal_poonak/main.dart';

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('UTC'));
  });
  group('file card presentation', () {
    test('shows only the main neighborhood in the card label', () {
      expect(fileNeighborhoodLabel('همیلا، خیابان نمونه، پلاک ۲۱'), 'همیلا');
      expect(fileNeighborhoodLabel('شهرک نفت، خیابان اول'), 'شهرک نفت');
      expect(fileNeighborhoodLabel('جنت‌آباد شمالی، کوچه ۱۲'), 'جنت‌آباد شمالی');
    });

    test('uses the requested colors only for the specified neighborhood groups', () {
      expect(fileCardColor('پونک، میرزابابایی'), const Color(0xFFE5BD55));
      expect(fileCardColor('پونک، کمالی شرقی'), const Color(0xFFE5BD55));
      expect(fileCardColor('پونک، شهرک نفت، خیابان فرعی'), const Color(0xFFE5BD55));
      expect(fileCardColor('جنت‌آباد شمالی، شهرک نفت'), const Color(0xFF287A50));
      expect(fileCardColor('کمالی شرقی، پونک'), isNull);
      expect(fileCardColor('همیلا'), const Color(0xFFE5BD55));
      expect(fileCardColor('شهرک هما'), const Color(0xFFE5BD55));
      expect(fileCardColor('جنت‌آباد جنوبی'), const Color(0xFF287A50));
      expect(fileCardColor('جنت‌آباد مرکزی'), const Color(0xFF287A50));
      expect(fileCardColor('شهرک نفت'), const Color(0xFF7950A8));
      expect(fileCardColor('چهار دیواری'), const Color(0xFF7950A8));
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

  group('file area and per-meter price calculation', () {
    test('calculates dictated unit price with decimal area', () {
      expect((120000000 * parseFileArea('۸۵٫۵')).round(), 10260000000);
      expect((85000000 * parseFileArea('۸۰')).round(), 6800000000);
    });
    test('parses Persian and Arabic area digits and decimal separators', () {
      expect(parseFileArea('۸۵'), 85);
      expect(parseFileArea('۸۵٫۵'), 85.5);
      expect(parseFileArea('85.5 متر'), 85.5);
      expect(parseFileArea('۸۵,۵'), 85.5);
      expect(parseFileArea('85,5 متر'), 85.5);
      expect(parseFileArea('٨٥٫٥'), 85.5);
      expect(parseFileArea('1,250'), 1250);
      expect(parseFileArea(' ۱۲۰ متر '), 120);
    });

    test('calculates and persists a per-meter price from area and total price', () {
      expect(calculateFilePricePerMeter('۸۵', '۴۵ میلیارد تومان'),
          529411765);
      expect(calculateFilePricePerMeter('100', '۱۲,۵۰۰,۰۰۰,۰۰۰'),
          125000000);
      expect(calculateFilePricePerMeter('۰', '۴۵ میلیارد'), 0);
      expect(calculateFilePricePerMeter('۸۵', ''), 0);
    });
  });

  group('spoken file numeric fields', () {
    test('maps natural Persian property measurements to their own fields', () {
      expect(parseFileVoiceNumericFields('۷۵ متر، دو خواب، طبقه چهارم، ساختمان پنج طبقه'),
          {'area':'75', 'bedrooms':'2', 'floor':'4', 'buildingFloors':'5'});
      expect(parseFileVoiceNumericFields('هفتاد و پنج متر، دو خوابه، طبقه ۴، ۵ طبقه ساختمان'),
          {'area':'75', 'bedrooms':'2', 'floor':'4', 'buildingFloors':'5'});
    });

    test('parses the complete real-world voice phrase with attached floor and unit numbers', () {
      expect(
        parseFileVoiceNumericFields('105 متر 3 خواب طبقه4 5 طبقه 2 واحدی'),
        {'area':'105', 'bedrooms':'3', 'floor':'4', 'buildingFloors':'5', 'unitCount':'2'},
      );
      expect(
        parseFileVoiceNumericFields('۱۰۵ متر، ۳ خواب، طبقه۴، ۵طبقه، ۲واحدی'),
        {'area':'105', 'bedrooms':'3', 'floor':'4', 'buildingFloors':'5', 'unitCount':'2'},
      );
    });

    test('recognizes units per floor and construction age without confusing floor number', () {
      expect(parseFileVoiceNumericFields('طبقه سوم، هر طبقه دو واحد، ۱۰ سال ساخت'),
          {'floor':'3', 'unitCount':'2', 'buildingAge':'10'});
    });

    test('recognizes unit count when spoken as an explicit field label', () {
      expect(parseFileVoiceNumericFields('تعداد واحد در هر طبقه دو'), {'unitCount':'2'});
      expect(parseFileVoiceNumericFields('در هر طبقه سه واحد'), {'unitCount':'3'});
      expect(parseFileVoiceNumericFields('چهار واحد در هر طبقه'), {'unitCount':'4'});
    });

    test('recognizes standalone unit counts and separates them from building floors', () {
      expect(parseFileVoiceNumericFields('۳ واحدی'), {'unitCount':'3'});
      expect(parseFileVoiceNumericFields('ده واحدی'), {'unitCount':'10'});
      expect(parseFileVoiceNumericFields('بیست واحدی'), {'unitCount':'20'});
      expect(parseFileVoiceNumericFields('سی واحد'), {'unitCount':'30'});
      expect(parseFileVoiceNumericFields('یک واحد'), {'unitCount':'1'});
      expect(parseFileVoiceNumericFields('پنج طبقه دو واحدی'), {'buildingFloors':'5', 'unitCount':'2'});
      expect(parseFileVoiceNumericFields('5 طبقه 2 واحدی'), {'buildingFloors':'5', 'unitCount':'2'});
    });

    test('recognizes every unit count from one through ten across digit and speech formats', () {
      const spoken = ['یک','دو','سه','چهار','پنج','شش','هفت','هشت','نه','ده'];
      const faDigits = ['۱','۲','۳','۴','۵','۶','۷','۸','۹','۱۰'];
      const arDigits = ['١','٢','٣','٤','٥','٦','٧','٨','٩','١٠'];
      for (var i = 1; i <= 10; i++) {
        final expected = {'unitCount': '$i'};
        expect(parseFileVoiceNumericFields('${i}واحدی'), expected, reason: 'English attached $i');
        expect(parseFileVoiceNumericFields('${i} واحدی'), expected, reason: 'English spaced $i');
        expect(parseFileVoiceNumericFields('${faDigits[i-1]}واحدی'), expected, reason: 'Persian attached $i');
        expect(parseFileVoiceNumericFields('${faDigits[i-1]} واحدی'), expected, reason: 'Persian spaced $i');
        expect(parseFileVoiceNumericFields('${arDigits[i-1]}واحدی'), expected, reason: 'Arabic attached $i');
        expect(parseFileVoiceNumericFields('${spoken[i-1]} واحدی'), expected, reason: 'spoken $i');
      }
    });

    test('keeps unit count separate from floor and building floor in combined speech', () {
      for (var units = 1; units <= 10; units++) {
        final spoken = ['یک','دو','سه','چهار','پنج','شش','هفت','هشت','نه','ده'][units-1];
        expect(parseFileVoiceNumericFields('۵ طبقه ${units}واحدی'),
            {'buildingFloors':'5', 'unitCount':'$units'});
        expect(parseFileVoiceNumericFields('پنج طبقه ${spoken} واحدی'),
            {'buildingFloors':'5', 'unitCount':'$units'});
      }
      expect(parseFileVoiceNumericFields('طبقه ۳، ساختمان ۵ طبقه، ۲ واحدی'),
          {'floor':'3', 'buildingFloors':'5', 'unitCount':'2'});
    });

    test('recognizes everyday spoken forms and Persian/Arabic digits for every core field', () {
      expect(parseFileVoiceNumericFields('متراژ ۷۵ مترمربع، دو اتاق خواب، طبقه چهارم، تعداد طبقات ساختمان پنج'),
          {'area':'75', 'bedrooms':'2', 'floor':'4', 'buildingFloors':'5'});
      expect(parseFileVoiceNumericFields('75 متر، 2 خواب، طبقه 4، 5 طبقه ساختمان'),
          {'area':'75', 'bedrooms':'2', 'floor':'4', 'buildingFloors':'5'});
      expect(parseFileVoiceNumericFields('هفتاد و پنج متر، دو خواب، طبقه چهارم، ساختمان پنج طبقه'),
          {'area':'75', 'bedrooms':'2', 'floor':'4', 'buildingFloors':'5'});
    });
  });

  group('spoken file price extraction', () {
    test('recognizes explicit per-meter and per-unit price labels', () {
      expect(spokenFilePriceFromVoice('قیمت هر متر ۱۲۰ میلیون'), 120000000);
      expect(spokenFilePriceFromVoice('قیمت متری ۸۵ میلیون تومان'), 85000000);
      expect(spokenFilePriceFromVoice('قیمت واحد ۹۰ میلیون'), 90000000);
      expect(spokenFilePriceFromVoice('قیمت واحد ۲۵ میلیارد'), 25000000000);
      expect(spokenFilePriceIsPerMeter('قیمت واحد ۲۵ میلیارد'), isFalse);
      expect(spokenFilePriceIsPerMeter('قیمت هر متر ۱۲۰ میلیون'), isTrue);
      expect(spokenFilePriceIsPerMeter('قیمت هر متر ۱۲۰ میلیون'), isTrue);
      expect(spokenFilePriceIsPerMeter('قیمت متری ۸۵ میلیون تومان'), isTrue);
      expect(spokenFilePriceIsPerMeter('قیمت واحد ۹۰ میلیون'), isFalse);
      expect(spokenFilePriceIsPerMeter('قیمت کل فایل ۲۵ میلیارد'), isFalse);
    });
    test('extracts only the amount after the explicit file price label', () {
      expect(spokenFilePriceFromVoice('۱۰۵ متر ۳ خواب طبقه ۴ قیمت کل ۲۵ میلیارد'), 25000000000);
      expect(spokenFilePriceFromVoice('۷۵ متر، دو خواب، طبقه چهارم، قیمت بیست و پنج میلیارد تومان'), 25000000000);
      expect(spokenFilePriceFromVoice('متراژ ۱۲۰ متر، ۲ خواب، قیمت ۱۸۵۰۰۰۰۰۰۰۰ تومان'), 18500000000);
      expect(spokenFilePriceFromVoice('قیمت ۲۵'), 25);
    });

    test('finds the final monetary phrase without including earlier property numbers', () {
      expect(spokenFilePriceFromVoice('۱۰۵ متر ۳ خواب طبقه ۴ بیست و پنج میلیارد'), 25000000000);
      expect(spokenFilePriceFromVoice('۷۵ متر، دو خواب، ۸۵۰ میلیون'), 850000000);
      expect(spokenFilePriceFromVoice('۱۰۵ متر ۳ خواب طبقه ۴ ۲۵ میلیارد'), 25000000000);
    });

    test('extracts the total price from the complete natural file-entry sentence', () {
      const transcript = 'هفتاد متر دو خواب طبقه سه فول امکانات، چهار طبقه دوواحدی چهل میلیارد';
      expect(spokenFilePriceFromVoice(transcript), 40000000000);
      expect(spokenFilePriceIsPerMeter(transcript), isFalse);
    });

    test('does not turn property measurements into a price', () {
      expect(spokenFilePriceFromVoice('۱۰۵ متر ۳ خواب طبقه ۴'), 0);
      expect(spokenFilePriceFromVoice('قیمت کل فایل نامشخص'), 0);
    });
  });

  group('voice amount parsing', () {
    test('does not mistake spoken area measurements for file prices', () {
      expect(spokenAmountFromVoice('هفتاد و دو متر'), 0);
      expect(spokenAmountFromVoice('۷۲ متر'), 0);
      expect(spokenAmountFromVoice('هشتاد و پنج متر و نیم'), 0);
    });

    test('keeps only the billion amount and ignores an ambiguous remainder', () {
      expect(spokenAmountFromVoice('چهل و پنج میلیارد و پانصد'), 45000000000);
      expect(spokenAmountFromVoice('۴۵ میلیارد و ۵۰۰'), 45000000000);
      expect(spokenAmountFromVoice('۴۵ میلیارد تومان'), 45000000000);
      expect(spokenAmountFromVoice('۸۵۰ میلیون'), 850000000);
    });
  });

  group('budget display formatting', () {
    test('preserves all zeros for spoken fifty-six billion customer budget', () {
      expect(spokenAmountFromVoice('پنجاه و شش میلیارد'), 56000000000);
      expect(money('پنجاه و شش میلیارد'), 56000000000);
      expect(formatBudgetDisplay('پنجاه و شش میلیارد'), '56/000/000/000');
      expect(formatBudgetDisplay(spokenAmountFromVoice('پنجاه و شش میلیارد')), '56/000/000/000');
    });

    test('preserves hundreds in spoken seven hundred and five billion customer budget', () {
      expect(spokenAmountFromVoice('هفتصد و پنج میلیارد'), 705000000000);
      expect(money('هفتصد و پنج میلیارد'), 705000000000);
      expect(formatBudgetDisplay('هفتصد و پنج میلیارد'), '705/000/000/000');
      expect(formatBudgetDisplay('705/000/000/000'), '705/000/000/000');
      expect(money('705/000/000/000'), 705000000000);
    });

    test('formats customer budget in slash-separated three-digit groups', () {
      expect(formatBudgetDisplay('38000000000'), '38/000/000/000');
      expect(formatBudgetDisplay('۳۸,۰۰۰,۰۰۰,۰۰۰ تومان'), '38/000/000/000');
    });
  });

  group('money parsing', () {
    test('parses Persian digits and separators', () {
      expect(money('۱,۲۵۰,۰۰۰ تومان'), 1250000);
    });

    test('parses spoken price units', () {
      expect(money('۲ میلیارد'), 2000000000);
      expect(money('۸۵۰ میلیون'), 850000000);
      expect(money('سی و چهار میلیارد و پانصد'), 34500000000);
      expect(money('۳۴ میلیارد و پانصد'), 34500000000);
      expect(money('سی و چهار میلیارد و پانصد میلیون'), 34500000000);
      expect(money('چهل و پنج میلیارد و پونصد'), 45500000000);
      expect(money('۴۵ میلیارد و ۵۰۰'), 45500000000);
      expect(money('۴۵ میلیارد و ۵۰۰ میلیون'), 45500000000);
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

    test('one new customer is matched against active files only', () {
      final customer = <String, dynamic>{'budget': '۱۰ میلیارد'};
      final activeFiles = <Map<String, dynamic>>[
        {'recordId': 'low', 'price': '۷ میلیارد'},
        {'recordId': 'exact', 'price': '۱۰ میلیارد'},
        {'recordId': 'high', 'price': '۱۳ میلیارد'},
        {'recordId': 'too-high', 'price': '۱۶ میلیارد'},
      ];
      final matches = matchingFilesForClientBudget(customer, activeFiles);
      expect(matches.map((file) => file['recordId']),
          unorderedEquals(['low', 'exact', 'high']));
    });

    test('one new file is matched against customers by budget only', () {
      final file = <String, dynamic>{'price': '۱۳ میلیارد'};
      final customers = <Map<String, dynamic>>[
        {'name': 'A', 'budget': '۱۰ میلیارد'},
        {'name': 'B', 'budget': '۱۳ میلیارد'},
        {'name': 'C', 'budget': '۱۶ میلیارد'},
        {'name': 'D', 'budget': '۲۰ میلیارد'},
        {'name': 'E', 'budget': '۰'},
      ];
      final matches = matchingClientsForFilePrice(file, customers);
      expect(matches.map((client) => client['name']),
          unorderedEquals(['A', 'B', 'C']));
    });

    test('changing one side recalculates only that side against the other list', () {
      final activeFiles = <Map<String, dynamic>>[
        {'recordId': 'f1', 'price': '۱۷ میلیارد'},
        {'recordId': 'f2', 'price': '۲۰ میلیارد'},
        {'recordId': 'f3', 'price': '۲۳ میلیارد'},
      ];
      final editedCustomer = <String, dynamic>{'budget': '۲۰ میلیارد'};
      expect(matchingFilesForClientBudget(editedCustomer, activeFiles)
          .map((file) => file['recordId']), unorderedEquals(['f1', 'f2', 'f3']));

      final customers = <Map<String, dynamic>>[
        {'name': 'A', 'budget': '۱۳ میلیارد'},
        {'name': 'B', 'budget': '۱۶ میلیارد'},
        {'name': 'C', 'budget': '۱۹ میلیارد'},
        {'name': 'D', 'budget': '۲۳ میلیارد'},
      ];
      final editedFile = <String, dynamic>{'price': '۱۶ میلیارد'};
      expect(matchingClientsForFilePrice(editedFile, customers)
          .map((client) => client['name']), unorderedEquals(['A', 'B', 'C']));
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

  group('automatic follow-up lifecycle helpers', () {
    test('initial reminder is exactly two hours after customer creation', () {
      final createdAt = DateTime(2026, 12, 19, 13, 27, 41);
      expect(initialCustomerFollowUpDue(createdAt),
          DateTime(2026, 12, 19, 15, 27, 41));
    });

    test('customer reminder deduplication includes completed history', () {
      final tasks = <Map<String, dynamic>>[
        {
          'autoCustomerFollowUp': true,
          'customerRecordId': 'client-1',
          'completed': true,
        },
      ];
      expect(hasAutomaticFollowUpForCustomer(tasks, 'client-1'), isTrue);
      expect(hasAutomaticFollowUpForCustomer(tasks, 'client-2'), isFalse);
      expect(hasAutomaticFollowUpForCustomer(tasks, ''), isFalse);
    });

    test('a completed child still prevents duplicate child creation', () {
      final tasks = <Map<String, dynamic>>[
        {'parentFollowUpRecordId': 'task-1', 'completed': true},
      ];
      expect(hasChildFollowUpForParent(tasks, 'task-1'), isTrue);
      expect(hasChildFollowUpForParent(tasks, 'task-2'), isFalse);
    });

    test('undo removes only pending direct children', () {
      final tasks = <Map<String, dynamic>>[
        {'recordId': 'pending-child', 'parentFollowUpRecordId': 'parent', 'completed': false},
        {'recordId': 'done-child', 'parentFollowUpRecordId': 'parent', 'completed': true},
        {'recordId': 'grandchild', 'parentFollowUpRecordId': 'done-child', 'completed': false},
        {'recordId': 'unrelated', 'parentFollowUpRecordId': 'other', 'completed': false},
      ];
      removePendingChildFollowUps(tasks, 'parent');
      expect(tasks.map((task) => task['recordId']),
          containsAll(['done-child', 'grandchild', 'unrelated']));
      expect(tasks.map((task) => task['recordId']), isNot(contains('pending-child')));
    });
  });

  group('automatic follow-up recurrence', () {
    // Date conversion is shared by the task form, task list, and in-app reminder banner.
    test('creates the next follow-up tomorrow at the original due time', () {
      final completedAt = DateTime(2026, 12, 19, 16, 42);
      final originalDue = DateTime(2026, 12, 19, 10, 15);
      expect(nextAutomaticFollowUpDue(completedAt, originalDue),
          DateTime(2026, 12, 20, 10, 15));
    });

    test('handles month and year boundaries', () {
      expect(nextAutomaticFollowUpDue(
          DateTime(2026, 12, 31, 23, 58),
          DateTime(2026, 12, 31, 9, 5)),
          DateTime(2027, 1, 1, 9, 5));
    });
  });

  group('phone contact title classification', () {
    test('only explicit purchase or owner titles are imported', () {
      expect(contactCategoryFromTitle('علی خرید'), 'مشتری');
      expect(contactCategoryFromTitle('خرید - آقای رضایی'), 'مشتری');
      expect(contactCategoryFromTitle('خرید۴۵ میلیارد - علی رضایی'), 'مشتری');
      expect(contactCategoryFromTitle('مالک آقای احمدی'), 'مالک');
      expect(contactCategoryFromTitle('خانم رضایی مشتری'), isNull);
      expect(contactCategoryFromTitle('مشتری خرید'), 'مشتری');
      expect(contactCategoryFromTitle('اجاره آقای احمدی'), isNull);
      expect(contactCategoryFromTitle('رضایی'), isNull);
    });

    test('extracts the complete purchase budget from contact titles', () {
      expect(contactBudgetFromTitle('علی خرید ۴۵ میلیارد'), 45000000000);
      expect(contactBudgetFromTitle('خرید 56 میلیارد'), 56000000000);
      expect(formatBudgetDisplay(contactBudgetFromTitle('خرید 56 میلیارد')), '56/000/000/000');
      expect(contactBudgetFromTitle('خرید ۴۵ میلیارد و ۵۰۰'), 45500000000);
      expect(contactBudgetFromTitle('چهل و پنج میلیارد خرید'), 45000000000);
      expect(contactBudgetFromTitle('چهل و پنج میلیارد و پونصد خرید'), 45500000000);
      expect(contactBudgetFromTitle('علی ۴۵ میلیارد'), 0);
      expect(contactBudgetFromTitle('مالک ۴۵ میلیارد'), 0);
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
