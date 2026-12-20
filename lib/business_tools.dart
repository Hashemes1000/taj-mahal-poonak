import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const Color _toolsBrand = Color(0xFF167C68);
const Color _toolsTiffany = Color(0xFF81D8D0);

String _en(dynamic value) {
  const fa = '۰۱۲۳۴۵۶۷۸۹', ar = '٠١٢٣٤٥٦٧٨٩';
  var s = (value ?? '').toString();
  for (var i = 0; i < 10; i++) { s = s.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i'); }
  return s;
}
int _num(dynamic v) => int.tryParse(_en(v).replaceAll(',', '').replaceAll('٬', '').replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
double _area(dynamic v) => double.tryParse(_en(v).replaceAll(',', '').replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
String _group(int n) {
  final s = n.toString(); final b = StringBuffer();
  for (var i = 0; i < s.length; i++) { if (i > 0 && (s.length - i) % 3 == 0) b.write(','); b.write(s[i]); }
  return b.toString();
}
String _price(int n) => n <= 0 ? 'ثبت نشده' : _group(n) + ' تومان';
String _str(dynamic v) => (v ?? '').toString().trim();
int _ppm(Map<String, dynamic> f) {
  final p = _num(f['price']), a = _area(f['area']);
  return p > 0 && a > 0 ? (p / a).round() : _num(f['pricePerMeter']);
}
String _place(String s) {
  final t = _en(s).replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll('‌', '').replaceAll(RegExp(r'[\\s،,/_-]+'), '');
  const aliases = <String, List<String>>{
    'شهرک نفت': ['شهرکنفت'], 'چهاردیواری': ['چهاردیواری'],
    'شهرک هما': ['شهرکهما'], 'همیلا': ['همیلا'],
    'پونک': ['پونک', 'میرزابابایی'],
    'جنت آباد': ['جنتآباد', 'جنتاباد'],
    'سردار جنگل': ['سردار'], 'گیشا': ['گیشا'],
    'باغ فیض': ['باغفیض'], 'شهران': ['شهران'],
    'اباذر': ['اباذر'], 'سازمان برنامه': ['سازمانبرنامه'],
    'اشرفی اصفهانی': ['اشرفیاصفهانی'], 'کمالی': ['کمالی'], 'بنفشه': ['بنفشه'],
  };
  for (final entry in aliases.entries) {
    if (entry.value.any(t.contains)) return entry.key;
  }
  return '';
}
String _bedrooms(dynamic value) => _en(value).replaceAll(RegExp(r'[^0-9]'), '');
double _areaRatio(double a, double b) => a <= 0 || b <= 0 ? 0 : a / b;

List<Map<String, dynamic>> propertyPriceComparisonSamples(
  Map<String, dynamic> base,
  List<Map<String, dynamic>> files,
) {
  final place = _place(_str(base['address']));
  final baseArea = _area(base['area']);
  final beds = _bedrooms(base['bedrooms']);
  if (place.isEmpty || baseArea <= 0 || beds.isEmpty) return <Map<String, dynamic>>[];
  final baseId = _str(base['recordId']);
  final candidates = files.where((file) {
    final id = _str(file['recordId']);
    final candidateArea = _area(file['area']);
    final ratio = _areaRatio(candidateArea, baseArea);
    return !identical(file, base) &&
      (baseId.isEmpty || id != baseId) &&
      file['archived'] != true &&
      candidateArea > 0 && ratio >= .85 && ratio <= 1.15 &&
      _ppm(file) > 0 &&
      _place(_str(file['address'])) == place &&
      _bedrooms(file['bedrooms']) == beds;
  }).toList();
  candidates.sort((a, b) {
    final areaOrder = (_area(a['area']) - baseArea).abs()
        .compareTo((_area(b['area']) - baseArea).abs());
    if (areaOrder != 0) return areaOrder;
    final ageA = _num(a['buildingAge']), ageB = _num(b['buildingAge']);
    final baseAge = _num(base['buildingAge']);
    if (ageA > 0 && ageB > 0 && baseAge > 0) {
      return (ageA - baseAge).abs().compareTo((ageB - baseAge).abs());
    }
    return 0;
  });
  return candidates;
}

int propertyAskingPricePerMeter(Map<String, dynamic> file) => _ppm(file);
String generatePropertyAdTitle(Map<String, dynamic> file) => _adTitle(file);
String generatePropertyAdBody(Map<String, dynamic> file) => _adBody(file);

String _adTitle(Map<String, dynamic> f, {String style = 'طبیعی و حرفه‌ای'}) {
  final facts = <String>[];
  if (_str(f['address']).isNotEmpty) facts.add(_en(f['address']));
  if (_area(f['area']) > 0) facts.add(_en(f['area']) + ' متر');
  if (_bedrooms(f['bedrooms']).isNotEmpty) facts.add(_bedrooms(f['bedrooms']) + ' خواب');
  final features = _str(f['features']);
  String highlight = '';
  for (final phrase in ['غرق نور', 'ویوی ابدی', 'بدون دیوار مشترک', 'نقشه مهندسی', 'سالن پرده‌خور', 'فول امکانات']) {
    if (features.contains(phrase)) { highlight = phrase; break; }
  }
  if (highlight.isEmpty && _str(f['renovation']).contains('کامل')) highlight = 'فول بازسازی';
  if (style == 'جذاب و کنجکاوی‌برانگیز' && highlight.isNotEmpty) facts.add(highlight);
  return facts.isEmpty ? 'فایل ویژه خرید' : facts.join(' | ');
}
String _adBody(Map<String, dynamic> f, {String style = 'طبیعی و حرفه‌ای'}) {
  final lines = <String>[];
  final intro = <String>[];
  if (_str(f['address']).isNotEmpty) intro.add('در محدوده ' + _en(f['address']));
  if (_area(f['area']) > 0) intro.add('یک واحد ' + _en(f['area']) + ' متری');
  if (_bedrooms(f['bedrooms']).isNotEmpty) intro.add(_bedrooms(f['bedrooms']) + ' خوابه');
  if (intro.isNotEmpty) lines.add(intro.join('، ') + ' برای خرید ارائه شده است.');
  final specs = <String>[];
  if (_str(f['floor']).isNotEmpty && _str(f['floor']) != '0') specs.add('طبقه ' + _en(f['floor']));
  if (_str(f['unitCount']).isNotEmpty && _str(f['unitCount']) != '0') specs.add(_en(f['unitCount']) + ' واحد در هر طبقه');
  if (_str(f['buildingAge']).isNotEmpty && _str(f['buildingAge']) != '0') specs.add(_en(f['buildingAge']) + ' سال ساخت');
  if (_str(f['facade']).isNotEmpty) specs.add('نمای ' + _en(f['facade']));
  if (specs.isNotEmpty) lines.add(specs.join('، ') + '.');
  final amenities = <String>[];
  for (final entry in {'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
    final v = _str(f[entry.key]);
    if (v == 'دارد' || v == 'بله') amenities.add(entry.value);
  }
  if (amenities.isNotEmpty) lines.add('امکانات: ' + amenities.join('، ') + '.');
  if (_str(f['renovation']).isNotEmpty) lines.add('وضعیت بازسازی: ' + _en(f['renovation']) + '.');
  if (_str(f['features']).isNotEmpty) lines.add(_en(f['features']).replaceAll(RegExp(r'[،,؛; ]+$'), '') + '.');
  final total = _num(f['price']), ppm = _ppm(f);
  if (total > 0) lines.add('قیمت کل: ' + _price(total));
  if (ppm > 0) lines.add('قیمت هر متر: ' + _price(ppm));
  if (style == 'رسمی و دقیق') {
    lines.addAll(['', 'جهت دریافت جزئیات و هماهنگی بازدید تماس بگیرید.']);
  } else {
    lines.addAll(['', 'برای دریافت اطلاعات بیشتر و هماهنگی بازدید تماس بگیرید.',
      'با یک تماس، چند فایل مشابه را هم بازدید کنید.']);
  }
  lines.addAll(['', 'اسماعیلی | مشاور تخصصی خرید و فروش منطقه 2 و 5',
    'املاک تاج محل | شعبه پونک، میرزابابایی']);
  return lines.join('\\n');
}
String generatePropertyAdTitle(Map<String, dynamic> file, {String style = 'طبیعی و حرفه‌ای'}) => _adTitle(file, style: style);
String generatePropertyAdBody(Map<String, dynamic> file, {String style = 'طبیعی و حرفه‌ای'}) => _adBody(file, style: style);

class TajMahalBusinessToolsPage extends StatelessWidget {
  final List<Map<String, dynamic>> files;
  final int initialTab;
  const TajMahalBusinessToolsPage({super.key, required this.files, this.initialTab = 0});
  @override
  Widget build(BuildContext context) => DefaultTabController(
    initialIndex: initialTab.clamp(0, 1).toInt(),
    length: 2,
    child: Scaffold(
      appBar: AppBar(title: const Text('ابزارهای هوشمند تاج محل'), bottom: const TabBar(tabs: [
        Tab(icon: Icon(Icons.campaign_outlined), text: 'آگهی‌ساز'),
        Tab(icon: Icon(Icons.analytics_outlined), text: 'قیمت‌یار'),
      ])),
      body: TabBarView(children: [_AdTab(files: files), _PriceTab(files: files)]),
    ),
  );
}

class _AdTab extends StatefulWidget {
  final List<Map<String, dynamic>> files;
  const _AdTab({required this.files});
  @override
  State<_AdTab> createState() => _AdTabState();
}
class _AdTabState extends State<_AdTab> {
  String? selected;
  String adStyle = 'طبیعی و حرفه‌ای';
  final title = TextEditingController(), body = TextEditingController();
  List<Map<String, dynamic>> get records => widget.files.where((f) => f['archived'] != true).toList();
  Map<String, dynamic>? get current {
    final all = records; if (all.isEmpty) return null;
    return all.firstWhere((f) => _str(f['recordId']) == selected, orElse: () => all.first);
  }
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted && records.isNotEmpty) _choose(records.first); });
  }
  @override
  void dispose() { title.dispose(); body.dispose(); super.dispose(); }
  void _choose(Map<String, dynamic> f) {
    setState(() { selected = _str(f['recordId']); title.text = _adTitle(f, style: adStyle); body.text = _adBody(f, style: adStyle); });
  }
  Future<void> _copy(String value, String label) async {
    if (value.trim().isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(label + ' کپی شد.')));
  }
  @override
  Widget build(BuildContext context) {
    final all = records, file = current;
    return ListView(padding: const EdgeInsets.all(14), children: [
      Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('انتخاب فایل از دفتر فایل‌ها', style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        if (all.isEmpty) const Text('هنوز فایل فعالی ثبت نشده است.')
        else DropdownButtonFormField<String>(
          value: file == null ? null : _str(file['recordId']), isExpanded: true,
          decoration: const InputDecoration(labelText: 'فایل موردنظر'),
          items: all.map((f) => DropdownMenuItem(value: _str(f['recordId']),
            child: Text(_en(f['area']) + ' متر | ' + _str(f['address']) + ' | ' + _en(f['price']), maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
          onChanged: (id) { if (id == null) return; _choose(all.firstWhere((f) => _str(f['recordId']) == id)); },
        ),
      ]))),
      const SizedBox(height: 10),
      DropdownButtonFormField<String>(
        value: adStyle,
        decoration: const InputDecoration(labelText: 'سبک نگارش آگهی', border: OutlineInputBorder()),
        items: const [
          DropdownMenuItem(value: 'طبیعی و حرفه‌ای', child: Text('طبیعی و حرفه‌ای')),
          DropdownMenuItem(value: 'جذاب و کنجکاوی‌برانگیز', child: Text('جذاب و کنجکاوی‌برانگیز')),
          DropdownMenuItem(value: 'رسمی و دقیق', child: Text('رسمی و دقیق')),
        ],
        onChanged: (value) {
          if (value == null) return;
          setState(() {
            adStyle = value;
            if (file != null) {
              title.text = _adTitle(file, style: adStyle);
              body.text = _adBody(file, style: adStyle);
            }
          });
        },
      ),
      const SizedBox(height: 10),
      TextField(controller: title, maxLines: 2, decoration: InputDecoration(
        labelText: 'عنوان آگهی', border: const OutlineInputBorder(),
        suffixIcon: IconButton(tooltip: 'کپی عنوان', icon: const Icon(Icons.copy), onPressed: () => _copy(title.text, 'عنوان')))),
      const SizedBox(height: 10),
      TextField(controller: body, minLines: 12, maxLines: 22,
        decoration: const InputDecoration(labelText: 'متن آگهی دیوار', alignLabelWithHint: true, border: OutlineInputBorder())),
      const SizedBox(height: 10),
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: _toolsBrand, foregroundColor: Colors.white, padding: const EdgeInsets.all(14)),
        onPressed: file == null ? null : () => _copy(title.text.trim() + '\n\n' + body.text.trim(), 'متن کامل آگهی'),
        icon: const Icon(Icons.copy_all), label: const Text('کپی کامل آگهی')),
      OutlinedButton.icon(onPressed: file == null ? null : () => _choose(file),
        icon: const Icon(Icons.refresh), label: const Text('بازسازی متن از اطلاعات فایل')),
      Text('متن قابل ویرایش است. قبل از انتشار، قیمت، آدرس و مشخصات را بررسی کن.',
        style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
    ]);
  }
}

