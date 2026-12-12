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

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> f) {
    final p = money(f['price']);
    if (p <= 0) return [];
    return clients.where((c) => money(c['budget']) >= p).toList();
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'ثبت فایل', 'مشتری‌ها', 'پیگیری‌ها'];
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold))),
      body: busy ? const Center(child: CircularProgressIndicator()) : IndexedStack(index: tab, children: [
        dashboard(),
        records('فایل', files),
        records('مشتری', clients),
        records('پیگیری', tasks),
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
    const Text('تطبیق بر اساس بودجه و قیمت', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
    const Text('فقط قیمت فایل با بودجه مشتری مقایسه می‌شود. منطقه، متراژ، خواب و امکانات در تطبیق دخالت ندارند.'),
    const SizedBox(height: 8),
    ...clients.take(8).map((c) => Card(child: ListTile(
      leading: const Icon(Icons.person_search, color: brand),
      title: Text((c['name'] ?? 'مشتری').toString()),
      subtitle: Text('بودجه: ' + (c['budget'] ?? 'ثبت نشده').toString() + ' | فایل متناسب: ' + clientFiles(c).length.toString()),
      onTap: () => showMatches('فایل‌های متناسب با ' + (c['name'] ?? 'مشتری').toString(), clientFiles(c), true),
    ))),
  ]);

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty) return Center(child: Text('هنوز موردی ثبت نشده است.'));
    return ListView.builder(padding: const EdgeInsets.fromLTRB(12, 12, 12, 90), itemCount: list.length, itemBuilder: (context, i) {
      final r = list[i];
      final title = kind == 'فایل'
        ? ((r['area'] ?? '-') .toString() + ' متر | ' + (r['bedrooms'] ?? '-') .toString() + ' خواب')
        : kind == 'مشتری' ? (r['name'] ?? 'مشتری').toString() : (r['subject'] ?? 'پیگیری').toString();
      final sub = kind == 'فایل'
        ? 'قیمت: ' + (r['price'] ?? '-').toString() + ' | مالک: ' + (r['owner'] ?? '-').toString() + ' | تماس: ' + (r['ownerPhone'] ?? '-').toString()
        : kind == 'مشتری' ? 'بودجه: ' + (r['budget'] ?? '-').toString() + ' | تماس: ' + (r['phone'] ?? '-').toString()
        : (r['date'] ?? '').toString() + ' ' + (r['time'] ?? '').toString() + ' | ' + (r['description'] ?? '').toString();
      final details = kind == 'فایل'
        ? ['قیمت: ${r['price'] ?? '-'}', 'آدرس: ${r['address'] ?? '-'}', 'طبقه: ${r['floor'] ?? '-'} | سن بنا: ${r['buildingAge'] ?? '-'}', 'جهت و نور: ${r['direction'] ?? '-'}', 'پارکینگ: ${r['parking'] ?? '-'} | آسانسور: ${r['elevator'] ?? '-'} | انباری: ${r['storage'] ?? '-'}', 'امکانات: ${r['features'] ?? '-'}', 'توضیحات: ${r['notes'] ?? '-'}', 'مالک: ${r['owner'] ?? '-'} | تماس: ${r['ownerPhone'] ?? '-'}'].join('\\n')
        : kind == 'مشتری' ? ['بودجه: ${r['budget'] ?? '-'}', 'تماس: ${r['phone'] ?? '-'}', 'درخواست: ${r['request'] ?? '-'}', 'توضیحات: ${r['notes'] ?? '-'}'].join('\\n') : sub;
      final paths = List<String>.from(r['media'] ?? []);
      return Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (kind == 'فایل' && paths.any((p) => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(p)))
          SizedBox(height: 125, child: ListView(scrollDirection: Axis.horizontal, children: paths.where((p) => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(p)).map((p) => Padding(padding: const EdgeInsets.only(left: 8), child: Image.file(File(p), width: 150, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image)))).toList())),
        Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        const SizedBox(height: 6), Text(details),
        if (kind == 'فایل') ...paths.where((p) => !RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(p)).map((p) => MediaVideoTile(path: p)),
        Row(children: [
          if (kind == 'فایل') TextButton(onPressed: () => showMatches('مشتری‌های متناسب با این فایل', fileClients(r), false), child: const Text('مشتریان متناسب')),
          const Spacer(),
          PopupMenuButton<String>(onSelected: (v) { if (v == 'edit') edit(kind, old: r, index: i); if (v == 'delete') remove(kind, i); }, itemBuilder: (_) => const [PopupMenuItem(value: 'edit', child: Text('ویرایش')), PopupMenuItem(value: 'delete', child: Text('حذف'))])
        ])
      ])));
    });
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
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingAge','price','deposit','address','propertyType','document','direction','parking','elevator','storage','balcony','heating','cooling','renovation','features','owner','ownerPhone','notes']
    : widget.kind == 'مشتری'
      ? ['name','phone','budget','preferredArea','request','notes']
      : ['subject','person','phone','date','time','description'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه','buildingAge':'سن بنا','price':'قیمت کل','deposit':'قیمت هر متر / توضیحات قیمت',
    'address':'آدرس و محله','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','heating':'گرمایش','cooling':'سرمایش','renovation':'وضعیت بازسازی','features':'امکانات و مشخصات تکمیلی',
    'owner':'نام مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی (صرفاً جهت ثبت اطلاعات)','request':'درخواست مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'date':'تاریخ پیگیری','time':'ساعت پیگیری','description':'شرح پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
  }

  @override
  void dispose() { for (final x in c.values) { x.dispose(); } speech.stop(); recorder.dispose(); super.dispose(); }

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
          if ((status == 'done' || status == 'notListening') && mounted) {
            setState(() => listening = false);
          }
        },
        onError: (error) {
          if (mounted) {
            setState(() => listening = false);
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('خطای تشخیص صدا: ${error.errorMsg}')));
          }
        },
      );
      if (!ok) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار در گوشی فعال نیست یا مجوز میکروفون داده نشده است.')));
        return;
      }
      final availableLocales = await speech.locales();
      var localeId = 'fa_IR';
      for (final locale in availableLocales) {
        final normalized = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (normalized == 'fa_ir' || normalized == 'fa') { localeId = locale.localeId; break; }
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
          if (c.containsKey(voiceTarget)) c[voiceTarget]!.value = TextEditingValue(text: combined, selection: TextSelection.collapsed(offset: combined.length));
          parseVoice(result.recognizedWords);
          if (mounted) setState(() {});
        },
      );
    } catch (error) {
      if (mounted) {
        setState(() => listening = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('شروع ضبط گفتار ممکن نشد: $error')));
      }
    }
  }

  void parseVoice(String s) {
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(s);
      if (m != null && c.containsKey(key)) c[key]!.text = m.group(1) ?? '';
    }
    if (widget.kind == 'فایل') {
      match('area', r'([0-9۰-۹]+)\s*متر');
      match('bedrooms', r'([0-9۰-۹]+)\s*خواب');
      match('floor', r'طبقه\s*([0-9۰-۹]+)');
      match('buildingAge', r'([0-9۰-۹]+)\s*سال');
      match('ownerPhone', r'(09[0-9۰-۹]{9})');
      if (c.containsKey('features')) c['features']!.text = s;
    } else if (widget.kind == 'مشتری') {
      match('phone', r'(09[0-9۰-۹]{9})');
      if (c.containsKey('request')) c['request']!.text = s;
    } else { c['description']!.text = s; }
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
      final xs = await picker.pickMultiImage(imageQuality: 85, limit: 50);
      for (final x in xs) { media.add(await copyToApp(x.path)); }
    } else {
      final x = await picker.pickImage(source: source, imageQuality: 85);
      if (x != null) media.add(await copyToApp(x.path));
    }
    if (mounted) setState(() {});
  }

  Future<void> addVideo() async {
    final x = await picker.pickVideo(source: ImageSource.gallery);
    if (x != null) { media.add(await copyToApp(x.path)); setState(() {}); }
  }

  Future<void> recordVoice() async {
    if (recording) {
      final p = await recorder.stop();
      if (p != null) media.add(await copyToApp(p));
      setState(() => recording = false);
    } else {
      if (!await recorder.hasPermission()) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('مجوز ضبط صدا داده نشد.'))); return; }
      final root = await getApplicationDocumentsDirectory();
      final p = root.path + '/voice_' + DateTime.now().microsecondsSinceEpoch.toString() + '.m4a';
      await recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: p);
      setState(() => recording = true);
    }
  }

  void save() {
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    data['media'] = media;
    data['createdAt'] = widget.old?['createdAt'] ?? DateTime.now().toIso8601String();
    data['updatedAt'] = DateTime.now().toIso8601String();
    Navigator.pop(context, data);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.old == null ? 'ثبت ' + widget.kind : 'ویرایش ' + widget.kind)),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: listening ? Colors.red : brand, padding: const EdgeInsets.all(14)),
        onPressed: voiceInput,
        icon: Icon(listening ? Icons.stop_circle : Icons.mic),
        label: Text(listening ? 'پایان ویس (با زدن این دکمه)' : 'شروع ویس و ورود اطلاعات ملک'),
      ),
      if (listening) const Padding(padding: EdgeInsets.only(top: 8), child: Text('دریافت صدا فعال است؛ برای پایان، خودت دکمه قرمز را بزن.', textAlign: TextAlign.center)),
      if (recognized.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text('متن تشخیص داده‌شده: ' + recognized)),
      const SizedBox(height: 12),
      ...keys.map((k) => Padding(padding: const EdgeInsets.only(bottom: 11), child: TextField(
        controller: c[k],
        keyboardType: ['area','bedrooms','floor','buildingAge','price','deposit','phone','ownerPhone','budget'].contains(k) ? TextInputType.text : TextInputType.text,
        maxLines: ['address','features','notes','request','description','preferredArea'].contains(k) ? 3 : 1,
        decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true),
      ))),
      if (widget.kind == 'فایل') ...[
        const Divider(height: 28),
        const Text('تصاویر و رسانه‌های فایل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.camera), icon: const Icon(Icons.camera_alt), label: const Text('عکس با دوربین')),
          OutlinedButton.icon(onPressed: () => addPhoto(ImageSource.gallery), icon: const Icon(Icons.photo_library), label: const Text('انتخاب عکس')),
          OutlinedButton.icon(onPressed: addVideo, icon: const Icon(Icons.video_library), label: const Text('انتخاب ویدئو')),
          FilledButton.tonalIcon(onPressed: recordVoice, icon: Icon(recording ? Icons.stop : Icons.mic), label: Text(recording ? 'پایان ضبط ویس' : 'ضبط ویس')),
        ]),
        if (media.isNotEmpty) ...[
          const SizedBox(height: 8), Text('فایل‌های پیوست‌شده: ' + media.length.toString()),
          Wrap(spacing: 8, runSpacing: 8, children: media.asMap().entries.map((e) => SizedBox(width: 145, child: Column(children: [
            if (RegExp(r'\.(jpg|jpeg|png|webp|heic)
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  );
}
, caseSensitive: false).hasMatch(e.value)) Image.file(File(e.value), width: 140, height: 100, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image)) else Container(width: 140, height: 100, color: Colors.black12, child: const Icon(Icons.play_circle, size: 42)),
            Text(e.value.split('/').last, maxLines: 1, overflow: TextOverflow.ellipsis), IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => media.removeAt(e.key))),
          ]))).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  );
}

class MediaVideoTile extends StatefulWidget {
  final String path;
  const MediaVideoTile({super.key, required this.path});
  @override
  State<MediaVideoTile> createState() => _MediaVideoTileState();
}
class _MediaVideoTileState extends State<MediaVideoTile> {
  late final VideoPlayerController controller;
  @override
  void initState() {
    super.initState();
    controller = VideoPlayerController.file(File(widget.path))..initialize().then((_) { if (mounted) setState(() {}); });
  }
  @override
  void dispose() { controller.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    if (!controller.value.isInitialized) return const ListTile(leading: Icon(Icons.video_file), title: Text('در حال آماده‌سازی ویدئو'));
    return Column(children: [
      AspectRatio(aspectRatio: controller.value.aspectRatio, child: VideoPlayer(controller)),
      IconButton(onPressed: () { setState(() { controller.value.isPlaying ? controller.pause() : controller.play(); }); }, icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow))
    ]);
  }
}
