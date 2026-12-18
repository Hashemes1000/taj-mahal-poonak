String _normalizeDigits(String input) {
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  var value = input.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  for (var i = 0; i < 10; i++) {
    value = value.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }
  return value;
}

const _numberWords = <String, int>{
  'یک':1,'یه':1,'دو':2,'سه':3,'چهار':4,'پنج':5,'شش':6,'شیش':6,'هفت':7,'هشت':8,'نه':9,'ده':10,
  'یازده':11,'دوازده':12,'سیزده':13,'چهارده':14,'پانزده':15,'شانزده':16,'هفده':17,'هجده':18,'هیجده':18,'نوزده':19,
  'بیست':20,'سی':30,'چهل':40,'پنجاه':50,'شصت':60,'هفتاد':70,'هشتاد':80,'نود':90,
  'صد':100,'دویست':200,'سیصد':300,'چهارصد':400,'پانصد':500,'ششصد':600,'هفتصد':700,'هشتصد':800,'نهصد':900,
};

int _parseNumberPhrase(String phrase) {
  final numeric = int.tryParse(_normalizeDigits(phrase).replaceAll(',', '').replaceAll('٬', ''));
  if (numeric != null) return numeric;
  var sum = 0;
  for (final token in phrase.replaceAll('و', ' ').split(RegExp(r'\s+'))) {
    sum += _numberWords[token] ?? 0;
  }
  return sum;
}

int? parseMoneyPhraseToman(String input) {
  final text = _normalizeDigits(input).replaceAll(',', ' ').replaceAll('٬', ' ');
  final words = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
  final pattern = RegExp('((?:[0-9]+|$words)(?:\\s*(?:و\\s*)?(?:[0-9]+|$words))*)\\s*(میلیارد|میلیون|هزار)');
  final matches = pattern.allMatches(text).toList();
  if (matches.isEmpty) return null;
  var total = 0;
  for (final match in matches) {
    final amount = _parseNumberPhrase(match.group(1)!);
    final unit = match.group(2);
    final scale = unit == 'میلیارد' ? 1000000000 : unit == 'میلیون' ? 1000000 : 1000;
    total += amount * scale;
  }
  final tail = RegExp(r'(?:میلیارد|میلیون)\s*(?:و\s*)?([0-9]+)\s*$').firstMatch(text);
  if (tail != null && matches.last.group(2) == 'میلیارد') total += int.parse(tail.group(1)!) * 1000000;
  return total > 0 ? total : null;
}

Map<String, String> parseFileListing(String raw) {
  final text = _normalizeDigits(raw);
  final result = <String, String>{};
  void capture(String key, RegExp pattern) {
    final match = pattern.firstMatch(text);
    if (match != null) result[key] = (match.group(1) ?? '').trim();
  }
  capture('area', RegExp(r'([0-9]{2,3})\s*متر(?:\s*(?:زیربنا|مربع))?'));
  capture('bedrooms', RegExp(r'([0-9]{1,2})\s*خواب'));
  capture('floor', RegExp(r'طبقه\s*(اول|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم|[0-9]+)(?:\s*و\s*(?:اول|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم|[0-9]+))?'));
  if (RegExp(r'نوساز').hasMatch(text)) result['buildingAge'] = 'نوساز';
  else capture('buildingAge', RegExp(r'([0-9]+)\s*سال\s*(?:ساخت|سن|ه)?'));
  capture('facade', RegExp(r'(?:نمای\s*)?(سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر)'));
  capture('owner', RegExp(r'(?:سازنده|مالک)\s*[:：]?\s*(?:آقای|اقای|خانم)?\s*([آ-یءئ\u200c]{2,24})'));
  capture('ownerPhone', RegExp(r'(09[0-9]{9})'));

  final moneyLabel = RegExp(r'(?:قیمت\s*امضا|قیمت\s*کل|مبلغ\s*ملک|ارزش\s*ملک|قیمت)\s*[:：]?\s*([^\n،؛]{1,50})');
  String? moneyText;
  final moneyContext = moneyLabel.firstMatch(text);
  if (moneyContext != null && !moneyContext.group(0)!.contains('کمیسیون')) {
    moneyText = moneyContext.group(1);
  } else {
    for (final line in text.split(RegExp(r'\n+'))) {
      if (RegExp(r'کمیسیون|شیرینی|همکاری').hasMatch(line)) continue;
      if (RegExp(r'میلیارد|میلیون|هزار').hasMatch(line)) {
        moneyText = line;
        break;
      }
    }
  }
  if (moneyText != null) {
    final amount = parseMoneyPhraseToman(moneyText!);
    if (amount != null) {
      if (RegExp(r'متری|هر\s*متر').hasMatch(moneyText!)) {
        result['pricePerMeter'] = amount.toString();
      } else {
        result['price'] = amount.toString();
      }
    }
  }

  final floorMatch = RegExp(r'طبقه\s*((?:اول|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم|[0-9]+)(?:\s*و\s*(?:اول|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم|[0-9]+))?)').firstMatch(text);
  if (floorMatch != null) result['floor'] = floorMatch.group(1)!.trim();

  int? parseCustomerBudgetToman(String input) {
    final text = _normalizeDigits(input);
    final labelled = RegExp(r'(?:بودجه|تا\s*سقف|حداکثر\s*بودجه|قدرت\s*خرید)\s*[:：]?\s*([^،؛.!؟\n]{1,60})').firstMatch(text);
    if (labelled != null) {
      final amount = parseMoneyPhraseToman(labelled.group(1)!);
      if (amount != null) return amount;
    }
    return parseMoneyPhraseToman(text);
  }

  final locationWords = <String>[
    'اشرفی اصفهانی','۲۲ بهمن','22 بهمن','قبل از کوی جنت','کوی جنت','پونک','همیلا','شهرک هما','هما','جنت‌آباد','جنت آباد','سردار جنگل','شهرک نفت','میرزابابایی','گیشا','باغ فیض','فردوس','شهران','اباذر','کمالی','بنفشه'
  ];
  final foundLocations = <String>[];
  for (final location in locationWords) {
    if (text.contains(location) && !foundLocations.contains(location)) foundLocations.add(location);
  }
  if (foundLocations.isNotEmpty) result['address'] = foundLocations.join('، ');

  if (RegExp(r'(?:فول\s*امکانات|تمام\s*امکانات)').hasMatch(text)) {
    for (final key in ['parking','elevator','storage','balcony']) { result[key] = 'دارد'; }
  }
  for (final entry in <String, String>{'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
    if (RegExp('(?:بدون\\s*' + entry.value + '|' + entry.value + '\\s*(?:ندارد|بدون))').hasMatch(text)) result[entry.key] = 'ندارد';
    else if (RegExp('(?:دارای\\s*' + entry.value + '|' + entry.value + '\\s*دارد)').hasMatch(text)) result[entry.key] = 'دارد';
  }
  if (RegExp(r'بازسازی\s*(?:کامل|شده)|فول\s*بازسازی').hasMatch(text)) result['renovation'] = 'بازسازی کامل';
  return result;
}
