import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TajMahalApp());
}

class TajMahalApp extends StatelessWidget {
  const TajMahalApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'تاج محل پونک',
    debugShowCheckedModeBanner: false,
    locale: const Locale('fa'),
    supportedLocales: const [Locale('fa'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: brand),
      scaffoldBackgroundColor: const Color(0xFFF4F7F6),
      appBarTheme: const AppBarTheme(backgroundColor: tiffany, foregroundColor: Color(0xFF163B36), centerTitle: true),
      inputDecorationTheme: InputDecorationTheme(
        filled: true, fillColor: Colors.white,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    home: const MainPage(),
  );
}

int money(dynamic v) {
  var s = (v ?? '').toString();
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < 10; i++) {
    s = s.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }
  s = s.replaceAll('٬', '').replaceAll(',', '').replaceAll('،', ' ');
  final unitPattern = RegExp(r'(\d+(?:\.\d+)?)\s*(میلیارد|میلیون|هزار)');
  var total = 0.0;
  var foundUnit = false;
  for (final m in unitPattern.allMatches(s)) {
    foundUnit = true;
    final n = double.tryParse(m.group(1) ?? '') ?? 0;
    final unit = m.group(2);
    final multiplier = unit == 'میلیارد' ? 1000000000 : unit == 'میلیون' ? 1000000 : 1000;
    total += n * multiplier;
  }
  if (foundUnit) return total.round();
  final digits = s.replaceAll(RegExp(r'[^0-9]'), '');
  return int.tryParse(digits) ?? 0;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> tasks = [];

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(dataKey);
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (_) {}
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(dataKey, jsonEncode({'files': files, 'clients': clients, 'tasks': tasks}));
  }

  List<Map<String, dynamic>> listFor(String kind) => kind == 'فایل' ? files : kind == 'مشتری' ? clients : tasks;

  Future<void> edit(String kind, {Map<String, dynamic>? old, int? index}) async {
    final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => RecordForm(kind: kind, old: old)));
    if (result == null) return;
    final list = listFor(kind);
    setState(() { if (index == null) { list.insert(0, result); } else { list[index] = result; } });
    await persist();
  }

  Future<void> remove(String kind, int index) async {
    setState(() => listFor(kind).removeAt(index));
    await persist();
  }

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> c) {
    final b = money(c['budget']);
    if (b <= 0) return [];
    return files.where((f) { final p = money(f['price']); return p > 0 && p <= b; }).toList();
  }

  List<Map<String, dynamic>> nearClientFiles(Map<String, dynamic> c) {
    final b = money(c['budget']);
    if (b <= 0) return [];
    return files.where((f) { final p = money(f['price']); return p > b && p <= (b * 1.10).round(); }).toList();
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> f) {
    final p = money(f['price']);
    if (p <= 0) return [];
    return clients.where((c) => money(c['budget']) >= p).toList();
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'پیگیری‌ها', 'تطبیق بودجه'];
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold))),
      body: busy ? const Center(child: CircularProgressIndicator()) : IndexedStack(index: tab, children: [
        dashboard(),
        records('فایل', files),
        records('مشتری', clients),
        records('پیگیری', tasks),
        matchingPage(),
      ]),
      floatingActionButton: tab == 0 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: const [
        NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        NavigationDestination(icon: Icon(Icons.event_note), label: 'پیگیری‌ها'),
        NavigationDestination(icon: Icon(Icons.compare_arrows), label: 'تطبیق بودجه'),
      ]),
    );
  }

  Widget dashboard() => ListView(padding: const EdgeInsets.all(16), children: [
    Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: tiffany, borderRadius: BorderRadius.circular(18)), child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('دستیار هوشمند تاج محل', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
      SizedBox(height: 8), Text('مدیریت فایل‌های ملکی، مشتریان و پیگیری‌ها'),
      SizedBox(height: 12), Text('برنامه‌نویس: هاشم اسماعیلی'),
      Text('املاک تاج محل | شعبه پونک، میرزابابایی'),
    ])),
    const SizedBox(height: 14),
    Row(children: [
      Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
      Expanded(child: metric('مشتری‌ها', clients.length, Icons.people)),
      Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.alarm)),
    ]),
    const SizedBox(height: 18),
    Card(child: ListTile(leading: const Icon(Icons.compare_arrows, color: brand), title: const Text('ورود به تطبیق بودجه مشتری و فایل'), subtitle: const Text('بخش مستقل؛ فقط بودجه و قیمت بررسی می‌شوند.'), trailing: const Icon(Icons.chevron_left), onTap: () => setState(() => tab = 4))),
  ]);

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty) return Center(child: Text('هنوز موردی ثبت نشده است.'));
    return ListView.builder(padding: const EdgeInsets.fromLTRB(10, 10, 10, 90), itemCount: list.length, itemBuilder: (context, i) {
      final r = list[i];
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? (r['name'] ?? 'مشتری').toString() : (r['subject'] ?? 'پیگیری').toString();
      final paths = List<String>.from(r['media'] ?? []);
      final photos = kind == 'فایل' ? paths.where((p) => RegExp(r'\.(jpg|jpeg|png|webp|heic)
      final details = kind == 'فایل'
        ? [
            'قیمت: ${r['price'] ?? '-'}',
            'ساختمان: ${r['buildingFloors'] ?? '-'} طبقه | ${r['unitCount'] ?? '-'} واحد',
            'قیمت هر متر: ${r['pricePerMeter'] ?? '-'}',
            'آدرس: ${r['address'] ?? '-'}',
            'سن بنا: ${r['buildingAge'] ?? '-'} | جهت: ${r['direction'] ?? '-'}',
            'پارکینگ: ${r['parking'] ?? '-'} | آسانسور: ${r['elevator'] ?? '-'} | انباری: ${r['storage'] ?? '-'}',
            'امکانات: ${r['features'] ?? '-'}',
            'توضیحات: ${r['description'] ?? r['notes'] ?? '-'}',
            'مالک: ${r['owner'] ?? ''} ${r['ownerSurname'] ?? ''} | تماس: ${r['ownerPhone'] ?? '-'}',
          ].join('\n')
        : kind == 'مشتری'
          ? ['بودجه: ${r['budget'] ?? '-'}', 'تماس: ${r['phone'] ?? '-'}', 'درخواست: ${r['request'] ?? '-'}', 'توضیحات: ${r['notes'] ?? '-'}'].join('\n')
          : ['${r['date'] ?? ''} ${r['time'] ?? ''}', '${r['description'] ?? '-'}'].join('\n');
      return Card(
        margin: const EdgeInsets.only(bottom: 9),
        child: Padding(padding: const EdgeInsets.all(10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (photo != null)
            ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.file(File(photo), width: 68, height: 68, fit: BoxFit.cover, errorBuilder: (_, __, ___) => Container(width: 68, height: 68, color: Colors.black12, child: const Icon(Icons.broken_image))))
          else if (kind == 'فایل')
            Container(width: 68, height: 68, decoration: BoxDecoration(color: tiffany.withOpacity(.35), borderRadius: BorderRadius.circular(8)), child: const Icon(Icons.apartment, color: brand)),
          if (kind == 'فایل') const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
            const SizedBox(height: 5),
            Text(details, style: const TextStyle(fontSize: 12.5, height: 1.5)),
            Row(children: [
              if (kind == 'فایل') TextButton(onPressed: () => showMatches('مشتریان متناسب با این فایل', fileClients(r), false), child: const Text('مشتریان متناسب')),
              const Spacer(),
              PopupMenuButton<String>(onSelected: (v) { if (v == 'edit') edit(kind, old: r, index: i); if (v == 'delete') remove(kind, i); }, itemBuilder: (_) => const [PopupMenuItem(value: 'edit', child: Text('ویرایش')), PopupMenuItem(value: 'delete', child: Text('حذف'))])
            ])
          ]))
        ])),
      );
    });
  }

  Widget matchingPage() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      const Text('تطبیق بودجه مشتری و قیمت فایل', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
      const SizedBox(height: 5),
      const Text('معیار تطبیق فقط بودجه و قیمت است. فایل‌های تا سقف بودجه در «مناسب» و فایل‌های حداکثر ۱۰٪ بالاتر در «نزدیک به بودجه» نمایش داده می‌شوند.'),
      const SizedBox(height: 12),
      const Text('فایل‌های مناسب هر مشتری', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      ...clients.map((c) {
        final exact = clientFiles(c);
        final near = nearClientFiles(c);
        return Card(child: ExpansionTile(
          leading: const Icon(Icons.person_search, color: brand),
          title: Text((c['name'] ?? 'مشتری').toString()),
          subtitle: Text('بودجه: ${c['budget'] ?? '-'} | مناسب: ${exact.length} | نزدیک: ${near.length}'),
          children: [
            if (exact.isEmpty && near.isEmpty) const ListTile(title: Text('فایل متناسبی پیدا نشد.')),
            ...exact.map((f) => ListTile(dense: true, title: Text('${f['area'] ?? '-'} متر | ${f['bedrooms'] ?? '-'} خواب'), subtitle: Text('قیمت: ${f['price'] ?? '-'} | مالک: ${f['owner'] ?? '-'} | ${f['ownerPhone'] ?? '-'}'))),
            ...near.map((f) => ListTile(dense: true, leading: const Icon(Icons.trending_up), title: Text('نزدیک به بودجه: ${f['area'] ?? '-'} متر'), subtitle: Text('قیمت: ${f['price'] ?? '-'} | مالک: ${f['owner'] ?? '-'} | ${f['ownerPhone'] ?? '-'}'))),
          ],
        ));
      }),
      const Divider(height: 28),
      const Text('مشتریان مناسب هر فایل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      ...files.map((f) {
        final exact = fileClients(f);
        return Card(child: ExpansionTile(
          leading: const Icon(Icons.apartment, color: brand),
          title: Text('${f['area'] ?? '-'} متر | ${f['bedrooms'] ?? '-'} خواب'),
          subtitle: Text('قیمت: ${f['price'] ?? '-'} | مشتری مناسب: ${exact.length}'),
          children: exact.isEmpty ? [const ListTile(title: Text('مشتری با بودجه مناسب پیدا نشد.'))] : exact.map((c) => ListTile(dense: true, title: Text((c['name'] ?? 'مشتری').toString()), subtitle: Text('بودجه: ${c['budget'] ?? '-'} | تماس: ${c['phone'] ?? '-'}'))).toList(),
        ));
      }),
    ]);
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب') : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
      )).toList())),
    ]))));
  }
}

