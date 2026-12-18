import 'package:flutter_test/flutter_test.dart';
import 'package:taj_mahal_poonak/smart_file_parser.dart';

void main() {
  group('smart file text extraction', () {
    test('extracts property fields and excludes commission and cooperation amounts', () {
      const source = '''
واحد ۱۴۳ متری اشرفی اصفهانی
طبقه دوم و سوم
نوساز
سازنده: آقای یاوری
قیمت امضا: 78 میلیارد تومان
کمیسیون فروش واحد ۱۴۳: 1/280/000/000
500 میلیون تومان شیرینی همکاری
''';
      final fields = parseFileListing(source);
      expect(fields['area'], '143');
      expect(fields['floor'], 'دوم و سوم');
      expect(fields['buildingAge'], 'نوساز');
      expect(fields['owner'], 'یاوری');
      expect(fields['price'], '78000000000');
      expect(fields.containsKey('commission'), isFalse);
      expect(fields.containsKey('cooperation'), isFalse);
    });
    test('parses Persian number words and fractional billion shorthand', () {
      expect(parseMoneyPhraseToman('سی و شش میلیارد'), 36000000000);
      expect(parseMoneyPhraseToman('سی و شش میلیارد و ۵۰۰'), 36500000000);
      expect(parseMoneyPhraseToman('۲۶ میلیارد تومان'), 26000000000);
      expect(parseMoneyPhraseToman('سی و هشت میلیارد خرید'), 38000000000);
      expect(parseMoneyPhraseToman('پنجاه و شش میلیارد خرید'), 56000000000);
      expect(parseMoneyPhraseToman('۳۸ میلیارد خرید'), 38000000000);
    });
    test('does not infer price from a commission-only line', () {
      final fields = parseFileListing('کمیسیون فروش: 500 میلیون تومان');
      expect(fields.containsKey('price'), isFalse);
    });
  });
}