class _PriceTab extends StatefulWidget {
  final List<Map<String, dynamic>> files;
  const _PriceTab({required this.files});
  @override
  State<_PriceTab> createState() => _PriceTabState();
}
class _PriceTabState extends State<_PriceTab> {
  String? selected;
  List<Map<String, dynamic>> get records => widget.files.where((f) =>
    f['archived'] != true && _area(f['area']) > 0 && _ppm(f) > 0).toList();
  Map<String, dynamic>? get current {
    final all = records; if (all.isEmpty) return null;
    return all.firstWhere((f) => _str(f['recordId']) == selected, orElse: () => all.first);
  }
  @override
  void initState() { super.initState(); if (records.isNotEmpty) selected = _str(records.first['recordId']); }
  @override
  Widget build(BuildContext context) {
    final all = records, base = current;
    if (base == null) return const Center(child: Padding(
      padding: EdgeInsets.all(24), child: Text('برای تحلیل قیمت، حداقل یک فایل فعال با متراژ و قیمت معتبر لازم است.', textAlign: TextAlign.center)));
    final area = _area(base['area']), beds = _str(base['bedrooms']), place = _place(_str(base['address']));
    final samePlace = all.where((f) => place.isNotEmpty && !identical(f, base) &&
      (_str(base['recordId']).isEmpty || _str(f['recordId']) != _str(base['recordId'])) &&
      f['archived'] != true && _area(f['area']) > 0 && _ppm(f) > 0 &&
      _place(_str(f['address'])) == place).toList();
    final sameBedrooms = beds.isEmpty
      ? <Map<String, dynamic>>[]
      : samePlace.where((f) => _en(_str(f['bedrooms'])) == _en(beds)).toList();
    final comps = propertyPriceComparisonSamples(base, all);
    final close = comps;
    final values = comps.map(_ppm).where((v) => v > 0).toList()..sort();
    final enoughSamples = values.length >= 2;
    final confidence = values.length >= 5 ? 'متوسط؛ ۵ نمونه یا بیشتر' : values.length >= 3 ? 'محدود؛ ۳ تا ۴ نمونه' : values.length == 2 ? 'پایین؛ فقط ۲ نمونه' : 'قابل تعیین نیست';
    final median = !enoughSamples ? 0 : values.length.isOdd ? values[values.length ~/ 2] :
      ((values[values.length ~/ 2 - 1] + values[values.length ~/ 2]) / 2).round();
    final low = values.isEmpty ? 0 : values.first, high = values.isEmpty ? 0 : values.last;
    final estimate = enoughSamples && median > 0 ? (median * area).round() : 0, currentPrice = _num(base['price']);
    final diff = currentPrice - estimate;
    final note = beds.isEmpty
      ? 'تعداد خواب فایل مبنا مشخص نیست؛ برای جلوگیری از مقایسه نامعتبر، برآوردی نمایش داده نمی‌شود'
      : close.length >= 2
        ? 'مقایسه با فایل‌های هم‌محدوده، هم‌تعداد خواب و متراژ با اختلاف حداکثر ۲۰٪'
      : sameBedrooms.length >= 2
        ? 'به‌دلیل کمبود نمونه نزدیک از نظر متراژ، فقط فایل‌های هم‌محدوده و هم‌تعداد خواب مقایسه شده‌اند'
        : sameBedrooms.length == 1
          ? 'فقط یک فایل هم‌محدوده و هم‌تعداد خواب پیدا شد؛ برای برآورد معتبر حداقل ۲ نمونه لازم است'
          : beds.isNotEmpty && samePlace.isNotEmpty
            ? 'در این محدوده فایل هم‌تعداد خواب کافی پیدا نشد؛ فایل با خواب متفاوت مقایسه نشده است'
            : 'نمونه هم‌محله‌ای کافی پیدا نشد؛ برای جلوگیری از مقایسه گمراه‌کننده، برآوردی نمایش داده نمی‌شود';
    return ListView(padding: const EdgeInsets.all(14), children: [
      Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('انتخاب فایل برای تحلیل', style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        DropdownButtonFormField<String>(
          value: _str(base['recordId']), isExpanded: true, decoration: const InputDecoration(labelText: 'فایل مبنا'),
          items: all.map((f) => DropdownMenuItem(value: _str(f['recordId']),
            child: Text(_en(f['area']) + ' متر | ' + _str(f['address']) + ' | ' + _en(f['price']), maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
          onChanged: (id) => setState(() => selected = id)),
        const SizedBox(height: 8),
        Text(_str(base['address']) + ' | ' + _en(base['area']) + ' متر | ' + _en(base['bedrooms']) + ' خواب',
          style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ]))),
      const SizedBox(height: 10),
      Card(color: _toolsTiffany.withOpacity(.22), child: Padding(padding: const EdgeInsets.all(14), child: Column(children: [
        const Align(alignment: Alignment.centerRight, child: Text('خلاصه قیمت فایل‌های مشابه', style: TextStyle(fontWeight: FontWeight.bold))),
        const SizedBox(height: 4),
        Align(alignment: Alignment.centerRight, child: Text(comps.length.toString() + ' فایل مقایسه‌ای | ' + values.length.toString() + ' قیمت معتبر',
          style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant))),
        const SizedBox(height: 10),
        _row('کمترین قیمت هر متر', values.isEmpty ? 'نمونه‌ای نیست' : _price(low)),
        _row('میانه قیمت هر متر', enoughSamples ? _price(median) : 'حداقل ۲ نمونه لازم است', strong: true),
        _row('سطح اطمینان', confidence),
        _row('بیشترین قیمت هر متر', values.isEmpty ? 'نمونه‌ای نیست' : _price(high)),
        const Divider(),
        _row('برآورد کل برای ' + _en(base['area']) + ' متر', enoughSamples ? _price(estimate) : 'داده کافی نیست', strong: true),
        if (currentPrice > 0 && estimate > 0)
          _row('قیمت فایل نسبت به میانه', diff == 0 ? 'برابر' : (diff > 0 ? 'بالاتر ' : 'پایین‌تر ') + _price(diff.abs())),
      ]))),
      Text(note, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      const SizedBox(height: 10),
      const Text('فایل‌های مقایسه‌شده', style: TextStyle(fontWeight: FontWeight.bold)),
      if (comps.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('نمونه قابل اتکایی در همین محدوده ثبت نشده است.'))
      else ...comps.map((f) => Card(child: ListTile(dense: true,
        title: Text(_en(f['area']) + ' متر | ' + _en(f['bedrooms']) + ' خواب | ' + _str(f['address'])),
        subtitle: Text('قیمت کل: ' + _price(_num(f['price']))),
        trailing: Text(_price(_ppm(f)), textAlign: TextAlign.end, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
        onTap: () => setState(() => selected = _str(f['recordId']))))),
      const SizedBox(height: 8),
      Text('این تحلیل فقط از قیمت‌های پیشنهادی فایل‌های ثبت‌شده در برنامه استفاده می‌کند؛ قیمت معامله قطعی یا آمار رسمی بازار نیست. سطح اطمینان با تعداد نمونه‌ها نمایش داده می‌شود و به معنی تضمین صحت قیمت نیست.',
        style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
    ]);
  }
  Widget _row(String label, String value, {bool strong = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(children: [
      Expanded(child: Text(label, style: TextStyle(fontWeight: strong ? FontWeight.w800 : FontWeight.normal))),
      const SizedBox(width: 8),
      Text(value, textAlign: TextAlign.end, style: TextStyle(fontWeight: strong ? FontWeight.w900 : FontWeight.w600)),
    ]));
}