class RecordForm extends StatefulWidget {
  final String kind;
  final Map<String, dynamic>? old;
  const RecordForm({super.key, required this.kind, this.old});
  @override
  State<RecordForm> createState() => _RecordFormState();
}

class _RecordFormState extends State<RecordForm> {
  final Map<String, TextEditingController> c = {};
  final List<String> media = [];
  final picker = ImagePicker();
  final speech = stt.SpeechToText();
  final recorder = AudioRecorder();
  bool listening = false;
  bool recording = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','price','pricePerMeter','deposit','address','propertyType','document','direction','parking','elevator','storage','balcony','heating','cooling','renovation','features','description','owner','ownerSurname','ownerPhone','notes']
    : widget.kind == 'مشتری'
      ? ['name','phone','budget','preferredArea','request','notes']
      : ['subject','person','phone','date','time','description'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحدهای ساختمان','buildingAge':'سن بنا','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','deposit':'توضیحات قیمت',
    'address':'آدرس و محله','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','heating':'گرمایش','cooling':'سرمایش','renovation':'وضعیت بازسازی','features':'امکانات و جزئیات گفته‌شده','description':'توضیحات اصلی و مهم ملک',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'date':'تاریخ پیگیری','time':'ساعت پیگیری','description':'شرح پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) restoreDraft();
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  Future<void> restoreDraft() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(draftKey);
    if (raw == null || !mounted) return;
    try {
      final d = jsonDecode(raw) as Map<String, dynamic>;
      for (final k in keys) {
        final value = d[k]?.toString() ?? '';
        if ((c[k]?.text.isEmpty ?? false) && value.isNotEmpty) c[k]!.text = value;
      }
      if (media.isEmpty) media.addAll(List<String>.from(d['media'] ?? []));
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    final p = await SharedPreferences.getInstance();
    final d = <String, dynamic>{for (final k in keys) k: c[k]?.text ?? '', 'media': media};
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    speech.stop();
    recorder.dispose();
    super.dispose();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = c[voiceTarget]?.text.trim() ?? '';
    recognized = '';
    try {
      final ok = await speech.initialize(
        onStatus: (status) {
          if ((status == 'done' || status == 'notListening') && mounted) setState(() => listening = false);
        },
        onError: (error) {
          if (mounted) {
            setState(() => listening = false);
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطای تشخیص صدا: ' + error.errorMsg)));
          }
        },
      );
      if (!ok) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
        return;
      }
      final locales = await speech.locales();
      var localeId = 'fa_IR';
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa_ir' || id == 'fa') { localeId = locale.localeId; break; }
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          if (result.finalResult) {
            voiceBase = [voiceBase, result.recognizedWords].where((x) => x.trim().isNotEmpty).join(' ');
            recognized = '';
          } else {
            recognized = result.recognizedWords;
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          final target = c[voiceTarget];
          if (target != null) {
            target.value = TextEditingValue(text: combined, selection: TextSelection.collapsed(offset: combined.length));
          }
          parseVoice(result.recognizedWords);
          if (mounted) setState(() {});
        },
      );
    } catch (error) {
      if (mounted) {
        setState(() => listening = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('شروع تشخیص گفتار ممکن نشد: ' + error.toString())));
      }
    }
  }

  String _digits(String value) {
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    const ar = '٠١٢٣٤٥٦٧٨٩';
    var out = value;
    for (var i = 0; i < 10; i++) {
      out = out.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
    }
    return out;
  }

  int _persianNumberWords(String text) {
    const values = {
      'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5, 'شش': 6, 'شیش': 6,
      'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10, 'یازده': 11, 'دوازده': 12, 'سیزده': 13,
      'چهارده': 14, 'پانزده': 15, 'شانزده': 16, 'هفده': 17, 'هجده': 18, 'نوزده': 19,
      'بیست': 20, 'سی': 30, 'چهل': 40, 'پنجاه': 50, 'شصت': 60, 'هفتاد': 70, 'هشتاد': 80, 'نود': 90,
      'صد': 100, 'دویست': 200, 'سیصد': 300, 'چهارصد': 400, 'پانصد': 500, 'ششصد': 600,
      'هفتصد': 700, 'هشتصد': 800, 'نهصد': 900,
    };
    var total = 0;
    var current = 0;
    var hasScale = false;
    for (final token in text.replaceAll('و', ' ').split(RegExp(r'\\s+'))) {
      if (values.containsKey(token)) {
        current += values[token]!;
      } else if (token == 'هزار' || token == 'میلیون' || token == 'میلیارد') {
        hasScale = true;
        final scale = token == 'هزار' ? 1000 : token == 'میلیون' ? 1000000 : 1000000000;
        total += (current == 0 ? 1 : current) * scale;
        current = 0;
      }
    }
    return hasScale ? total + current : 0;
  }

  String _amountFromSpeech(String text, {bool perMeter = false}) {
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final unit = RegExp(r'(\d+(?:\.\d+)?)\s*(میلیارد|میلیون|هزار)').allMatches(t).toList();
    if (unit.isNotEmpty) {
      final m = unit.first;
      final n = double.tryParse(m.group(1) ?? '') ?? 0;
      final u = m.group(2);
      final mult = u == 'میلیارد' ? 1000000000 : u == 'میلیون' ? 1000000 : 1000;
      return (n * mult).round().toString();
    }
    final words = _persianNumberWords(text);
    if (words > 0) return words.toString();
    final m = RegExp(r'(?:قیمت|متری|هر متر)?\s*([0-9]{5,})').firstMatch(t);
    return m?.group(1) ?? '';
  }

  String _toman(int value) {
    final raw = value.toString();
    final b = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) b.write(',');
      b.write(raw[i]);
    }
    return '${b.toString()} تومان';
  }

  String _voiceHighlights(String text) {
    final parts = text.split(RegExp(r'[،؛.!؟\n]+')).map((x) => x.trim()).where((x) => x.length > 2).toList();
    const keys = ['پرده خور','پرده‌خور','نور','ویو','ویوی','بازسازی','متریال','کابینت','نقشه','بدون پرتی','پارکینگ','آسانسور','انباری','بالکن','سند','لابی','نگهبان','سرمایش','گرمایش','جنوب','شمال'];
    final chosen = parts.where((p) => keys.any((k) => p.contains(k))).toList();
    return chosen.toSet().join('، ');
  }

  void parseVoice(String s) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null && c.containsKey(key)) c[key]!.text = m.group(1) ?? '';
    }
    if (widget.kind == 'فایل') {
      match('area', r'([0-9]+)\s*متر');
      match('bedrooms', r'([0-9]+)\s*خواب');
      match('floor', r'طبقه\s*([0-9]+)');
      match('buildingFloors', r'([0-9]+)\s*طبقه(?:\s*ساختمان|\s*کل)?');
      match('unitCount', r'([0-9]+)\s*واحد');
      match('buildingAge', r'([0-9]+)\s*سال');
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            c['pricePerMeter']?.text = _toman(n);
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) c['price']?.text = _toman(n * area);
          } else {
            c['price']?.text = _toman(n);
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        final names = owner.group(1)!.trim().split(RegExp(r'\s+'));
        if (names.isNotEmpty) c['owner']?.text = names.first;
        if (names.length > 1) c['ownerSurname']?.text = names.skip(1).join(' ');
      }
      for (final entry in {
        'parking': ['پارکینگ دارد','دارای پارکینگ','پارکینگ'],
        'elevator': ['آسانسور دارد','دارای آسانسور','آسانسور'],
        'storage': ['انباری دارد','دارای انباری','انباری'],
        'balcony': ['بالکن دارد','دارای بالکن','بالکن'],
        'renovation': ['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],
        'direction': ['جنوبی','شمالی','شرقی','غربی'],
      }.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty && c[entry.key] != null) c[entry.key]!.text = found.first;
      }
      final highlights = _voiceHighlights(s);
      if (highlights.isNotEmpty) c['description']?.text = highlights;
    } else if (widget.kind == 'مشتری') {
      match('phone', r'(09[0-9]{9})');
      final budget = _amountFromSpeech(text);
      if (budget.isNotEmpty) c['budget']?.text = _toman(int.tryParse(budget) ?? 0);
      final name = RegExp(r'(?:مشتری|اسمش|نامش)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (name != null) c['name']?.text = name.group(1)!.trim();
    }
  }

  Future<String> copyToApp(String path) async {
    final root = await getApplicationDocumentsDirectory();
    final dir = Directory(root.path + '/taj_mahal_media');
    if (!await dir.exists()) await dir.create(recursive: true);
    final src = File(path);
    final target = dir.path + '/' + DateTime.now().microsecondsSinceEpoch.toString() + '_' + src.uri.pathSegments.last;
    await src.copy(target);
    return target;
  }

  Future<void> addPhoto(ImageSource source) async {
    if (source == ImageSource.gallery) {
      final selected = await picker.pickMultiImage(imageQuality: 85, limit: 50);
      for (final x in selected) { media.add(await copyToApp(x.path)); }
    } else {
      final x = await picker.pickImage(source: source, imageQuality: 85);
      if (x != null) media.add(await copyToApp(x.path));
    }
    if (mounted) setState(() {});
    scheduleDraftSave();
  }

  Future<void> addVideo() async {
    final x = await picker.pickVideo(source: ImageSource.gallery);
    if (x != null) {
      media.add(await copyToApp(x.path));
      if (mounted) setState(() {});
      scheduleDraftSave();
    }
  }

  Future<void> recordVoice() async {
    if (recording) {
      final path = await recorder.stop();
      if (path != null) media.add(await copyToApp(path));
      if (mounted) setState(() => recording = false);
      scheduleDraftSave();
    } else {
      if (!await recorder.hasPermission()) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('مجوز ضبط صدا داده نشد.')));
        return;
      }
      final root = await getApplicationDocumentsDirectory();
      final path = root.path + '/voice_' + DateTime.now().microsecondsSinceEpoch.toString() + '.m4a';
      await recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
      if (mounted) setState(() => recording = true);
    }
  }

  Future<void> save() async {
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    for (final key in ['price','pricePerMeter']) {
      final n = money(data[key]);
      if (n > 0) data[key] = _toman(n);
    }
    data['media'] = media;
    data['createdAt'] = widget.old?['createdAt'] ?? DateTime.now().toIso8601String();
    data['updatedAt'] = DateTime.now().toIso8601String();
    final p = await SharedPreferences.getInstance();
    await p.remove(draftKey);
    if (mounted) Navigator.pop(context, data);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: true,
    onPopInvokedWithResult: (didPop, result) { if (didPop) _saveDraft(); },
    child: Scaffold(
    appBar: AppBar(title: Text(widget.old == null ? 'ثبت ' + widget.kind : 'ویرایش ' + widget.kind)),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: listening ? Colors.red : brand, padding: const EdgeInsets.all(14)),
        onPressed: voiceInput,
        icon: Icon(listening ? Icons.stop_circle : Icons.mic),
        label: Text(listening ? 'پایان ویس' : 'شروع ویس و ورود اطلاعات'),
      ),
      if (listening) const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text('برای پایان، دکمه قرمز را بزن.', textAlign: TextAlign.center),
      ),
      if (recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),
      const SizedBox(height: 12),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: TextField(
          controller: c[k],
          maxLines: ['address','features','notes','request','description','preferredArea'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true),
          onChanged: (_) => scheduleDraftSave(),
          onSubmitted: (value) {
            if (['price','pricePerMeter','budget'].contains(k)) {
              final n = money(value);
              if (n > 0) { c[k]!.text = _toman(n); scheduleDraftSave(); }
            }
          },
        ),
      )),
      if (widget.kind == 'فایل') ...[
        const Divider(height: 28),
        const Text('تصاویر و رسانه‌های فایل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.camera), icon: const Icon(Icons.camera_alt), label: const Text('عکس با دوربین')),
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.gallery), icon: const Icon(Icons.photo_library), label: const Text('انتخاب چند عکس')),
          OutlinedButton.icon(onPressed: addVideo, icon: const Icon(Icons.video_library), label: const Text('انتخاب ویدئو')),
          FilledButton.tonalIcon(onPressed: recordVoice, icon: Icon(recording ? Icons.stop : Icons.mic), label: Text(recording ? 'پایان ضبط ویس' : 'ضبط ویس')),
        ]),
        if (media.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('فایل‌های پیوست‌شده: ' + media.length.toString()),
          Wrap(spacing: 8, runSpacing: 8, children: media.asMap().entries.map((e) {
            final isImage = RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(e.value);
            return SizedBox(width: 145, child: Column(children: [
              if (isImage)
                Image.file(File(e.value), width: 140, height: 100, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.broken_image))
              else
                Container(width: 140, height: 100, color: Colors.black12,
                  child: const Icon(Icons.play_circle, size: 42)),
              Text(e.value.split('/').last, maxLines: 1, overflow: TextOverflow.ellipsis),
              IconButton(icon: const Icon(Icons.close), onPressed: () { setState(() => media.removeAt(e.key)); scheduleDraftSave(); }),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}

, caseSensitive: false).hasMatch(p)).toList() : <String>[];
      final photo = photos.isNotEmpty ? photos.first : null;
      final details = kind == 'فایل'
        ? [
            'قیمت: ${r['price'] ?? '-'}',
            'ساختمان: ${r['buildingFloors'] ?? '-'} طبقه | ${r['unitCount'] ?? '-'} واحد',
            'قیمت هر متر: ${r['pricePerMeter'] ?? '-'}',
            'آدرس: ${r['address'] ?? '-'}',
            'سن بنا: ${r['buildingAge'] ?? '-'} | جهت: ${r['direction'] ?? '-'}',
            'پارکینگ: ${r['parking'] ?? '-'} | آسانسور: ${r['elevator'] ?? '-'} | انباری: ${r['storage'] ?? '-'}',
            'امکانات: ${r['features'] ?? '-'}',
            'توضیحات: ${r['description'] ?? r['notes'] ?? '-'}',
            'مالک: ${r['owner'] ?? ''} ${r['ownerSurname'] ?? ''} | تماس: ${r['ownerPhone'] ?? '-'}',
          ].join('\n')
        : kind == 'مشتری'
          ? ['بودجه: ${r['budget'] ?? '-'}', 'تماس: ${r['phone'] ?? '-'}', 'درخواست: ${r['request'] ?? '-'}', 'توضیحات: ${r['notes'] ?? '-'}'].join('\n')
          : ['${r['date'] ?? ''} ${r['time'] ?? ''}', '${r['description'] ?? '-'}'].join('\n');
      return Card(
        margin: const EdgeInsets.only(bottom: 9),
        child: Padding(padding: const EdgeInsets.all(10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (photo != null)
            ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.file(File(photo), width: 68, height: 68, fit: BoxFit.cover, errorBuilder: (_, __, ___) => Container(width: 68, height: 68, color: Colors.black12, child: const Icon(Icons.broken_image))))
          else if (kind == 'فایل')
            Container(width: 68, height: 68, decoration: BoxDecoration(color: tiffany.withOpacity(.35), borderRadius: BorderRadius.circular(8)), child: const Icon(Icons.apartment, color: brand)),
          if (kind == 'فایل') const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
            const SizedBox(height: 5),
            Text(details, style: const TextStyle(fontSize: 12.5, height: 1.5)),
            Row(children: [
              if (kind == 'فایل') TextButton(onPressed: () => showMatches('مشتریان متناسب با این فایل', fileClients(r), false), child: const Text('مشتریان متناسب')),
              const Spacer(),
              PopupMenuButton<String>(onSelected: (v) { if (v == 'edit') edit(kind, old: r, index: i); if (v == 'delete') remove(kind, i); }, itemBuilder: (_) => const [PopupMenuItem(value: 'edit', child: Text('ویرایش')), PopupMenuItem(value: 'delete', child: Text('حذف'))])
            ])
          ]))
        ])),
      );
    });
  }

  Widget matchingPage() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      const Text('تطبیق بودجه مشتری و قیمت فایل', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
      const SizedBox(height: 5),
      const Text('معیار تطبیق فقط بودجه و قیمت است. فایل‌های تا سقف بودجه در «مناسب» و فایل‌های حداکثر ۱۰٪ بالاتر در «نزدیک به بودجه» نمایش داده می‌شوند.'),
      const SizedBox(height: 12),
      const Text('فایل‌های مناسب هر مشتری', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      ...clients.map((c) {
        final exact = clientFiles(c);
        final near = nearClientFiles(c);
        return Card(child: ExpansionTile(
          leading: const Icon(Icons.person_search, color: brand),
          title: Text((c['name'] ?? 'مشتری').toString()),
          subtitle: Text('بودجه: ${c['budget'] ?? '-'} | مناسب: ${exact.length} | نزدیک: ${near.length}'),
          children: [
            if (exact.isEmpty && near.isEmpty) const ListTile(title: Text('فایل متناسبی پیدا نشد.')),
            ...exact.map((f) => ListTile(dense: true, title: Text('${f['area'] ?? '-'} متر | ${f['bedrooms'] ?? '-'} خواب'), subtitle: Text('قیمت: ${f['price'] ?? '-'} | مالک: ${f['owner'] ?? '-'} | ${f['ownerPhone'] ?? '-'}'))),
            ...near.map((f) => ListTile(dense: true, leading: const Icon(Icons.trending_up), title: Text('نزدیک به بودجه: ${f['area'] ?? '-'} متر'), subtitle: Text('قیمت: ${f['price'] ?? '-'} | مالک: ${f['owner'] ?? '-'} | ${f['ownerPhone'] ?? '-'}'))),
          ],
        ));
      }),
      const Divider(height: 28),
      const Text('مشتریان مناسب هر فایل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      ...files.map((f) {
        final exact = fileClients(f);
        return Card(child: ExpansionTile(
          leading: const Icon(Icons.apartment, color: brand),
          title: Text('${f['area'] ?? '-'} متر | ${f['bedrooms'] ?? '-'} خواب'),
          subtitle: Text('قیمت: ${f['price'] ?? '-'} | مشتری مناسب: ${exact.length}'),
          children: exact.isEmpty ? [const ListTile(title: Text('مشتری با بودجه مناسب پیدا نشد.'))] : exact.map((c) => ListTile(dense: true, title: Text((c['name'] ?? 'مشتری').toString()), subtitle: Text('بودجه: ${c['budget'] ?? '-'} | تماس: ${c['phone'] ?? '-'}'))).toList(),
        ));
      }),
    ]);
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب') : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
      )).toList())),
    ]))));
  }
}

class RecordForm extends StatefulWidget {
  final String kind;
  final Map<String, dynamic>? old;
  const RecordForm({super.key, required this.kind, this.old});
  @override
  State<RecordForm> createState() => _RecordFormState();
}

class _RecordFormState extends State<RecordForm> {
  final Map<String, TextEditingController> c = {};
  final List<String> media = [];
  final picker = ImagePicker();
  final speech = stt.SpeechToText();
  final recorder = AudioRecorder();
  bool listening = false;
  bool recording = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','price','pricePerMeter','deposit','address','propertyType','document','direction','parking','elevator','storage','balcony','heating','cooling','renovation','features','description','owner','ownerSurname','ownerPhone','notes']
    : widget.kind == 'مشتری'
      ? ['name','phone','budget','preferredArea','request','notes']
      : ['subject','person','phone','date','time','description'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحدهای ساختمان','buildingAge':'سن بنا','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','deposit':'توضیحات قیمت',
    'address':'آدرس و محله','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','heating':'گرمایش','cooling':'سرمایش','renovation':'وضعیت بازسازی','features':'امکانات و جزئیات گفته‌شده','description':'توضیحات اصلی و مهم ملک',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'date':'تاریخ پیگیری','time':'ساعت پیگیری','description':'شرح پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) restoreDraft();
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  Future<void> restoreDraft() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(draftKey);
    if (raw == null || !mounted) return;
    try {
      final d = jsonDecode(raw) as Map<String, dynamic>;
      for (final k in keys) {
        final value = d[k]?.toString() ?? '';
        if ((c[k]?.text.isEmpty ?? false) && value.isNotEmpty) c[k]!.text = value;
      }
      if (media.isEmpty) media.addAll(List<String>.from(d['media'] ?? []));
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    final p = await SharedPreferences.getInstance();
    final d = <String, dynamic>{for (final k in keys) k: c[k]?.text ?? '', 'media': media};
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    speech.stop();
    recorder.dispose();
    super.dispose();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = c[voiceTarget]?.text.trim() ?? '';
    recognized = '';
    try {
      final ok = await speech.initialize(
        onStatus: (status) {
          if ((status == 'done' || status == 'notListening') && mounted) setState(() => listening = false);
        },
        onError: (error) {
          if (mounted) {
            setState(() => listening = false);
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطای تشخیص صدا: ' + error.errorMsg)));
          }
        },
      );
      if (!ok) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
        return;
      }
      final locales = await speech.locales();
      var localeId = 'fa_IR';
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa_ir' || id == 'fa') { localeId = locale.localeId; break; }
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          if (result.finalResult) {
            voiceBase = [voiceBase, result.recognizedWords].where((x) => x.trim().isNotEmpty).join(' ');
            recognized = '';
          } else {
            recognized = result.recognizedWords;
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          final target = c[voiceTarget];
          if (target != null) {
            target.value = TextEditingValue(text: combined, selection: TextSelection.collapsed(offset: combined.length));
          }
          parseVoice(result.recognizedWords);
          if (mounted) setState(() {});
        },
      );
    } catch (error) {
      if (mounted) {
        setState(() => listening = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('شروع تشخیص گفتار ممکن نشد: ' + error.toString())));
      }
    }
  }

  String _digits(String value) {
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    const ar = '٠١٢٣٤٥٦٧٨٩';
    var out = value;
    for (var i = 0; i < 10; i++) {
      out = out.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
    }
    return out;
  }

  String _amountFromSpeech(String text, {bool perMeter = false}) {
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final unit = RegExp(r'(\d+(?:\.\d+)?)\s*(میلیارد|میلیون|هزار)').allMatches(t).toList();
    if (unit.isNotEmpty) {
      final m = unit.first;
      final n = double.tryParse(m.group(1) ?? '') ?? 0;
      final u = m.group(2);
      final mult = u == 'میلیارد' ? 1000000000 : u == 'میلیون' ? 1000000 : 1000;
      return (n * mult).round().toString();
    }
    final m = RegExp(r'(?:قیمت|متری|هر متر)?\s*([0-9]{5,})').firstMatch(t);
    return m?.group(1) ?? '';
  }

  String _toman(int value) {
    final raw = value.toString();
    final b = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) b.write(',');
      b.write(raw[i]);
    }
    return '${b.toString()} تومان';
  }

  String _voiceHighlights(String text) {
    final parts = text.split(RegExp(r'[،؛.!؟\n]+')).map((x) => x.trim()).where((x) => x.length > 2).toList();
    const keys = ['پرده خور','پرده‌خور','نور','ویو','ویوی','بازسازی','متریال','کابینت','نقشه','بدون پرتی','پارکینگ','آسانسور','انباری','بالکن','سند','لابی','نگهبان','سرمایش','گرمایش','جنوب','شمال'];
    final chosen = parts.where((p) => keys.any((k) => p.contains(k))).toList();
    return chosen.toSet().join('، ');
  }

  void parseVoice(String s) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null && c.containsKey(key)) c[key]!.text = m.group(1) ?? '';
    }
    if (widget.kind == 'فایل') {
      match('area', r'([0-9]+)\s*متر');
      match('bedrooms', r'([0-9]+)\s*خواب');
      match('floor', r'طبقه\s*([0-9]+)');
      match('buildingFloors', r'([0-9]+)\s*طبقه(?:\s*ساختمان|\s*کل)?');
      match('unitCount', r'([0-9]+)\s*واحد');
      match('buildingAge', r'([0-9]+)\s*سال');
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            c['pricePerMeter']?.text = _toman(n);
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) c['price']?.text = _toman(n * area);
          } else {
            c['price']?.text = _toman(n);
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        final names = owner.group(1)!.trim().split(RegExp(r'\s+'));
        if (names.isNotEmpty) c['owner']?.text = names.first;
        if (names.length > 1) c['ownerSurname']?.text = names.skip(1).join(' ');
      }
      for (final entry in {
        'parking': ['پارکینگ دارد','دارای پارکینگ','پارکینگ'],
        'elevator': ['آسانسور دارد','دارای آسانسور','آسانسور'],
        'storage': ['انباری دارد','دارای انباری','انباری'],
        'balcony': ['بالکن دارد','دارای بالکن','بالکن'],
        'renovation': ['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],
        'direction': ['جنوبی','شمالی','شرقی','غربی'],
      }.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty && c[entry.key] != null) c[entry.key]!.text = found.first;
      }
      final highlights = _voiceHighlights(s);
      if (highlights.isNotEmpty) c['description']?.text = highlights;
    } else if (widget.kind == 'مشتری') {
      match('phone', r'(09[0-9]{9})');
      final budget = _amountFromSpeech(text);
      if (budget.isNotEmpty) c['budget']?.text = _toman(int.tryParse(budget) ?? 0);
      final name = RegExp(r'(?:مشتری|اسمش|نامش)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (name != null) c['name']?.text = name.group(1)!.trim();
    }
  }

  Future<String> copyToApp(String path) async {
    final root = await getApplicationDocumentsDirectory();
    final dir = Directory(root.path + '/taj_mahal_media');
    if (!await dir.exists()) await dir.create(recursive: true);
    final src = File(path);
    final target = dir.path + '/' + DateTime.now().microsecondsSinceEpoch.toString() + '_' + src.uri.pathSegments.last;
    await src.copy(target);
    return target;
  }

  Future<void> addPhoto(ImageSource source) async {
    if (source == ImageSource.gallery) {
      final selected = await picker.pickMultiImage(imageQuality: 85, limit: 50);
      for (final x in selected) { media.add(await copyToApp(x.path)); }
    } else {
      final x = await picker.pickImage(source: source, imageQuality: 85);
      if (x != null) media.add(await copyToApp(x.path));
    }
    if (mounted) setState(() {});
  }

  Future<void> addVideo() async {
    final x = await picker.pickVideo(source: ImageSource.gallery);
    if (x != null) {
      media.add(await copyToApp(x.path));
      if (mounted) setState(() {});
    }
  }

  Future<void> recordVoice() async {
    if (recording) {
      final path = await recorder.stop();
      if (path != null) media.add(await copyToApp(path));
      if (mounted) setState(() => recording = false);
    } else {
      if (!await recorder.hasPermission()) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('مجوز ضبط صدا داده نشد.')));
        return;
      }
      final root = await getApplicationDocumentsDirectory();
      final path = root.path + '/voice_' + DateTime.now().microsecondsSinceEpoch.toString() + '.m4a';
      await recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
      if (mounted) setState(() => recording = true);
    }
  }

  Future<void> save() async {
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    for (final key in ['price','pricePerMeter']) {
      final n = money(data[key]);
      if (n > 0) data[key] = _toman(n);
    }
    data['media'] = media;
    data['createdAt'] = widget.old?['createdAt'] ?? DateTime.now().toIso8601String();
    data['updatedAt'] = DateTime.now().toIso8601String();
    final p = await SharedPreferences.getInstance();
    await p.remove(draftKey);
    if (mounted) Navigator.pop(context, data);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: true,
    onPopInvokedWithResult: (didPop, result) { if (didPop) _saveDraft(); },
    child: Scaffold(
    appBar: AppBar(title: Text(widget.old == null ? 'ثبت ' + widget.kind : 'ویرایش ' + widget.kind)),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: listening ? Colors.red : brand, padding: const EdgeInsets.all(14)),
        onPressed: voiceInput,
        icon: Icon(listening ? Icons.stop_circle : Icons.mic),
        label: Text(listening ? 'پایان ویس' : 'شروع ویس و ورود اطلاعات'),
      ),
      if (listening) const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text('برای پایان، دکمه قرمز را بزن.', textAlign: TextAlign.center),
      ),
      if (recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),
      const SizedBox(height: 12),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: TextField(
          controller: c[k],
          maxLines: ['address','features','notes','request','description','preferredArea'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true),
          onChanged: (_) => scheduleDraftSave(),
          onSubmitted: (value) {
            if (['price','pricePerMeter','budget'].contains(k)) {
              final n = money(value);
              if (n > 0) { c[k]!.text = _toman(n); scheduleDraftSave(); }
            }
          },
        ),
      )),
      if (widget.kind == 'فایل') ...[
        const Divider(height: 28),
        const Text('تصاویر و رسانه‌های فایل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.camera), icon: const Icon(Icons.camera_alt), label: const Text('عکس با دوربین')),
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.gallery), icon: const Icon(Icons.photo_library), label: const Text('انتخاب چند عکس')),
          OutlinedButton.icon(onPressed: addVideo, icon: const Icon(Icons.video_library), label: const Text('انتخاب ویدئو')),
          FilledButton.tonalIcon(onPressed: recordVoice, icon: Icon(recording ? Icons.stop : Icons.mic), label: Text(recording ? 'پایان ضبط ویس' : 'ضبط ویس')),
        ]),
        if (media.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('فایل‌های پیوست‌شده: ' + media.length.toString()),
          Wrap(spacing: 8, runSpacing: 8, children: media.asMap().entries.map((e) {
            final isImage = RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(e.value);
            return SizedBox(width: 145, child: Column(children: [
              if (isImage)
                Image.file(File(e.value), width: 140, height: 100, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.broken_image))
              else
                Container(width: 140, height: 100, color: Colors.black12,
                  child: const Icon(Icons.play_circle, size: 42)),
              Text(e.value.split('/').last, maxLines: 1, overflow: TextOverflow.ellipsis),
              IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => media.removeAt(e.key))),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}

