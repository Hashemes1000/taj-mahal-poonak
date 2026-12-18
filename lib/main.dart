import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'smart_file_parser.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:shamsi_date/shamsi_date.dart';
import 'package:url_launcher/url_launcher.dart';
import 'backup_streaming.dart';

const MethodChannel _backupStorageChannel = MethodChannel('taj_mahal/backup');
final FlutterLocalNotificationsPlugin _clientNotifications = FlutterLocalNotificationsPlugin();
const AndroidNotificationDetails _clientReminderDetails = AndroidNotificationDetails(
  'taj_mahal_client_followups', 'یادآوری پیگیری مشتریان',
  channelDescription: 'یادآوری خودکار برای پیگیری مشتریان ثبت‌شده',
  importance: Importance.max, priority: Priority.high, ticker: 'پیگیری مشتری',
);
int _clientReminderId(String recordId) {
  var hash = 0;
  for (final unit in recordId.codeUnits) { hash = (hash * 31 + unit) & 0x7fffffff; }
  return hash == 0 ? 1 : hash;
}
Future<void> _initializeClientNotifications() async {
  const settings = InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher'));
  await _clientNotifications.initialize(settings);
  final android = _clientNotifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  await android?.requestNotificationsPermission();
}
Future<void> _scheduleClientReminder(Map<String, dynamic> client) async {
  final id = (client['recordId'] ?? '').toString();
  if (id.isEmpty) return;
  final created = DateTime.tryParse((client['createdAt'] ?? '').toString()) ?? DateTime.now();
  final firstReminder = created.add(const Duration(hours: 2));
  final scheduled = firstReminder.isBefore(DateTime.now()) ? DateTime.now().add(const Duration(minutes: 1)) : firstReminder;
  await _clientNotifications.zonedSchedule(
    _clientReminderId(id), 'یادآوری پیگیری مشتری',
    'مشتری ${(client['name'] ?? '').toString().trim()} را پیگیری کن.',
    tz.TZDateTime.from(scheduled, tz.local),
    const NotificationDetails(android: _clientReminderDetails),
    androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
    matchDateTimeComponents: DateTimeComponents.time,
    payload: id,
  );
}
Future<void> _cancelClientReminder(Map<String, dynamic> client) async {
  final id = (client['recordId'] ?? '').toString();
  if (id.isNotEmpty) await _clientNotifications.cancel(_clientReminderId(id));
}

String? extractSpokenFullName(String input) {
  final text = input
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[،؛,:：]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  const stops = r'بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه|است|هست|میباشد|می‌باشد|برای|با|در|از|تا|سقف|متراژ|متر|خواب|میلیارد|میلیون|تومان';
  const token = r'[آ-یءئ\u200c]{2,24}';
  final trailingNameParts = '(?:\\s+(?!(?:$stops)(?:\\s|\$))$token){0,2}';
  final titled = RegExp(
    '(?:خانم|آقای|اقای|آقا)\\s*($token$trailingNameParts)',
  ).firstMatch(text);
  final explicit = RegExp(
    '(?:اسمش|نامش|نام\\s*مشتری|اسم\\s*مشتری|نام\\s*و\\s*نام\\s*خانوادگی)\\s*($token$trailingNameParts)',
  ).firstMatch(text);
  final match = titled ?? explicit;
  if (match != null) return match.group(1)?.trim();

  // Fallback for dictation such as «مشتری جدید علی رضایی، خرید ۳۷ میلیارد».
  final prefix = RegExp(r'(?:مشتری\s*جدید|ثبت\s*مشتری|نام\s*مشتری)\s*').firstMatch(text);
  if (prefix != null) {
    final tail = text.substring(prefix.end);
    final stop = RegExp(r'(?:بودجه|خرید|فروش|تلفن|شماره|محدوده|محله|میلیارد|میلیون|تومان|\d)').firstMatch(tail);
    final candidate = (stop == null ? tail : tail.substring(0, stop.start)).trim();
    final parts = candidate.split(RegExp(r'\s+')).where((part) => part.isNotEmpty).take(3).toList();
    if (parts.length >= 2) return parts.join(' ');
  }
  return null;
}

int? extractCustomerBudgetToman(String input) {
  final amount = parseMoneyPhraseToman(
    input.replaceAll('ي', 'ی').replaceAll('ك', 'ک'),
  );
  return amount != null && amount > 0 ? amount : null;
}

String formatCustomerBudgetToman(int amount) {
  if (amount <= 0) return '';
  if (amount % 1000000000 == 0) return '${amount ~/ 1000000000} میلیارد تومان';
  if (amount % 1000000 == 0) return '${amount ~/ 1000000} میلیون تومان';
  return '${amount} تومان';
}

String customerNameFromContactTitle(String title) {
  var value = title
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[،؛,:：]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  const numberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
  value = value.replaceAll(
    RegExp(r'(?:بودجه|تا\s*سقف|قدرت\s*خرید)?\s*(?:[0-9۰-۹٠-٩]+|'+numberWords+r'(?:\s*و\s*(?:[0-9۰-۹٠-٩]+|'+numberWords+r'))?)\s*(?:میلیارد|میلیون|هزار)(?:\s*تومان)?'),
    ' ',
  );
  value = value.replaceAll(RegExp(r'(?:^|\s)(?:خرید|مشتری|مشتری\s*جدید|خریدار|بودجه|تومان)(?=\s|$)'), ' ');
  value = value.replaceAll(RegExp(r'^[\s\-–—_]+|[\s\-–—_]+(String input) {
  final text = input.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  if (!RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)').hasMatch(text)) return null;
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:طلایی|نزدیک\s*معامله)').hasMatch(text)) return 'طلایی';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:قرمز|داغ)').hasMatch(text)) return 'قرمز';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:زرد|گرم)').hasMatch(text)) return 'زرد';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:خاکستری|سرد)').hasMatch(text)) return 'خاکستری';
  return null;
}

String? phoneContactCategory(String name) {
  final normalized = name
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[\u200c\s]+'), ' ')
      .trim();
  if (normalized.contains('مالک')) return 'مالک';
  if (normalized.contains('خرید')) return 'مشتری';
  return null;
}

const Map<String, int> _spokenPersianNumbers = <String, int>{
  'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5,
  'شش': 6, 'شیش': 6, 'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10,
  'یازده': 11, 'دوازده': 12, 'سیزده': 13, 'چهارده': 14,
  'پانزده': 15, 'شانزده': 16, 'هفده': 17, 'هجده': 18,
  'هیجده': 18, 'نوزده': 19, 'بیست': 20, 'سی': 30, 'چهل': 40,
  'پنجاه': 50, 'شصت': 60, 'هفتاد': 70, 'هشتاد': 80, 'نود': 90,
  'صد': 100, 'دویست': 200, 'سیصد': 300, 'چهارصد': 400,
  'پانصد': 500, 'ششصد': 600, 'هفتصد': 700, 'هشتصد': 800,
  'نهصد': 900,
};

int _spokenNumberValue(String token) {
  final digits = token.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  final normalizedDigits = digits
      .replaceAll('۰','0').replaceAll('۱','1').replaceAll('۲','2')
      .replaceAll('۳','3').replaceAll('۴','4').replaceAll('۵','5')
      .replaceAll('۶','6').replaceAll('۷','7').replaceAll('۸','8')
      .replaceAll('۹','9').replaceAll('٠','0').replaceAll('١','1')
      .replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7')
      .replaceAll('٨','8').replaceAll('٩','9');
  return int.tryParse(normalizedDigits) ?? _spokenPersianNumbers[digits] ?? 0;
}

/// Converts spoken Persian money into Toman. A remainder after "میلیارد"
/// without an explicit unit is interpreted as millions (e.g. 47 billion + 500
/// means 47.5 billion), matching common real-estate speech.
int spokenAmountToman(String input) {
  final normalized = input
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll('٬', ' ').replaceAll(',', ' ')
      .replaceAll('،', ' ').replaceAll('و', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final tokens = normalized.split(' ').where((x) => x.isNotEmpty).toList();
  var total = 0;
  var current = 0;
  var lastScale = 0;
  var foundScale = false;
  for (final token in tokens) {
    final number = _spokenNumberValue(token);
    if (number > 0) {
      current += number;
      continue;
    }
    if (token == 'میلیارد' || token == 'میلیون' || token == 'هزار') {
      final scale = token == 'میلیارد'
          ? 1000000000
          : token == 'میلیون' ? 1000000 : 1000;
      total += (current == 0 ? 1 : current) * scale;
      current = 0;
      lastScale = scale;
      foundScale = true;
    }
  }
  if (current > 0) {
    total += current * (lastScale == 1000000000 ? 1000000 : 1);
  }
  if (foundScale) return total;
  return _spokenNumberValue(normalized);
}

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';
final ValueNotifier<bool> darkMode = ValueNotifier<bool>(false);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Tehran'));
  await _initializeClientNotifications();
  final prefs = await SharedPreferences.getInstance();
  darkMode.value = prefs.getBool('taj_dark_mode') ?? false;
  runApp(const TajMahalApp());
}

class TajMahalApp extends StatelessWidget {
  const TajMahalApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: darkMode,
    builder: (context, isDark, _) => MaterialApp(
      title: 'تاج محل پونک',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa'),
      supportedLocales: const [Locale('fa'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: Brightness.light),
        scaffoldBackgroundColor: const Color(0xFFD2E0D7),
        textTheme: ThemeData.light().textTheme.apply(bodyColor: const Color(0xFF18332D), displayColor: const Color(0xFF18332D)),
        primaryTextTheme: ThemeData.light().primaryTextTheme.apply(bodyColor: const Color(0xFF163B36), displayColor: const Color(0xFF163B36)),
        iconTheme: const IconThemeData(color: Color(0xFF24483F)),
        appBarTheme: const AppBarTheme(backgroundColor: tiffany, foregroundColor: Color(0xFF163B36), centerTitle: true),
        cardTheme: CardThemeData(color: Colors.white, surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFFB7C9BE)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: Colors.white, hintStyle: const TextStyle(color: Color(0xFF687B73)), labelStyle: const TextStyle(color: Color(0xFF36564C)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
      ),
      darkTheme: ThemeData(
        useMaterial3: true, brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF75B9A6), brightness: Brightness.dark).copyWith(
          surface: const Color(0xFF293832), onSurface: const Color(0xFFF1F5F2),
          onSurfaceVariant: const Color(0xFFC1D0C8), surfaceContainerHighest: const Color(0xFF43564F),
        ),
        scaffoldBackgroundColor: const Color(0xFF344640),
        textTheme: ThemeData.dark().textTheme.apply(bodyColor: const Color(0xFFF1F5F2), displayColor: const Color(0xFFF1F5F2)),
        primaryTextTheme: ThemeData.dark().primaryTextTheme.apply(bodyColor: Colors.white, displayColor: Colors.white),
        iconTheme: const IconThemeData(color: Color(0xFFD7E8E0)),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF40574E), foregroundColor: Colors.white, centerTitle: true),
        cardTheme: CardThemeData(color: const Color(0xFF43564F), surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFF60776C)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: const Color(0xFF293832), hintStyle: const TextStyle(color: Color(0xFFB6C7BE)), labelStyle: const TextStyle(color: Color(0xFFD4E3DC)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
        dividerColor: const Color(0xFF60776C),
      ),
      home: const MainPage(),
    ),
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

// Customer-first matching: accept files within 5 billion toman below
// or above the customer's budget. Location, area and features are not filters.
const int clientBudgetMatchRangeToman = 3000000000;

String _normalizeAreaName(String value) => value
    .replaceAll('ي', 'ی')
    .replaceAll('ك', 'ک')
    .replaceAll('آ', 'ا')
    .replaceAll(RegExp(r'[\s‌ـ\-]+'), '');

String fileNeighborhoodLabel(dynamic rawAddress) {
  final address = (rawAddress ?? '').toString().trim();
  final normalized = _normalizeAreaName(address);
  const known = <String>[
    'سازمان برنامه شمالی', 'جنت‌آباد شمالی', 'جنت‌آباد جنوبی',
    'جنت‌آباد مرکزی', 'چهار دیواری', 'سردار جنگل', 'شهرک نفت',
    'شهرک هما', 'باغ فیض', 'سازمان برنامه', 'اباذر', 'شهر زیبا',
    'شهران', 'فردوس', 'همیلا', 'پونک', 'میرزابابایی', 'گیشا',
  ];
  for (final name in known) {
    if (normalized.contains(_normalizeAreaName(name))) return name;
  }
  final firstPart = address.split(RegExp(r'[،,؛]')).first.trim();
  return firstPart.isEmpty ? address : firstPart;
}

Color? fileCardColor(String rawAddress) {
  final address = _normalizeAreaName(rawAddress);
  if (address.contains('نفت') || address.contains('چهاردیواری')) {
    return const Color(0xFFE67E22);
  }
  if (['شهرکهما', 'همیلا', 'پونک'].any(address.contains)) {
    return const Color(0xFFE5BD55);
  }
  if (address.contains('جنتاباد') &&
      ['شمالی', 'جنوبی', 'مرکزی'].any(address.contains)) {
    return const Color(0xFF287A50);
  }
  return null;
}

String fileCardAmenities(Map<String, dynamic> record) {
  const labels = <String, String>{
    'parking': 'پارکینگ',
    'elevator': 'آسانسور',
    'storage': 'انباری',
    'balcony': 'بالکن',
  };
  final available = labels.entries
      .where((entry) => (record[entry.key] ?? '').toString().trim() == 'دارد')
      .map((entry) => entry.value)
      .toList();
  return available.isEmpty ? 'امکانات ثبت نشده' : available.join(' | ');
}

String mergeFileAddress(dynamic address, dynamic legacyDetails) {
  final main = (address ?? '').toString().trim();
  final details = (legacyDetails ?? '').toString().trim();
  if (details.isEmpty) return main;
  if (main.isEmpty) return details;
  if (_normalizeAreaName(main).contains(_normalizeAreaName(details))) return main;
  return '$main، $details';
}

int clientBudgetDifference(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return 0x7fffffffffffffff;
  return (totalPrice - budget).abs();
}

bool matchesClientBudgetRecords(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return false;
  return (totalPrice - budget).abs() <= clientBudgetMatchRangeToman;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  static const MethodChannel _contactChannel = MethodChannel('taj_mahal/contacts');
  static const EventChannel _contactEvents = EventChannel('taj_mahal/contacts/events');
  StreamSubscription<dynamic>? _contactSubscription;
  bool _contactWatcherStarted = false;
  bool _dailyBackupInProgress = false;
  bool _matchingCacheReady = false;
  final Map<String, List<String>> _matchingFileIdsByClient = <String, List<String>>{};
  final Map<String, List<String>> _matchingClientIdsByFile = <String, List<String>>{};
  final Map<String, Map<String, dynamic>> _matchingFilesById = <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _matchingClientsById = <String, Map<String, dynamic>>{};

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Do not re-query the entire Android address book on every app resume.
      // Contact import runs once after the initial data load.
      _archiveExpiredFiles();
    }
  }

  Future<void> _startContactWatcher() async {
    if (_contactWatcherStarted) return;
    _contactWatcherStarted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      // This timestamp is set once on first activation. Android queries only
      // contacts changed after it; it never imports the existing address book.
      var activation = prefs.getInt('taj_contacts_activation_ms');
      if (activation == null) {
        activation = DateTime.now().millisecondsSinceEpoch;
        await prefs.setInt('taj_contacts_activation_ms', activation);
      }
      _contactSubscription ??= _contactEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is List) _importContactRows(event);
        },
        onError: (Object error) => debugPrint('Contact watcher error: $error'),
      );
      final rows = await _contactChannel.invokeListMethod<dynamic>(
        'startWatchingContacts',
        <String, dynamic>{'since': activation},
      ) ?? <dynamic>[];
      await _importContactRows(rows);
    } catch (e) {
      debugPrint('Contact watcher start failed: $e');
      _contactWatcherStarted = false;
    }
  }

  Future<void> _importContactRows(List<dynamic> rows) async {
    if (rows.isEmpty || !mounted) return;
    var changed = false;
    final knownPhones = <String>{};
    for (final record in <Map<String, dynamic>>[...clients, ...owners]) {
      final value = (record['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '');
      if (value.length >= 7) knownPhones.add(value);
    }
    for (final rawContact in rows) {
      if (rawContact is! Map) continue;
      final phone = (rawContact['phone'] ?? '').toString().trim();
      final normalized = phone.replaceAll(RegExp(r'[^0-9+]'), '');
      if (normalized.length < 7 || !knownPhones.add(normalized)) continue;
      final contactTitle = (rawContact['name'] ?? '').toString().trim();
      final category = phoneContactCategory(contactTitle);
      if (category == null) continue; // Ignore rental and unrelated contacts.
      final customerName = customerNameFromContactTitle(contactTitle);
      final parsedBudget = category == 'مشتری'
          ? extractCustomerBudgetToman(contactTitle)
          : null;
      final now = DateTime.now().toIso8601String();
      final contactRecord = <String, dynamic>{
        'name': customerName.isNotEmpty ? customerName : contactTitle,
        'phone': phone,
        if (parsedBudget != null) 'budget': formatCustomerBudgetToman(parsedBudget),
        'sourceContactId': (rawContact['contactId'] ?? '').toString(),
        'recordId': 'contact_$normalized',
        'createdAt': now,
        'updatedAt': now,
        'media': <String>[],
      };
      _logDailyActivity('مخاطب جدید از گوشی وارد شد', '$name | تماس: $phone | دسته: $category', category: 'مخاطبین');
      if (category == 'مالک') {
        owners.insert(0, contactRecord);
      } else {
        contactRecord['grade'] = 'خاکستری';
        contactRecord['isDraft'] = true;
        contactRecord['draftSource'] = 'phone_contact';
        clients.insert(0, contactRecord);
        await _scheduleClientReminder(contactRecord);
      }
      changed = true;
    }
    if (changed) {
      await persist();
      if (mounted) setState(() {});
    }
  }

  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> owners = [];
  List<Map<String, dynamic>> dailyLogs = [];
  List<Map<String, dynamic>> tasks = [];
  String fileSearch = '';
  String fileNeighborhood = 'همه محله‌ها';
  String fileBedrooms = 'همه خواب‌ها';
  String fileDateFilter = 'همه تاریخ‌ها';
  String fileSort = 'جدیدترین';
  String fileMinArea = '';
  String fileMaxArea = '';
  String fileMinPrice = '';
  String fileMaxPrice = '';
  String fileFloor = '';
  String fileYear = '';
  String fileParking = 'همه';
  String fileElevator = 'همه';
  String fileStorage = 'همه';
  String fileBalcony = 'همه';
  bool showTaskHistory = false;
  bool showArchivedFiles = false;
  final TextEditingController fileSearchController = TextEditingController();

  Future<void> _callPhone(String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (!await launchUrl(uri)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن شماره‌گیر ممکن نشد.')));
      }
    } catch (error) {
      debugPrint('Taj Mahal call action failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('شماره‌گیر گوشی در دسترس نیست.')));
    }
  }

  Future<void> toggleTheme() async {
    darkMode.value = !darkMode.value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('taj_dark_mode', darkMode.value);
  }

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); load(); }

  @override
  void dispose() {
    _contactSubscription?.cancel();
    fileSearchController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(dataKey);
    final rawFilters = p.getString('taj_file_filters_v1');
    if (rawFilters != null) {
      try {
        final saved = jsonDecode(rawFilters) as Map<String, dynamic>;
        fileSearch = (saved['search'] ?? '').toString();
        fileSearchController.text = fileSearch;
        fileNeighborhood = (saved['neighborhood'] ?? 'همه محله‌ها').toString();
        fileBedrooms = (saved['bedrooms'] ?? 'همه خواب‌ها').toString();
        fileDateFilter = (saved['dateFilter'] ?? 'همه تاریخ‌ها').toString();
        fileSort = (saved['sort'] ?? 'جدیدترین').toString();
        fileMinArea = (saved['minArea'] ?? '').toString();
        fileMaxArea = (saved['maxArea'] ?? '').toString();
        fileMinPrice = (saved['minPrice'] ?? '').toString();
        fileMaxPrice = (saved['maxPrice'] ?? '').toString();
        fileFloor = (saved['floor'] ?? '').toString();
        fileYear = (saved['year'] ?? '').toString();
        fileParking = (saved['parking'] ?? 'همه').toString();
        fileElevator = (saved['elevator'] ?? 'همه').toString();
        fileStorage = (saved['storage'] ?? 'همه').toString();
        fileBalcony = (saved['balcony'] ?? 'همه').toString();
      } catch (error) {
        debugPrint('Taj Mahal file filters restore failed: $error');
      }
    }
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        owners = (d['owners'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        dailyLogs = (d['dailyLogs'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (error) {
        debugPrint('Taj Mahal data loading failed: $error');
      }
    }
    await _archiveExpiredFiles();
    if (mounted) setState(() => busy = false);
    await _startContactWatcher();
  }

  Future<void> _archiveExpiredFiles() async {
    final now = DateTime.now();
    var changed = false;
    for (final file in files) {
      if (file['archived'] == true) continue;
      final createdAt = DateTime.tryParse((file['createdAt'] ?? '').toString());
      if (createdAt == null) continue;
      if (now.difference(createdAt).inDays >= 60) {
        file['archived'] = true;
        file['archivedAt'] = now.toIso8601String();
        _logDailyActivity('فایل به‌صورت خودکار بایگانی شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
        changed = true;
      }
    }
    if (!changed) return;
    _matchingCacheReady = false;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> restoreArchivedFile(Map<String, dynamic> file) async {
    file['archived'] = false;
    file.remove('archivedAt');
    _logDailyActivity('فایل از بایگانی بازگردانده شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
    _refreshMatchingForFile(file);
    await persist();
    if (mounted) setState(() {});
  }

  void _logDailyActivity(String title, String detail, {String category = 'فعالیت'}) {
    final now = DateTime.now();
    dailyLogs.insert(0, <String, dynamic>{
      'recordId': 'activity_${now.microsecondsSinceEpoch}',
      'date': _jalaliTodayKey(),
      'createdAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
      'text': detail.trim().isEmpty ? title : '$title\n$detail',
      'category': category,
      'isAutomatic': true,
    });
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    final encoded = jsonEncode({'files': files, 'clients': clients, 'owners': owners, 'dailyLogs': dailyLogs, 'tasks': tasks});
    final written = await p.setString(dataKey, encoded);
    if (!written) throw StateError('حافظه گوشی ذخیره اطلاعات را تأیید نکرد.');
    final readBack = p.getString(dataKey);
    if (readBack != encoded) {
      throw StateError('بررسی دوباره اطلاعات ذخیره‌شده با اطلاعات اصلی یکسان نیست.');
    }
    // Keep the interactive save path short. The full daily snapshot is written
    // asynchronously so large media collections cannot block the filing screen.
    unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
      debugPrint('Automatic local backup failed: $error');
    }));
  }

  // Write the existing v1 JSON backup format incrementally. Media bytes are
  // base64-encoded in chunks so a large photo/video collection is never loaded
  // into one giant in-memory Map<String, String>.
  Future<void> _writeBackupFile(File target) async {
    // Snapshot record metadata so the exported database and media paths belong
    // to one consistent point in time while files are streamed to disk.
    final fileSnapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final clientSnapshot = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final ownerSnapshot = owners.map((item) => Map<String, dynamic>.from(item)).toList();
    final dailyLogSnapshot = dailyLogs.map((item) => Map<String, dynamic>.from(item)).toList();
    final taskSnapshot = tasks.map((item) => Map<String, dynamic>.from(item)).toList();
    final mediaPaths = <String>{};
    for (final record in <Map<String, dynamic>>[...fileSnapshot, ...clientSnapshot, ...ownerSnapshot, ...taskSnapshot]) {
      for (final rawPath in List<String>.from(record['media'] ?? const [])) {
        final path = rawPath.trim();
        if (path.isNotEmpty) mediaPaths.add(path);
      }
    }

    final temp = File('${target.path}.partial_${DateTime.now().microsecondsSinceEpoch}');
    final sink = temp.openWrite();
    try {
      sink.write('{"format":"taj-mahal-poonak-backup","version":1,');
      sink.write('"createdAt":');
      sink.write(jsonEncode(DateTime.now().toIso8601String()));
      sink.write(',"data":');
      sink.write(jsonEncode({'files': fileSnapshot, 'clients': clientSnapshot, 'owners': ownerSnapshot, 'dailyLogs': dailyLogSnapshot, 'tasks': taskSnapshot}));
      sink.write(',"media":{');

      var first = true;
      for (final path in mediaPaths) {
        final mediaFile = File(path);
        if (!await mediaFile.exists()) {
          throw FileSystemException('رسانه ثبت‌شده پیدا نشد؛ پشتیبان کامل ساخته نشد.', path);
        }
        if (!first) sink.write(',');
        first = false;
        sink.write(jsonEncode(path));
        sink.write(':"');
        final encoder = base64.encoder.startChunkedConversion(
          StringConversionSink.fromStringSink(sink),
        );
        await for (final chunk in mediaFile.openRead()) {
          encoder.add(chunk);
        }
        encoder.close();
        sink.write('"');
      }
      sink.write('}}');
      await sink.flush();
      await sink.close();

      final check = await temp.open();
      try {
        final length = await check.length();
        if (length < 80) throw const FormatException('فایل پشتیبان خروجی ناقص است.');
        final header = await check.read(48);
        await check.setPosition(length - 2);
        final tail = await check.read(2);
        final headerText = utf8.decode(header, allowMalformed: true);
        final tailText = utf8.decode(tail, allowMalformed: true);
        if (!headerText.contains('taj-mahal-poonak-backup') || tailText != '}}') {
          throw const FormatException('بررسی سلامت فایل پشتیبان خروجی ناموفق بود.');
        }
      } finally {
        await check.close();
      }

      // Preserve the previous backup until the complete replacement is ready.
      File? previous;
      if (await target.exists()) {
        previous = File('${target.path}.previous_${DateTime.now().microsecondsSinceEpoch}');
        await target.rename(previous.path);
      }
      try {
        await temp.rename(target.path);
        if (previous != null && await previous.exists()) await previous.delete();
      } catch (_) {
        if (previous != null && await previous.exists() && !await target.exists()) {
          await previous.rename(target.path);
        }
        rethrow;
      }
    } catch (_) {
      await sink.close();
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  Future<void> _writeDailyLocalBackup() async {
    if (_dailyBackupInProgress) return;
    _dailyBackupInProgress = true;
    try {
      final root = await getApplicationDocumentsDirectory();
      final dir = Directory('${root.path}/taj_mahal_backups');
      if (!await dir.exists()) await dir.create(recursive: true);
      final now = tz.TZDateTime.now(tz.local);
      final day = Jalali.fromDateTime(now);
      final name = 'backup_${day.year}_${day.month.toString().padLeft(2, '0')}_${day.day.toString().padLeft(2, '0')}.json';
      await _writeBackupFile(File('${dir.path}/$name'));
    } finally {
      _dailyBackupInProgress = false;
    }
  }

  Future<void> exportBackup() async {
    File? stagedBackup;
    try {
      final now = DateTime.now();
      final fileName = 'taj_mahal_backup_${now.year}_${now.month}_${now.day}.json';
      // Build and verify the complete backup inside app-private temporary storage
      // before opening Android's document picker. This keeps incomplete exports
      // away from the destination selected by the user.
      final tempDir = await getTemporaryDirectory();
      stagedBackup = File('${tempDir.path}/$fileName');
      await _writeBackupFile(stagedBackup);

      final uri = await _backupStorageChannel.invokeMethod<String>(
        'createBackupDocument',
        <String, dynamic>{'fileName': fileName},
      );
      if (uri == null || uri.isEmpty) return;

      final copiedBytes = await _backupStorageChannel.invokeMethod<int>(
        'copyBackupToUri',
        <String, dynamic>{'sourcePath': stagedBackup.path, 'uri': uri},
      );
      final expectedBytes = await stagedBackup.length();
      if (copiedBytes == null || copiedBytes != expectedBytes) {
        throw StateError('تطبیق حجم فایل پشتیبان با مقصد ناموفق بود.');
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('نسخه پشتیبان کامل ذخیره شد.'),
        duration: Duration(seconds: 5),
      ));
    } catch (error, stack) {
      debugPrint('Backup export failed: $error\\n$stack');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ساخت نسخه پشتیبان ناموفق بود: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (stagedBackup != null) {
        try {
          if (await stagedBackup.exists()) await stagedBackup.delete();
        } catch (cleanupError) {
          debugPrint('Backup staging cleanup failed: $cleanupError');
        }
      }
    }
  }

  Future<void> importBackup() async {
    String? restoredMediaDir;
    var progressDialogShown = false;
    try {
      final picked = await FilePicker.platform.pickFiles(
        // Android document providers can report large JSON backups as octet-stream
        // and dim or hide them when a strict JSON MIME filter is applied. Let the
        // user select the backup, then validate its contents in the restore isolate.
        type: FileType.any,
        withData: false,
      );
      if (picked == null || picked.files.isEmpty) return;
      final backupPath = picked.files.single.path;
      if (backupPath == null || backupPath.isEmpty) {
        throw StateError('مسیر فایل پشتیبان در دسترس نیست؛ فایل را ابتدا در حافظه گوشی ذخیره کن.');
      }

      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
              SizedBox(width: 16),
              Expanded(child: Text('در حال بررسی و بازیابی نسخه پشتیبان...\nلطفاً برنامه را نبند.')),
            ],
          ),
        ),
      );
      progressDialogShown = true;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final root = await getApplicationDocumentsDirectory();
      // Parsing the large JSON and extracting base64 media happens in a worker
      // isolate. The current live records remain untouched until all files have
      // been restored and the new database payload has been verified.
      final restored = await compute(restoreBackupSnapshot, <String, dynamic>{
        'backupPath': backupPath,
        'rootPath': root.path,
      });
      restoredMediaDir = restored['mediaDirPath'] as String;
      final nextFiles = List<Map<String, dynamic>>.from(restored['files'] as List);
      final nextClients = List<Map<String, dynamic>>.from(restored['clients'] as List);
      final nextOwners = List<Map<String, dynamic>>.from(restored['owners'] as List);
      final nextDailyLogs = List<Map<String, dynamic>>.from(restored['dailyLogs'] as List);
      final nextTasks = List<Map<String, dynamic>>.from(restored['tasks'] as List);
      final encoded = jsonEncode({
        'files': nextFiles,
        'clients': nextClients,
        'owners': nextOwners,
        'dailyLogs': nextDailyLogs,
        'tasks': nextTasks,
      });

      final prefs = await SharedPreferences.getInstance();
      final previousStoredData = prefs.getString(dataKey);
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        // Roll back the persisted database if verification fails.
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        throw StateError('بررسی اطلاعات بازیابی‌شده ناموفق بود؛ اطلاعات قبلی حفظ شد.');
      }

      if (mounted) {
        setState(() {
          files = nextFiles;
          clients = nextClients;
          owners = nextOwners;
          dailyLogs = nextDailyLogs;
          tasks = nextTasks;
          _matchingCacheReady = false;
          _matchingFileIdsByClient.clear();
          _matchingClientIdsByFile.clear();
          _matchingFilesById.clear();
          _matchingClientsById.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی انجام شد؛ ${nextFiles.length} فایل، ${nextClients.length} مشتری و ${restored['mediaCount']} رسانه.'),
          duration: const Duration(seconds: 6),
        ));
      }
    } catch (error, stack) {
      debugPrint('Backup restore failed: $error\n$stack');
      if (restoredMediaDir != null) {
        try {
          final directory = Directory(restoredMediaDir);
          if (await directory.exists()) await directory.delete(recursive: true);
        } catch (cleanupError) {
          debugPrint('Restore staging cleanup failed: $cleanupError');
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی ناموفق بود؛ اطلاعات قبلی دست‌نخورده ماند. علت: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (progressDialogShown && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }

  Future<void> _saveFileFilters() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('taj_file_filters_v1', jsonEncode({
      'search': fileSearch, 'neighborhood': fileNeighborhood, 'bedrooms': fileBedrooms,
      'dateFilter': fileDateFilter, 'sort': fileSort, 'minArea': fileMinArea,
      'maxArea': fileMaxArea, 'minPrice': fileMinPrice, 'maxPrice': fileMaxPrice,
      'floor': fileFloor, 'year': fileYear, 'parking': fileParking,
      'elevator': fileElevator, 'storage': fileStorage, 'balcony': fileBalcony,
    }));
  }

  List<Map<String, dynamic>> listFor(String kind) {
    switch (kind) {
      case 'فایل': return files;
      case 'مشتری': return clients;
      case 'پیگیری': return tasks;
      default: throw ArgumentError.value(kind, 'kind', 'نوع پرونده نامعتبر است');
    }
  }

  Future<void> edit(String kind, {Map<String, dynamic>? old, int? index}) async {
    // Never let an unknown or mismatched form silently fall through into tasks.
    if (!const ['فایل', 'مشتری', 'پیگیری'].contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'نوع فرم نامعتبر است');
    }
    final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => RecordForm(kind: kind, old: old)));
    if (result == null) return;
    final savedKind = result['_recordKind'];
    if (savedKind != null && savedKind != kind) {
      throw StateError('نوع فرم ذخیره‌شده با بخش مقصد یکسان نیست: $savedKind / $kind');
    }
    final list = listFor(kind);
    final previousRecords = List<Map<String, dynamic>>.from(list);
    final previousDailyLogs = List<Map<String, dynamic>>.from(dailyLogs);
    if (kind == 'فایل') {
      // Commit file records to the dedicated files collection and verify the
      // SharedPreferences write before showing the new card in the UI.
      final previousFiles = files;
      final nextFiles = List<Map<String, dynamic>>.from(files);
      if (index == null) {
        nextFiles.insert(0, Map<String, dynamic>.from(result));
      } else {
        final safeIndex = nextFiles.indexWhere((item) => identical(item, old));
        final targetIndex = safeIndex >= 0 ? safeIndex : index;
        if (targetIndex < 0 || targetIndex >= nextFiles.length) {
          throw RangeError('فایل برای ویرایش در دفتر فایل‌ها پیدا نشد.');
        }
        nextFiles[targetIndex] = Map<String, dynamic>.from(result);
      }
      files = nextFiles;
      _refreshMatchingForFile(result);
      try {
        await persist();
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(dataKey);
        final decoded = saved == null ? <String, dynamic>{} : jsonDecode(saved) as Map<String, dynamic>;
        final savedFiles = (decoded['files'] as List? ?? []);
        final expectedRecordId = (result['recordId'] ?? '').toString();
        final confirmed = expectedRecordId.isNotEmpty && savedFiles.any((item) {
          if (item is! Map) return false;
          return (item['recordId'] ?? '').toString() == expectedRecordId;
        });
        if (!confirmed) throw StateError('تأیید ذخیره فایل در حافظه گوشی انجام نشد.');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('فایل با موفقیت در دفتر فایل‌ها ذخیره شد.'),
            duration: Duration(seconds: 3),
          ));
        }
      } catch (error) {
        files = previousFiles;
        debugPrint('Taj Mahal file save failed: $error');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('ذخیره فایل انجام نشد: $error'),
            duration: const Duration(seconds: 6),
          ));
        }
        return;
      }
    } else {
      setState(() { if (index == null) { list.insert(0, result); } else { list[index] = result; } });
    }
    if (kind == 'مشتری' && old != null) {
      result.remove('isDraft'); result.remove('draftSource'); result.remove('sourceContactId');
      const rank = {'خاکستری': 0, 'زرد': 1, 'قرمز': 2, 'طلایی': 3};
      final before = rank[(old['grade'] ?? 'خاکستری').toString()] ?? 0;
      final after = rank[(result['grade'] ?? 'خاکستری').toString()] ?? 0;
      if (after > before) {
        final now = DateTime.now();
        final date = _jalaliTodayKey();
        tasks.insert(0, {
          'subject': 'پیگیری مشتری ارتقایافته: ${result['name'] ?? ''}',
          'type': 'تماس', 'person': 'مشتری', 'phone': result['phone'] ?? '',
          'date': date, 'time': '', 'completed': false,
          'description': 'درجه مشتری از ${old['grade'] ?? 'خاکستری'} به ${result['grade']} تغییر کرد؛ تماس و پیگیری انجام شود.',
          'createdAt': now.toIso8601String(),
        });
      }
    }
    if (kind == 'مشتری') _refreshMatchingForClient(result);
    // ثبت مشتری و فایل فقط در آمار خانه انجام می‌شود؛ دفترچه روزانه
    // مخصوص رویدادهای عملیاتی و نتیجه پیگیری‌هاست.
    if (kind == 'پیگیری') {
      final activityTitle = 'پیگیری ${old == null ? 'ثبت شد' : 'ویرایش شد'}';
      final activityDetail = '${result['subject'] ?? 'پیگیری'} | ${result['type'] ?? ''} | ${result['date'] ?? ''} ${result['time'] ?? ''}';
      _logDailyActivity(activityTitle, activityDetail, category: 'پیگیری');
    }
    try {
      // Persist the record before scheduling optional notifications. A failure
      // in Android notification APIs must never prevent a customer from saving.
      await persist();
      final prefs = await SharedPreferences.getInstance();
      final rawSaved = prefs.getString(dataKey);
      if (rawSaved == null) throw StateError('اطلاعات در حافظه گوشی پیدا نشد.');
      final decoded = jsonDecode(rawSaved) as Map<String, dynamic>;
      final collectionName = kind == 'مشتری' ? 'clients' : kind == 'پیگیری' ? 'tasks' : 'files';
      final savedRecords = (decoded[collectionName] as List? ?? const []);
      final expectedId = (result['recordId'] ?? '').toString();
      final confirmed = expectedId.isNotEmpty && savedRecords.any((item) =>
        item is Map && (item['recordId'] ?? '').toString() == expectedId);
      if (!confirmed) throw StateError('تأیید ذخیره اطلاعات در حافظه گوشی انجام نشد.');
    } catch (error) {
      if (kind != 'فایل') {
        list
          ..clear()
          ..addAll(previousRecords);
        dailyLogs
          ..clear()
          ..addAll(previousDailyLogs);
      }
      debugPrint('Taj Mahal $kind save failed: $error');
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ذخیره $kind انجام نشد: $error'),
          duration: const Duration(seconds: 6),
        ));
      }
      return;
    }
    if (kind == 'مشتری' && index == null) {
      try {
        await _scheduleClientReminder(result);
      } catch (error) {
        // Keep the saved customer even if Android refuses to schedule a reminder.
        debugPrint('Customer reminder scheduling failed after save: $error');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('مشتری ذخیره شد؛ اما تنظیم اعلان یادآوری ناموفق بود.'),
          ));
        }
      }
    }
  }

  Future<void> moveTaskToTomorrow(Map<String, dynamic> task) async {
    final tomorrow = Jalali.fromDateTime(tz.TZDateTime.now(tz.local)).addDays(1);
    task['date'] = '${tomorrow.year.toString().padLeft(4,'0')}-${tomorrow.month.toString().padLeft(2,'0')}-${tomorrow.day.toString().padLeft(2,'0')}';
    task['completed'] = false;
    _logDailyActivity('پیگیری به فردا منتقل شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('پیگیری به فهرست فردا منتقل شد.'),
      ));
    }
  }

  Future<void> remove(String kind, int index) async {
    final list = listFor(kind);
    if (index < 0 || index >= list.length) return;
    final removed = list[index];
    if (kind == 'مشتری') await _cancelClientReminder(removed);
    if (_matchingCacheReady && kind == 'فایل') {
      final key = _matchKey(removed);
      _matchingFilesById.remove(key);
      _matchingClientIdsByFile.remove(key);
      for (final ids in _matchingFileIdsByClient.values) {
        ids.remove(key);
      }
    } else if (_matchingCacheReady && kind == 'مشتری') {
      final key = _matchKey(removed);
      _matchingClientsById.remove(key);
      _matchingFileIdsByClient.remove(key);
      for (final ids in _matchingClientIdsByFile.values) {
        ids.remove(key);
      }
    }
    setState(() => list.removeAt(index));
    final removedTitle = kind == 'فایل'
        ? '${removed['area'] ?? '-'} متر | ${removed['address'] ?? ''}'
        : kind == 'مشتری' ? '${removed['name'] ?? 'مشتری'} | ${removed['phone'] ?? '-'}'
        : '${removed['subject'] ?? 'پیگیری'}';
    _logDailyActivity('${kind} حذف شد', removedTitle, category: 'حذف');
    await persist();
  }

  // تنها معیار تطبیق: اختلاف قیمت کل فایل با بودجه مشتری حداکثر ۳ میلیارد.
  bool _matchesClientBudget(Map<String, dynamic> client, Map<String, dynamic> file) =>
      matchesClientBudgetRecords(client, file);

  String _matchKey(Map<String, dynamic> record) {
    final id = (record['recordId'] ?? '').toString().trim();
    return id.isNotEmpty ? id : 'legacy_${identityHashCode(record)}';
  }

  void _ensureMatchingCache() {
    if (_matchingCacheReady) return;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    for (final file in files.where((item) => item['archived'] != true)) {
      _matchingFilesById[_matchKey(file)] = file;
    }
    for (final client in clients.where((item) => item['isDraft'] != true)) {
      final clientKey = _matchKey(client);
      _matchingClientsById[clientKey] = client;
      final matchedFileIds = <String>[];
      for (final entry in _matchingFilesById.entries) {
        if (_matchesClientBudget(client, entry.value)) {
          matchedFileIds.add(entry.key);
          _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
        }
      }
      _matchingFileIdsByClient[clientKey] = matchedFileIds;
    }
    _matchingCacheReady = true;
  }

  void _refreshMatchingForClient(Map<String, dynamic> client) {
    if (!_matchingCacheReady) return;
    final clientKey = _matchKey(client);
    for (final ids in _matchingClientIdsByFile.values) {
      ids.remove(clientKey);
    }
    _matchingFileIdsByClient.remove(clientKey);
    _matchingClientsById.remove(clientKey);
    if (client['isDraft'] == true) return;
    _matchingClientsById[clientKey] = client;
    final matchedFileIds = <String>[];
    for (final entry in _matchingFilesById.entries) {
      if (_matchesClientBudget(client, entry.value)) {
        matchedFileIds.add(entry.key);
        _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
      }
    }
    _matchingFileIdsByClient[clientKey] = matchedFileIds;
  }

  void _refreshMatchingForFile(Map<String, dynamic> file) {
    if (!_matchingCacheReady) return;
    final fileKey = _matchKey(file);
    for (final ids in _matchingFileIdsByClient.values) {
      ids.remove(fileKey);
    }
    _matchingClientIdsByFile.remove(fileKey);
    _matchingFilesById.remove(fileKey);
    if (file['archived'] == true) return;
    _matchingFilesById[fileKey] = file;
    for (final entry in _matchingClientsById.entries) {
      if (_matchesClientBudget(entry.value, file)) {
        _matchingFileIdsByClient.putIfAbsent(entry.key, () => <String>[]).add(fileKey);
        _matchingClientIdsByFile.putIfAbsent(fileKey, () => <String>[]).add(entry.key);
      }
    }
  }

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> client) {
    _ensureMatchingCache();
    final ids = _matchingFileIdsByClient[_matchKey(client)] ?? const <String>[];
    final matches = ids.map((id) => _matchingFilesById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) {
      final difference = clientBudgetDifference(client, a).compareTo(clientBudgetDifference(client, b));
      if (difference != 0) return difference;
      return money(a['price']).compareTo(money(b['price']));
    });
    return matches;
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> file) {
    _ensureMatchingCache();
    final ids = _matchingClientIdsByFile[_matchKey(file)] ?? const <String>[];
    final matches = ids.map((id) => _matchingClientsById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) =>
      clientBudgetDifference(a, file).compareTo(clientBudgetDifference(b, file))
    );
    return matches;
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'مالکین', 'پیگیری‌ها', 'تنظیمات'];
    final dueTasks = _dueFollowUpTasks();
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold)), actions: [ValueListenableBuilder<bool>(valueListenable: darkMode, builder: (_, isDark, __) => IconButton(tooltip: isDark ? 'حالت روشن' : 'حالت تاریک', icon: Icon(isDark ? Icons.light_mode : Icons.dark_mode), onPressed: toggleTheme)), IconButton(tooltip: 'یادآور جدید', icon: const Icon(Icons.note_add), onPressed: () => edit('پیگیری')), IconButton(tooltip: 'جست‌وجوی مرکزی', icon: const Icon(Icons.search), onPressed: openGlobalSearch)]),
      body: busy ? const Center(child: CircularProgressIndicator()) : Column(children: [
        if (dueTasks.isNotEmpty) _dueFollowUpBanner(dueTasks),
        Expanded(child: IndexedStack(index: tab, children: [
          dashboard(),
          records('فایل', files),
          records('مشتری', clients),
          ownersPage(),
          records('پیگیری', tasks),
          settingsPage(),
        ])),
      ]),
      floatingActionButton: tab == 0 || tab == 3 || tab == 5 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: [
        const NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        const NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        const NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        const NavigationDestination(icon: Icon(Icons.person_outline), label: 'مالکین'),
        NavigationDestination(
          icon: Badge(
            isLabelVisible: dueTasks.isNotEmpty,
            label: Text(dueTasks.length.toString()),
            child: const Icon(Icons.event_note),
          ),
          label: 'پیگیری‌ها',
        ),
        const NavigationDestination(icon: Icon(Icons.settings), label: 'تنظیمات'),
      ]),
    );
  }

  void openGlobalSearch() {
    showDialog(context: context, builder: (dialogContext) {
      String query = '';
      return StatefulBuilder(builder: (context, refresh) {
        final q = query.trim().toLowerCase();
        final results = <Map<String, dynamic>>[];
        void addAll(String kind, List<Map<String, dynamic>> source) {
          for (final item in source) {
            final haystack = item.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
            if (q.isNotEmpty && haystack.contains(q)) results.add({'kind': kind, 'item': item});
          }
        }
        addAll('فایل', files); addAll('مشتری', clients); addAll('پیگیری', tasks);
        return AlertDialog(title: const Text('جست‌وجوی مرکزی'),
          content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(autofocus: true, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'نام، شماره، آدرس، متراژ یا قیمت...'), onChanged: (v) => refresh(() => query = v)),
            const SizedBox(height: 8),
            SizedBox(height: 300, child: q.isEmpty ? const Center(child: Text('برای جست‌وجو نام یا شماره را وارد کن.')) : results.isEmpty ? const Center(child: Text('نتیجه‌ای پیدا نشد.')) : ListView.builder(itemCount: results.length, itemBuilder: (_, i) {
              final item = results[i]['item'] as Map<String, dynamic>;
              final kind = results[i]['kind'] as String;
              final title = kind == 'فایل' ? '${item['area'] ?? '-'} متر | ${item['address'] ?? ''}' : kind == 'مشتری' ? '${item['name'] ?? 'مشتری'} | ${item['phone'] ?? ''}' : '${item['subject'] ?? 'پیگیری'} | ${item['phone'] ?? ''}';
              return ListTile(dense: true, leading: Icon(kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : Icons.event_note), title: Text(title), subtitle: Text(kind), onTap: () { Navigator.pop(dialogContext); setState(() => tab = kind == 'فایل' ? 1 : kind == 'مشتری' ? 2 : 4); edit(kind, old: item, index: listFor(kind).indexOf(item)); });
            })),
          ])), actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('بستن'))]);
      });
    });
  }

  String _tehranDayKey(DateTime value) {
    final d = tz.TZDateTime.from(value, tz.local);
    return '${d.year.toString().padLeft(4,'0')}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}';
  }

  String _createdAtJalaliLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd}';
  }

  String _createdAtDateTimeLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return 'ثبت قدیمی - ساعت نامشخص';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    final hour = tehran.hour.toString().padLeft(2, '0');
    final minute = tehran.minute.toString().padLeft(2, '0');
    return '$date - ساعت $hour:$minute';
  }

  String _jalaliTodayKey() {
    final j = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
  }

  String _normalizedTaskDateKey(dynamic raw) {
    final parts = (raw ?? '').toString().split('-');
    if (parts.length != 3) return '';
    final values = parts.map((part) => int.tryParse(part) ?? 0).toList();
    if (values[0] >= 1900) {
      final j = Jalali.fromDateTime(DateTime(values[0], values[1], values[2]));
      return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
    }
    if (values[0] >= 1300 && values[0] < 1700) {
      return '${values[0].toString().padLeft(4,'0')}-${values[1].toString().padLeft(2,'0')}-${values[2].toString().padLeft(2,'0')}';
    }
    return '';
  }

  bool _createdToday(Map<String, dynamic> item) {
    final raw = item['createdAt']?.toString() ?? '';
    final parsed = DateTime.tryParse(raw);
    return parsed != null && _tehranDayKey(parsed) == _tehranDayKey(DateTime.now());
  }

  bool _completedToday(Map<String, dynamic> task) {
    final completedAt = DateTime.tryParse((task['completedAt'] ?? '').toString());
    if (completedAt != null) return _tehranDayKey(completedAt) == _tehranDayKey(DateTime.now());
    return task['completed'] == true && _normalizedTaskDateKey(task['date']) == _jalaliTodayKey();
  }

  List<Map<String, dynamic>> _dueFollowUpTasks() {
    final today = _jalaliTodayKey();
    final now = tz.TZDateTime.now(tz.local);
    final currentMinutes = now.hour * 60 + now.minute;
    return tasks.where((task) {
      if (task['completed'] == true || task['acknowledged'] == true) return false;
      final date = _normalizedTaskDateKey(task['date']);
      if (date.isEmpty || date.compareTo(today) > 0) return false;
      if (date.compareTo(today) < 0) return true;
      var rawTime = (task['time'] ?? '').toString().trim();
      const fa = '۰۱۲۳۴۵۶۷۸۹';
      const ar = '٠١٢٣٤٥٦٧٨٩';
      for (var i = 0; i < 10; i++) {
        rawTime = rawTime.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
      }
      final parts = rawTime.split(':');
      if (parts.length != 2) return true;
      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) return true;
      return hour * 60 + minute <= currentMinutes;
    }).toList();
  }

  Future<void> _completeDueTask(Map<String, dynamic> task) async {
    final resultController = TextEditingController(text: (task['result'] ?? '').toString());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('نتیجه پیگیری'),
        content: TextField(
          controller: resultController,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: const InputDecoration(
            labelText: 'نتیجه تماس یا پیگیری',
            hintText: 'مثلاً تماس انجام شد؛ مشتری فایل را پسندید و برای بازدید فردا هماهنگ شد.',
            alignLabelWithHint: true,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ثبت نتیجه و تکمیل')),
        ],
      ),
    );
    if (confirmed != true) {
      resultController.dispose();
      return;
    }
    final result = resultController.text.trim();
    resultController.dispose();
    if (result.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('برای تکمیل پیگیری، نتیجه تماس را بنویس.'),
        ));
      }
      return;
    }
    final now = DateTime.now();
    task['result'] = result;
    task['completed'] = true;
    task['completedAt'] = now.toIso8601String();
    final detail = [
      (task['subject'] ?? task['type'] ?? 'پیگیری').toString(),
      if ((task['personName'] ?? '').toString().isNotEmpty) task['personName'].toString(),
      if ((task['phone'] ?? '').toString().isNotEmpty) task['phone'].toString(),
      if (result.isNotEmpty) 'نتیجه: $result' else 'نتیجه: بدون توضیح ثبت شد',
    ].join(' | ');
    _logDailyActivity('پیگیری انجام شد', detail, category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> _acknowledgeDueTask(Map<String, dynamic> task) async {
    task['acknowledged'] = true;
    task['acknowledgedAt'] = DateTime.now().toIso8601String();
    _logDailyActivity('اعلان پیگیری تأیید شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Widget _dueFollowUpBanner(List<Map<String, dynamic>> dueTasks) {
    return Material(
      color: const Color(0xFFFFF1C9),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.notifications_active, color: Color(0xFF8A5A00)),
              const SizedBox(width: 8),
              Expanded(child: Text('پیگیری‌های سررسیدشده: ${dueTasks.length}', style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF704900)))),
              TextButton(onPressed: () => setState(() => tab = 4), child: const Text('همه پیگیری‌ها')),
            ]),
            SizedBox(
              height: 92,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: dueTasks.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final task = dueTasks[index];
                  final person = '${task['person'] ?? ''} ${task['personName'] ?? ''}'.trim();
                  final title = (task['subject'] ?? task['type'] ?? 'پیگیری').toString();
                  final dateTime = '${task['date'] ?? '-'} | ${task['time'] ?? '-'}';
                  return Container(
                    width: 270,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFE0C77D))),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF40321A))),
                      Text('$person  •  $dateTime', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF594A31))),
                      const Spacer(),
                      Row(children: [
                        Expanded(child: Text('اولویت: ${(task['priority'] ?? 'عادی').toString()}', style: const TextStyle(fontSize: 11, color: Color(0xFF594A31)))),
                        IconButton(tooltip: 'انجام شد', visualDensity: VisualDensity.compact, onPressed: () => _completeDueTask(task), icon: const Icon(Icons.check_circle, color: Color(0xFF287A50), size: 20)),
                        IconButton(tooltip: 'تأیید و بستن اعلان', visualDensity: VisualDensity.compact, onPressed: () => _acknowledgeDueTask(task), icon: const Icon(Icons.visibility_off, color: Color(0xFF8A5A00), size: 20)),
                      ]),
                    ]),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _areaValue(dynamic value) =>
      double.tryParse((value ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;

  Future<void> _showFileFilters() async {
    final minArea = TextEditingController(text: fileMinArea);
    final maxArea = TextEditingController(text: fileMaxArea);
    final minPrice = TextEditingController(text: fileMinPrice);
    final maxPrice = TextEditingController(text: fileMaxPrice);
    final floor = TextEditingController(text: fileFloor);
    final year = TextEditingController(text: fileYear);
    var neighborhood = fileNeighborhood;
    var bedrooms = fileBedrooms;
    var dateFilter = fileDateFilter;
    var sort = fileSort;
    var parking = fileParking;
    var elevator = fileElevator;
    var storage = fileStorage;
    var balcony = fileBalcony;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        title: const Text('فیلتر فایل‌ها'),
        content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(value: neighborhood, decoration: const InputDecoration(labelText: 'محله'), items: const ['همه محله‌ها','پونک','سردار جنگل','همیلا','شهرک هما','جنت‌آباد مرکزی','جنت‌آباد جنوبی','جنت‌آباد شمالی','چهار دیواری','اباذر','شهرک نفت','باغ فیض','سازمان برنامه شمالی','سازمان برنامه','فردوس','شهران','شهر زیبا'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => neighborhood = v ?? 'همه محله‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: bedrooms, decoration: const InputDecoration(labelText: 'تعداد خواب'), items: const ['همه خواب‌ها','۱','۲','۳','۴'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => bedrooms = v ?? 'همه خواب‌ها')),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل متراژ'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر متراژ')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل قیمت'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر قیمت')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: floor, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'طبقه'))), const SizedBox(width: 8), Expanded(child: TextField(controller: year, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سن بنا')))]),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: parking, decoration: const InputDecoration(labelText: 'پارکینگ'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => parking = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: elevator, decoration: const InputDecoration(labelText: 'آسانسور'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => elevator = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: storage, decoration: const InputDecoration(labelText: 'انباری'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => storage = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: balcony, decoration: const InputDecoration(labelText: 'بالکن'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => balcony = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: dateFilter, decoration: const InputDecoration(labelText: 'تاریخ ثبت'), items: const ['همه تاریخ‌ها','امروز','۳ روز اخیر','یک هفته اخیر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => dateFilter = v ?? 'همه تاریخ‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: sort, decoration: const InputDecoration(labelText: 'مرتب‌سازی'), items: const ['جدیدترین','ارزان‌ترین','گران‌ترین','بیشترین متراژ'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => sort = v ?? 'جدیدترین')),
        ]))),
        actions: [
          TextButton(onPressed: () { minArea.clear(); maxArea.clear(); minPrice.clear(); maxPrice.clear(); floor.clear(); year.clear(); refresh(() { neighborhood='همه محله‌ها'; bedrooms='همه خواب‌ها'; parking='همه'; elevator='همه'; storage='همه'; balcony='همه'; dateFilter='همه تاریخ‌ها'; sort='جدیدترین'; }); }, child: const Text('پاک‌کردن فیلترها')),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () async { setState(() { fileNeighborhood=neighborhood; fileBedrooms=bedrooms; fileDateFilter=dateFilter; fileSort=sort; fileMinArea=minArea.text; fileMaxArea=maxArea.text; fileMinPrice=minPrice.text; fileMaxPrice=maxPrice.text; fileFloor=floor.text; fileYear=year.text; fileParking=parking; fileElevator=elevator; fileStorage=storage; fileBalcony=balcony; }); await _saveFileFilters(); if (dialogContext.mounted) Navigator.pop(dialogContext); }, child: const Text('اعمال فیلتر')),
        ],
      ),
    ));
    minArea.dispose(); maxArea.dispose(); minPrice.dispose(); maxPrice.dispose(); floor.dispose(); year.dispose();
  }

  Future<void> showDailyLogs() async {
    // Hide historical auto-entries for customer/file creation as well.
    final visibleLogs = dailyLogs.where((log) {
      final category = (log['category'] ?? '').toString();
      return category != 'مشتری' && category != 'فایل';
    }).toList();
    final todayKey = _jalaliTodayKey();
    final todayFiles = files.where(_createdToday).length;
    final todayClients = clients.where(_createdToday).length;
    final todayTasks = tasks.where((task) => _normalizedTaskDateKey(task['date']) == todayKey).length;
    final completedToday = tasks.where(_completedToday).length;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .78,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                const Expanded(child: Text('دفتر گزارش روزانه', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editDailyLog();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('یادداشت جدید'),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Align(
                alignment: Alignment.centerRight,
                child: Text('امروز: $todayFiles فایل ثبت‌شده | $todayClients مشتری | $todayTasks پیگیری | $completedToday انجام‌شده',
                  style: TextStyle(fontSize: 12, color: Theme.of(sheetContext).colorScheme.onSurfaceVariant)),
              ),
            ),
            Expanded(
              child: visibleLogs.isEmpty
                ? const Center(child: Text('هنوز گزارشی ثبت نشده است.'))
                : ListView.builder(
                    itemCount: visibleLogs.length,
                    itemBuilder: (_, index) {
                      final log = visibleLogs[index];
                      return ListTile(
                        title: Text('${log['date'] ?? ''}  |  ${log['category'] ?? 'یادداشت'}'),
                        subtitle: Text((log['text'] ?? '').toString(), maxLines: 4, overflow: TextOverflow.ellipsis),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _editDailyLog(existing: log);
                        },
                        trailing: IconButton(
                          tooltip: 'حذف گزارش',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            setState(() => dailyLogs.remove(log));
                            await persist();
                            if (sheetContext.mounted) Navigator.pop(sheetContext);
                            if (mounted) showDailyLogs();
                          },
                        ),
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _editDailyLog({Map<String, dynamic>? existing}) async {
    final controller = TextEditingController(text: (existing?['text'] ?? '').toString());
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(existing == null ? 'یادداشت روزانه جدید' : 'ویرایش گزارش روزانه'),
        content: TextField(
          controller: controller,
          minLines: 4,
          maxLines: 9,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'گزارش تماس‌ها، مذاکرات، نتیجه کارها و برنامه فردا...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ذخیره')),
        ],
      ),
    );
    if (saved == true && controller.text.trim().isNotEmpty) {
      final now = DateTime.now();
      final entry = existing ?? <String, dynamic>{
        'recordId': 'daily_${now.microsecondsSinceEpoch}',
        'createdAt': now.toIso8601String(),
      };
      entry['text'] = controller.text.trim();
      entry['date'] = existing == null ? _jalaliTodayKey() : (existing['date'] ?? _jalaliTodayKey());
      entry['updatedAt'] = now.toIso8601String();
      if (existing == null) dailyLogs.insert(0, entry);
      await persist();
      if (mounted) setState(() {});
    }
    controller.dispose();
  }

  void _showDailyReportDetails(String title, String kind, List<Map<String, dynamic>> records) {
    final ordered = List<Map<String, dynamic>>.from(records);
    if (kind == 'پیگیری') {
      ordered.sort((a, b) => ('${a['time'] ?? ''}').compareTo('${b['time'] ?? ''}'));
    } else {
      ordered.sort((a, b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .82,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
              child: Row(children: [
                Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                Text('${ordered.length} مورد', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: ordered.isEmpty
                ? const Center(child: Text('برای امروز موردی ثبت نشده است.'))
                : ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: ordered.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      final item = ordered[index];
                      final heading = kind == 'فایل'
                        ? '${item['area'] ?? '-'} متر | ${item['bedrooms'] ?? '-'} خواب'
                        : kind == 'مشتری'
                          ? (item['name'] ?? 'مشتری').toString()
                          : (item['subject'] ?? item['type'] ?? 'پیگیری').toString();
                      final subtitle = kind == 'فایل'
                        ? 'آخرین بروزرسانی: ${_createdAtDateTimeLabel(item['updatedAt'] ?? item['createdAt'])}'
                        : kind == 'مشتری'
                          ? 'بودجه: ${item['budget'] ?? '-'} | تماس: ${item['phone'] ?? '-'}\nمحدوده: ${item['preferredArea'] ?? '-'} | درجه: ${item['grade'] ?? 'خاکستری'}\nثبت: ${_createdAtDateTimeLabel(item['createdAt'])}'
                          : '${item['type'] ?? 'سایر'} | ${item['person'] ?? ''} ${item['personName'] ?? ''}\nساعت: ${item['time'] ?? '-'} | شرح: ${item['description'] ?? '-'}\nوضعیت: ${item['completed'] == true ? 'انجام‌شده' : 'در انتظار'}';
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                        leading: Icon(
                          kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : (item['completed'] == true ? Icons.check_circle : Icons.event_note),
                          color: item['completed'] == true ? Colors.green : brand,
                        ),
                        title: Text(heading, style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(subtitle, maxLines: 4, overflow: TextOverflow.ellipsis),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (((kind == 'فایل' ? item['ownerPhone'] : item['phone']) ?? '').toString().trim().isNotEmpty)
                            IconButton(tooltip: 'تماس مستقیم', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone((kind == 'فایل' ? item['ownerPhone'] : item['phone']).toString())),
                          const Icon(Icons.chevron_left),
                        ]),
                        onTap: () {
                          final originalIndex = listFor(kind).indexOf(item);
                          Navigator.pop(sheetContext);
                          if (originalIndex >= 0) openRecordPreview(kind, item, originalIndex);
                        },
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget dashboard() {
    final today = _jalaliTodayKey();
    final todaysTasks = tasks.where((t) => _normalizedTaskDateKey(t['date']) == today).toList();
    final completedTasks = tasks.where(_completedToday).toList();
    final dueOrOverdueTasks = tasks.where((t) {
      final key = _normalizedTaskDateKey(t['date']);
      return t['completed'] != true && key.isNotEmpty && key.compareTo(today) <= 0;
    }).toList();
    final todaysFiles = files.where(_createdToday).toList();
    final todaysClients = clients.where(_createdToday).toList();
    final completedInspections = completedTasks.where((t) => (t['type'] ?? '').toString() == 'کارشناسی').toList();
    final completedVisits = completedTasks.where((t) => (t['type'] ?? '').toString() == 'بازدید').toList();
    final completedCalls = completedTasks.where((t) => (t['type'] ?? '').toString() == 'تماس').toList();
    final completedNegotiations = completedTasks.where((t) => (t['type'] ?? '').toString() == 'مذاکره').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: tiffany, borderRadius: BorderRadius.circular(18)), child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('دستیار هوشمند تاج محل', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        SizedBox(height: 8), Text('مدیریت فایل‌های ملکی، مشتریان و پیگیری‌ها'),
        SizedBox(height: 12), Text('طراح و پیاده‌ساز: هاشم اسماعیلی'),
        Text('املاک تاج محل | شعبه پونک، میرزابابایی'),
      ])),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
        Expanded(child: metric('مشتری‌ها', clients.length, Icons.people)),
        Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.event_note)),
      ]),
      const SizedBox(height: 14),
      Card(child: Padding(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('گزارش عملکرد روزانه', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text('امروز: $today | برای دیدن جزئیات روی هر مورد بزن.', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _reportMetric('فایل ثبت‌شده', todaysFiles.length, () => _showDailyReportDetails('فایل‌های ثبت‌شده امروز', 'فایل', todaysFiles)),
          _reportMetric('مشتری ثبت‌شده', todaysClients.length, () => _showDailyReportDetails('مشتری‌های ثبت‌شده امروز', 'مشتری', todaysClients)),
          _reportMetric('کارهای برنامه‌ریزی‌شده', todaysTasks.length, () => _showDailyReportDetails('کارهایی که برای امروز برنامه‌ریزی شده', 'پیگیری', todaysTasks)),
          _reportMetric('کارهای انجام‌شده', completedTasks.length, () => _showDailyReportDetails('کارهایی که امروز انجام دادی', 'پیگیری', completedTasks)),
          _reportMetric('باقی‌مانده و عقب‌افتاده', dueOrOverdueTasks.length, () => _showDailyReportDetails('کارهای باقی‌مانده و عقب‌افتاده', 'پیگیری', dueOrOverdueTasks)),
          _reportMetric('کارشناسی انجام‌شده', completedInspections.length, () => _showDailyReportDetails('کارشناسی‌های انجام‌شده امروز', 'پیگیری', completedInspections)),
          _reportMetric('بازدید انجام‌شده', completedVisits.length, () => _showDailyReportDetails('بازدیدهای انجام‌شده امروز', 'پیگیری', completedVisits)),
          _reportMetric('تماس انجام‌شده', completedCalls.length, () => _showDailyReportDetails('تماس‌های انجام‌شده امروز', 'پیگیری', completedCalls)),
          _reportMetric('مذاکره انجام‌شده', completedNegotiations.length, () => _showDailyReportDetails('مذاکره‌های انجام‌شده امروز', 'پیگیری', completedNegotiations)),
        ]),
      ]))),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton.icon(
          onPressed: showDailyLogs,
          icon: const Icon(Icons.menu_book_outlined),
          label: Text('دفترچه بایگانی فعالیت‌های روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
        ),
      ),
      const SizedBox(height: 18),

    ]);
  }

  Widget ownersPage() {
    final grouped = <String, Map<String, dynamic>>{};
    for (final savedOwner in owners) {
      final name = (savedOwner['name'] ?? '').toString().trim();
      final phone = (savedOwner['phone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
    }
    for (final file in files) {
      final name = (file['owner'] ?? '').toString().trim();
      final phone = (file['ownerPhone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      final owner = grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
      (owner['files'] as List<Map<String, dynamic>>).add(file);
    }
    final entries = grouped.values.toList()
      ..sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));
    if (entries.isEmpty) return const Center(child: Padding(
      padding: EdgeInsets.all(24),
      child: Text('هنوز مالکی ثبت نشده است. هنگام ثبت فایل، نام و شماره مالک را وارد کن تا در این دفتر نمایش داده شود.'),
    ));
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final owner = entries[index];
        final ownerFiles = List<Map<String, dynamic>>.from(owner['files'] as List);
        return Card(
          margin: const EdgeInsets.only(bottom: 9),
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text((owner['name'] ?? 'مالک').toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: Text('تماس: ${owner['phone'] ?? '-'} | تعداد فایل: ${ownerFiles.length}'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if ((owner['phone'] ?? '').toString().trim().isNotEmpty)
                IconButton(tooltip: 'تماس مستقیم با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(owner['phone'].toString())),
              IconButton(
              tooltip: 'ثبت پیگیری برای مالک',
              icon: const Icon(Icons.add_alert, color: brand),
              onPressed: () => edit('پیگیری', old: {
                'subject': 'پیگیری مالک: ${owner['name']}',
                'type': 'تماس',
                'person': 'مالک',
                'personName': owner['name'],
                'phone': owner['phone'],
              }),
            ),
            ]),
          ),
        );
      },
    );
  }

  Widget settingsPage() => ListView(padding: const EdgeInsets.all(16), children: [
    Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Row(children: [Icon(Icons.backup, color: brand), SizedBox(width: 8), Text('نسخه پشتیبان و بازیابی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16))]),
      const SizedBox(height: 8),
      const Text('پس از ذخیره تغییرات، یک نسخه روزانه داخل حافظه خصوصی همین گوشی به‌روزرسانی می‌شود. برای نگهداری در Google Drive، فایل خروجی را ذخیره کن و محل Drive را در پنجره انتخاب فایل برگزین.'),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton.icon(onPressed: exportBackup, icon: const Icon(Icons.save_alt), label: const Text('ساخت و ذخیره پشتیبان')),
        OutlinedButton.icon(onPressed: importBackup, icon: const Icon(Icons.restore), label: const Text('بازیابی نسخه پشتیبان')),
      ]),
    ]))),
    const SizedBox(height: 10),
    Card(child: ValueListenableBuilder<bool>(
      valueListenable: darkMode,
      builder: (_, isDark, __) => SwitchListTile(
        secondary: Icon(isDark ? Icons.dark_mode : Icons.light_mode, color: brand),
        title: const Text('حالت تاریک و روشن'),
        subtitle: Text(isDark ? 'حالت تاریک فعال است' : 'حالت روشن فعال است'),
        value: isDark,
        onChanged: (_) => toggleTheme(),
      ),
    )),
    const SizedBox(height: 10),
    const Card(child: ListTile(
      leading: Icon(Icons.info_outline, color: brand),
      title: Text('دستیار هوشمند تاج محل'),
      subtitle: Text('نسخه خصوصی اندروید | طراح و پیاده‌ساز: هاشم اسماعیلی'),
    )),
  ]);

  Widget _reportMetric(String title, int value, VoidCallback onTap) => Material(
    color: brand.withOpacity(.10),
    borderRadius: BorderRadius.circular(10),
    child: InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$title: $value', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          const SizedBox(width: 5),
          const Icon(Icons.open_in_new, size: 13),
        ]),
      ),
    ),
  );

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty && kind != 'فایل' && kind != 'پیگیری') return Center(child: Text('هنوز موردی ثبت نشده است.'));
    var ordered = List<Map<String, dynamic>>.from(list);
    if (kind == 'فایل') {
      ordered = ordered.where((r) => (r['archived'] == true) == showArchivedFiles).toList();
      final q = fileSearch.trim().toLowerCase();
      ordered = ordered.where((r) {
        final hay = r.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
        if (q.isNotEmpty && !hay.contains(q)) return false;
        if (fileNeighborhood != 'همه محله‌ها') {
          final fullAddress = mergeFileAddress(r['address'], r['addressDetails']);
          final normalizedAddress = _normalizeAreaName(fullAddress);
          final normalizedFilter = _normalizeAreaName(fileNeighborhood);
          final aliases = <String, List<String>>{
            'شهرک هما': ['شهرک هما', 'هما'],
            'چهار دیواری': ['چهار دیواری', 'چهاردیواری'],
            'جنت‌آباد مرکزی': ['جنت‌آباد مرکزی', 'جنتاباد مرکزی'],
            'جنت‌آباد جنوبی': ['جنت‌آباد جنوبی', 'جنتاباد جنوبی'],
            'جنت‌آباد شمالی': ['جنت‌آباد شمالی', 'جنتاباد شمالی'],
            'سازمان برنامه شمالی': ['سازمان برنامه شمالی'],
          };
          final candidates = aliases[fileNeighborhood] ?? [fileNeighborhood];
          if (!candidates.any((name) => normalizedAddress.contains(_normalizeAreaName(name)))) return false;
        }
        if (fileBedrooms != 'همه خواب‌ها' && (r['bedrooms'] ?? '').toString() != fileBedrooms) return false;
        final area = _areaValue(r['area']);
        final price = money(r['price']);
        if (fileMinArea.isNotEmpty && area < _areaValue(fileMinArea)) return false;
        if (fileMaxArea.isNotEmpty && area > _areaValue(fileMaxArea)) return false;
        if (fileMinPrice.isNotEmpty && price < money(fileMinPrice)) return false;
        if (fileMaxPrice.isNotEmpty && price > money(fileMaxPrice)) return false;
        if (fileFloor.isNotEmpty && (r['floor'] ?? '').toString() != fileFloor) return false;
        if (fileYear.isNotEmpty && (r['buildingAge'] ?? '').toString() != fileYear) return false;
        if (fileParking != 'همه' && (r['parking'] ?? '').toString() != fileParking) return false;
        if (fileElevator != 'همه' && (r['elevator'] ?? '').toString() != fileElevator) return false;
        if (fileStorage != 'همه' && (r['storage'] ?? '').toString() != fileStorage) return false;
        if (fileBalcony != 'همه' && (r['balcony'] ?? '').toString() != fileBalcony) return false;
        if (fileDateFilter != 'همه تاریخ‌ها') {
          final created = DateTime.tryParse(r['createdAt']?.toString() ?? '');
          if (created == null) return false;
          final days = tz.TZDateTime.now(tz.local).difference(tz.TZDateTime.from(created, tz.local)).inDays;
          if (fileDateFilter == 'امروز' && _tehranDayKey(created) != _tehranDayKey(DateTime.now())) return false;
          if (fileDateFilter == '۳ روز اخیر' && (days < 0 || days > 2)) return false;
          if (fileDateFilter == 'یک هفته اخیر' && (days < 0 || days > 6)) return false;
        }
        return true;
      }).toList();
      if (fileSort == 'ارزان‌ترین') ordered.sort((a,b) => money(a['price']).compareTo(money(b['price'])));
      else if (fileSort == 'گران‌ترین') ordered.sort((a,b) => money(b['price']).compareTo(money(a['price'])));
      else if (fileSort == 'بیشترین متراژ') ordered.sort((a,b) => _areaValue(b['area']).compareTo(_areaValue(a['area'])));
      else ordered.sort((a,b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    } else if (kind == 'پیگیری') {
      ordered = ordered.where((task) => (task['completed'] == true) == showTaskHistory).toList();
      ordered.sort((a,b) => ('${a['date'] ?? ''} ${a['time'] ?? ''}').compareTo('${b['date'] ?? ''} ${b['time'] ?? ''}'));
    }
    final hasFileHeader = kind == 'فایل';
    final hasTaskHeader = kind == 'پیگیری';
    final headerCount = hasFileHeader || hasTaskHeader ? 1 : 0;
    return ListView.builder(padding: const EdgeInsets.fromLTRB(10, 10, 10, 90), itemCount: ordered.length + headerCount + (headerCount == 1 && ordered.isEmpty ? 1 : 0), itemBuilder: (context, i) {
      if (hasFileHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('فایل‌های فعال'), icon: Icon(Icons.apartment)),
              ButtonSegment<bool>(value: true, label: Text('بایگانی'), icon: Icon(Icons.archive_outlined)),
            ],
            selected: <bool>{showArchivedFiles},
            onSelectionChanged: (value) => setState(() => showArchivedFiles = value.first),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: TextField(controller: fileSearchController, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'جست‌وجوی مالک، شماره، محله یا مشخصات'), onChanged: (v) { setState(() => fileSearch = v); _saveFileFilters(); })),
            const SizedBox(width: 8),
            IconButton.filledTonal(tooltip: 'فیلترهای فایل', onPressed: _showFileFilters, icon: const Icon(Icons.filter_list)),
          ]),
        ]),
      );
      if (hasTaskHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('پیگیری‌های پیش‌رو'), icon: Icon(Icons.pending_actions)),
              ButtonSegment<bool>(value: true, label: Text('سوابق انجام‌شده'), icon: Icon(Icons.check_circle_outline)),
            ],
            selected: <bool>{showTaskHistory},
            onSelectionChanged: (value) => setState(() => showTaskHistory = value.first),
          ),
          const SizedBox(height: 8),
          Align(alignment: Alignment.centerRight, child: OutlinedButton.icon(
            onPressed: showDailyLogs,
            icon: const Icon(Icons.menu_book_outlined),
            label: Text('دفتر گزارش روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
          )),
        ]),
      );
      final recordIndex = i - headerCount;
      if (headerCount == 1 && ordered.isEmpty) return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(hasFileHeader
          ? (showArchivedFiles ? 'فایل بایگانی‌شده‌ای پیدا نشد.' : 'فایلی با این فیلترها پیدا نشد.')
          : showTaskHistory ? 'هنوز پیگیری انجام‌شده‌ای در سوابق نیست.' : 'پیگیری پیش‌رو ثبت نشده است.')),
      );
      final r = ordered[recordIndex];
      final originalIndex = list.indexOf(r);
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? ((r['name'] ?? '').toString().trim().isEmpty ? 'مشتری جدید' : r['name'].toString()) : (r['subject'] ?? 'پیگیری').toString();
      final String details = kind == 'فایل'
        ? fileCardAmenities(r)
        : kind == 'مشتری'
          ? [(r['isDraft'] == true ? 'پیش‌نویس خودکار از مخاطبین گوشی' : 'درجه: ${r['grade'] ?? 'خاکستری'}'), if ((r['budget'] ?? '').toString().trim().isNotEmpty) 'بودجه: ${r['budget']}' , 'تماس: ${r['phone'] ?? '-'}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}'].join('\n')
          : ['نوع: ${r['type'] ?? '-'} | ${r['person'] ?? ''} ${r['personName'] ?? ''}', '${r['date'] ?? ''} ${r['time'] ?? ''}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}', '${r['description'] ?? '-'}'].join('\n');
      final clientGrade = (r['grade'] ?? 'خاکستری').toString();
      final address = mergeFileAddress(r['address'], r['addressDetails']);
      final neighborhoodLabel = fileNeighborhoodLabel(address);
      final cardTint = kind == 'مشتری'
        ? (clientGrade == 'طلایی' ? const Color(0xFFFFF0C2) : clientGrade == 'قرمز' ? const Color(0xFFFBE0E0) : clientGrade == 'زرد' ? const Color(0xFFFFF8D8) : const Color(0xFFE9ECEF))
        : kind == 'فایل'
            ? fileCardColor(address)
            : null;
      // Keep category colors fixed in light/dark mode and choose readable ink by contrast.
      // Purple and green use white text; gold and pale customer grades use deep charcoal.
      final cardTextColor = cardTint == null
          ? Theme.of(context).colorScheme.onSurface
          : (cardTint.computeLuminance() < 0.40
              ? Colors.white
              : const Color(0xFF241D12));
      return Card(
        color: cardTint,
        margin: const EdgeInsets.only(bottom: 6),
        child: InkWell(onTap: () => openRecordPreview(kind, r, originalIndex), child: Padding(padding: EdgeInsets.all(kind == 'فایل' ? 8 : 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (kind == 'پیگیری') Checkbox(
            value: r['completed'] == true,
            onChanged: (v) async {
              if (v == true) {
                await _completeDueTask(r);
              } else {
                setState(() {
                  r['completed'] = false;
                  r.remove('completedAt');
                });
                await persist();
              }
            },
          ),
          if (kind == 'مشتری')
            CircleAvatar(radius: 34, backgroundColor: r['gender'] == 'خانم' ? const Color(0xFFF6DCE8) : const Color(0xFFD9EAF8), child: Icon(r['gender'] == 'خانم' ? Icons.face_3_rounded : Icons.face_6_rounded, size: 38, color: r['gender'] == 'خانم' ? const Color(0xFFB84F83) : const Color(0xFF3976A8))),
          if (kind == 'فایل') const SizedBox(width: 2),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (kind == 'فایل' && neighborhoodLabel.isNotEmpty)
              Align(alignment: Alignment.centerRight, child: Container(
                margin: const EdgeInsets.only(bottom: 3),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xEFFFFFFF), borderRadius: BorderRadius.circular(30)),
                child: Text(neighborhoodLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFF171717), fontSize: 10.5, fontWeight: FontWeight.w600)),
              )),
            Text(title, style: TextStyle(fontWeight: FontWeight.bold, fontSize: kind == 'فایل' ? 13.5 : 15, color: cardTextColor)),
            SizedBox(height: kind == 'فایل' ? 2 : 5),
            Text(details, style: TextStyle(fontSize: kind == 'فایل' ? 11 : 12.5, height: kind == 'فایل' ? 1.28 : 1.5, color: cardTextColor)),
            if (kind == 'فایل') ...[
              const SizedBox(height: 3),
              Text('قیمت کل: ${r['price'] ?? '-'} تومان',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cardTextColor)),
              if ((r['pricePerMeter'] ?? '').toString().trim().isNotEmpty)
                Text('متری ${r['pricePerMeter']} تومان',
                  style: TextStyle(fontSize: 10.5, color: cardTextColor)),
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = fileClients(r);
                  showMatches('مشتری‌های منطبق با این فایل', matches, false);
                },
                icon: const Icon(Icons.people_outline, size: 17),
                label: Text('${fileClients(r).length} مشتری منطبق - نمایش فهرست'),
              )),
            ],
            if (kind == 'مشتری')
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = clientFiles(r);
                  showMatches('فایل‌های منطبق با ${r['name'] ?? 'مشتری'}', matches, true);
                },
                icon: const Icon(Icons.apartment, size: 17),
                label: Text('${clientFiles(r).length} فایل منطبق - نمایش فهرست'),
              )),

            if (kind != 'فایل' && (r['phone'] ?? '').toString().trim().isNotEmpty)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () => _callPhone(r['phone'].toString()), icon: const Icon(Icons.call, size: 17), label: const Text('تماس مستقیم'))),
            Row(children: [
              const Spacer(),
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'edit') edit(kind, old: r, index: originalIndex);
                  if (v == 'tomorrow') moveTaskToTomorrow(r);
                  if (v == 'restore') restoreArchivedFile(r);
                  if (v == 'delete') remove(kind, originalIndex);
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('ویرایش')),
                  if (kind == 'فایل' && r['archived'] == true)
                    const PopupMenuItem(value: 'restore', child: Text('بازگرداندن به فایل‌های فعال')),
                  if (kind == 'پیگیری' && r['completed'] != true)
                    const PopupMenuItem(value: 'tomorrow', child: Text('انتقال به فردا')),
                  const PopupMenuItem(value: 'delete', child: Text('حذف')),
                ],
              )
            ])
          ]))
        ]))),
      );
    });
  }

  String _toman(int value) {
    final raw = value.toString();
    final buffer = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) buffer.write(',');
      buffer.write(raw[i]);
    }
    return buffer.toString();
  }

  Future<void> createImmediateFollowUp(Map<String, dynamic> customer) async {
    final now = tz.TZDateTime.now(tz.local);
    final jalali = Jalali.fromDateTime(now);
    final dateKey = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
    final timeKey = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final name = (customer['name'] ?? 'مشتری').toString().trim();
    final task = <String, dynamic>{
      'recordId': DateTime.now().microsecondsSinceEpoch.toString(),
      'createdAt': DateTime.now().toIso8601String(),
      'subject': 'پیگیری فوری: $name',
      'type': 'تماس',
      'person': 'مشتری',
      'personName': name,
      'phone': (customer['phone'] ?? '').toString(),
      'date': dateKey,
      'time': '',
      'description': 'پیگیری فوری ثبت شد؛ همین حالا با مشتری تماس بگیر.',
      'completed': false,
    };
    setState(() {
      tasks.insert(0, task);
      tab = 4;
      showTaskHistory = false;
    });
    await persist();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('پیگیری فوری به فهرست کارهای امروز اضافه شد.'),
      ));
    }
  }

  Future<void> openRecordPreview(String kind, Map<String, dynamic> record, int index) async {
    final editRequested = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => RecordPreviewPage(kind: kind, record: record, onCall: _callPhone)),
    );
    if (editRequested == true && mounted) {
      edit(kind, old: record, index: index);
    }
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        leading: Icon(showFile ? Icons.apartment : Icons.person_outline, color: brand),
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب | طبقه ' + (m['floor'] ?? '-').toString()) : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() + ' | تماس: ' + (m['ownerPhone'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (showFile && (m['ownerPhone'] ?? '').toString().trim().isNotEmpty)
            IconButton(tooltip: 'تماس با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(m['ownerPhone'].toString())),
          const Icon(Icons.chevron_left),
        ]),
        onTap: () {
          // Keep the matched-results sheet underneath the preview. Android
          // Back then returns to the same matched list instead of exiting it.
          final source = showFile ? files : clients;
          final idx = source.indexOf(m);
          if (idx >= 0) openRecordPreview(showFile ? 'فایل' : 'مشتری', m, idx);
        },
      )).toList())),
    ]))));
  }
}

const customerPreferredVoiceAreas = <String>[
  'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
  'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
  'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
  'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق','فردوس',
  'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری','سردار جنگل',
  'میرزابابایی','شهرک نفت','شهرک هما','هما','باغ فیض','جنت‌آباد','جنت آباد',
  'پونک','همیلا','گیشا','شهران','اباذر','کمالی','بنفشه',
];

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
  bool listening = false;
  bool speechInitialized = false;
  bool draftFinalized = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';
  final TextEditingController voiceTranscriptController = TextEditingController();
  final Set<String> voiceLockedFields = <String>{};
  final Set<String> voiceTransferredFields = <String>{};
  final Map<String, String> voiceFieldValues = <String, String>{};
  String sourceText = '';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','facade','price','pricePerMeter','source','address','parking','elevator','storage','balcony','renovation','features','owner','ownerPhone']
    : widget.kind == 'مشتری'
      ? ['name','gender','phone','budget','preferredArea','request','grade','notes']
      : ['subject','type','person','personName','phone','date','time','priority','description','result'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحد در هر طبقه','buildingAge':'سن بنا','facade':'نوع نمای ساختمان','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','source':'محل فایل‌یابی / منبع استخراج فایل','deposit':'توضیحات قیمت',
    'address':'محدوده / آدرس کامل','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','renovation':'وضعیت بازسازی','features':'توضیحات تکمیلی',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام و نام خانوادگی مشتری','gender':'جنسیت مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','grade':'درجه مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'type':'نوع پیگیری','personName':'نام مشتری یا مالک','date':'تاریخ پیگیری','time':'ساعت پیگیری','priority':'اولویت پیگیری','description':'شرح پیگیری','result':'نتیجه پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    sourceText = (widget.old?['sourceText'] ?? widget.old?['voiceTranscript'] ?? '').toString();
    if (widget.kind == 'پیگیری' && widget.old == null) c['priority']?.text = 'عادی';
    if (widget.kind == 'فایل') {
      c['area']?.addListener(_recalculatePricePerMeter);
      c['price']?.addListener(_recalculatePricePerMeter);
      _recalculatePricePerMeter();
    }
    if (widget.kind == 'فایل' && widget.old != null) {
      c['address']?.text = mergeFileAddress(widget.old?['address'], widget.old?['addressDetails']);
    }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => offerDraftRestore());
    }
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  void _recalculatePricePerMeter() {
    if (widget.kind != 'فایل') return;
    final areaText = (c['area']?.text ?? '').replaceAll('٫', '.');
    final area = double.tryParse(areaText.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
    final totalPrice = money(c['price']?.text);
    final target = c['pricePerMeter'];
    if (target == null) return;
    final calculated = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    if (target.text != calculated) target.text = calculated;
  }

  Future<void> offerDraftRestore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(draftKey);
    if (raw == null || raw.isEmpty || !mounted) return;
    var hasContent = false;
    try {
      final draft = jsonDecode(raw) as Map<String, dynamic>;
      hasContent = keys.any((key) => (draft[key] ?? '').toString().trim().isNotEmpty) ||
          (draft['voiceTranscript'] ?? '').toString().trim().isNotEmpty ||
          (draft['media'] is List && (draft['media'] as List).isNotEmpty);
    } catch (error) {
      debugPrint('Taj Mahal draft validation failed: $error');
      await prefs.remove(draftKey);
      return;
    }
    if (!hasContent) {
      await prefs.remove(draftKey);
      return;
    }
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('پیش‌نویس قبلی پیدا شد'),
        content: const Text('می‌خواهی اطلاعات ثبت‌نشده قبلی را ادامه بدهی یا فرم کاملاً خالی باز شود؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('فرم خالی')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ادامه پیش‌نویس')),
        ],
      ),
    );
    if (!mounted) return;
    if (resume == true) {
      await restoreDraft();
    } else {
      await prefs.remove(draftKey);
    }
  }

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
      voiceTranscriptController.text = (d['voiceTranscript'] ?? '').toString();
      voiceBase = voiceTranscriptController.text;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    if (draftFinalized) return;
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    if (draftFinalized) return;
    final p = await SharedPreferences.getInstance();
    if (draftFinalized) return;
    final d = <String, dynamic>{
      for (final k in keys) k: c[k]?.text ?? '',
      if (widget.kind != 'مشتری') 'voiceTranscript': voiceTranscriptController.text,
      'media': media,
    };
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    voiceTranscriptController.dispose();
    speech.stop();
    super.dispose();
  }

  // Persist the complete accumulated speech before parsing structured fields.
  // Android may omit a final onResult callback on manual stop or auto shutdown.
  void _persistCompleteVoiceText(String value) {
    final combined = value.trim();
    if (combined.isEmpty) return;
    if (widget.kind == 'مشتری') {
      // Keep the complete customer dictation in Notes only. Structured fields
      // such as budget, preferred area and request are populated separately.
      final field = c['notes'];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    } else {
      if (widget.kind == 'فایل') {
        sourceText = combined;
        final parsed = parseFileListing(combined);
        for (final entry in parsed.entries) {
          final field = c[entry.key];
          if (field != null && field.text.trim().isEmpty) field.text = entry.value;
        }
      }
      voiceTranscriptController.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
      final targetKey = widget.kind == 'فایل' ? 'features' : 'description';
      final field = c[targetKey];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    }
    scheduleDraftSave();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      // Some Android speech services do not emit a finalResult when the user
      // manually stops the microphone. Parse the accumulated transcript here
      // as a final pass so location fields are populated reliably.
      final finalTranscript = [voiceBase, recognized]
          .where((part) => part.trim().isNotEmpty)
          .join(' ')
          .trim();
      if (finalTranscript.isNotEmpty) {
        _persistCompleteVoiceText(finalTranscript);
        parseVoice(finalTranscript, finalChunk: true);
      }
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = widget.kind == 'مشتری'
        ? ((c['notes']?.text.trim().isNotEmpty == true) ? c['notes']!.text.trim() : (c['request']?.text.trim() ?? ''))
        : widget.kind == 'پیگیری'
            ? (c['description']?.text.trim() ?? '')
            : (voiceTranscriptController.text.trim().isNotEmpty
                ? voiceTranscriptController.text.trim()
                : (c['features']?.text.trim() ?? ''));
    recognized = '';
    voiceTransferredFields.clear();
    try {
      if (!speechInitialized) {
        final ok = await speech.initialize(
          onStatus: (status) {
            if (status == 'done' || status == 'notListening') {
              Future.delayed(const Duration(milliseconds: 450), () {
                if (!mounted || !listening) return;
                final finalTranscript = [voiceBase, recognized]
                    .where((part) => part.trim().isNotEmpty)
                    .join(' ')
                    .trim();
                if (finalTranscript.isNotEmpty) {
                  _persistCompleteVoiceText(finalTranscript);
                  parseVoice(finalTranscript, finalChunk: true);
                }
                recognized = '';
                if (mounted) setState(() => listening = false);
              });
            }
          },
          onError: (error) {
            final finalTranscript = [voiceBase, recognized]
                .where((part) => part.trim().isNotEmpty)
                .join(' ')
                .trim();
            if (finalTranscript.isNotEmpty) {
              _persistCompleteVoiceText(finalTranscript);
              parseVoice(finalTranscript, finalChunk: true);
            }
            recognized = '';
            if (mounted) {
              setState(() => listening = false);
              final code = error.errorMsg.toLowerCase();
              final message = code.contains('no_match') || code.contains('no-match')
                  ? 'صدای واضحی تشخیص داده نشد؛ متن‌های قبلی حفظ شدند. کمی نزدیک‌تر و شمرده‌تر صحبت کن.'
                  : 'تشخیص صدا با خطا روبه‌رو شد؛ متن‌های قبلی حفظ شدند. دوباره تلاش کن. ($code)';
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
            }
          },
        );
        if (!ok) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
          return;
        }
        speechInitialized = true;
      }
      final locales = await speech.locales();
      String? persianLocaleId;
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa' || id.startsWith('fa_')) {
          persianLocaleId = locale.localeId;
          break;
        }
      }
      final systemLocale = persianLocaleId == null ? await speech.systemLocale() : null;
      final systemId = systemLocale?.localeId.toLowerCase().replaceAll('-', '_') ?? '';
      final localeId = persianLocaleId ??
          ((systemId == 'fa' || systemId.startsWith('fa_')) ? systemLocale!.localeId : null);
      if (localeId == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('زبان فارسی در سرویس تشخیص گفتار گوشی فعال نیست. زبان فارسی را در تنظیمات تایپ صوتی یا Google Speech Services فعال کن.'),
            duration: Duration(seconds: 5),
          ));
        }
        return;
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          final chunk = result.recognizedWords.trim();
          if (result.finalResult) {
            if (chunk.isNotEmpty) {
              voiceBase = [voiceBase, chunk].where((x) => x.trim().isNotEmpty).join(' ');
              // Parse the entire accumulated session, not only the latest
              // speech-engine final segment. This preserves every area spoken
              // across pauses and separate recognition results.
              parseVoice(voiceBase, finalChunk: true);
            }
            recognized = '';
          } else {
            // Transfer complete field phrases while the user is still speaking.
            // Number-only partial hypotheses (for example "7" before "74 متر")
            // do not match because every numeric field requires its unit/label.
            recognized = result.recognizedWords;
            if (chunk.isNotEmpty) parseVoice(chunk);
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          _persistCompleteVoiceText(combined);
          // Voice-filled fields stay protected from subsequent speech but remain
          // editable manually in their respective text fields.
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

  // A field filled by voice is protected from later voice chunks, but stays
  // editable in its TextField. Manually entered values are never overwritten.
  void _setVoiceField(String key, String value, {bool append = false}) {
    final controller = c[key];
    final clean = value.trim();
    if (controller == null || clean.isEmpty) return;
    final current = controller.text.trim();
    // Only location fields may accumulate multiple spoken areas. All other
    // populated fields remain protected from later voice commands.
    String next;
    if (append && (key == 'address' || key == 'preferredArea')) {
      final currentNormalized = _normalizeAreaName(current);
      final incomingNormalized = _normalizeAreaName(clean);
      if (currentNormalized.contains(incomingNormalized)) return;
      if (current.isNotEmpty && incomingNormalized.contains(currentNormalized)) {
        next = clean;
      } else {
        next = current.isEmpty ? clean : '$current، $clean';
      }
    } else {
      if (current.isNotEmpty) return;
      next = clean;
    }
    if (next == current) return;
    controller.text = next;
    voiceLockedFields.add(key);
    voiceTransferredFields.add(key);
    voiceFieldValues[key] = next;
    scheduleDraftSave();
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
    for (final token in text.replaceAll('و', ' ').split(RegExp(r'\s+'))) {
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

  String _amountFromSpeech(String text) {
    // A plain property number (e.g. "۸۵ متر، دو خواب") is not a price.
    // Require explicit monetary context before converting speech to a price.
    final hasMoneyContext = RegExp(
      r'(?:میلیارد|میلیون|هزار|تومان|قیمت|متری|هر\s*متر)',
    ).hasMatch(text);
    if (!hasMoneyContext) return '';
    final parsed = spokenAmountToman(text);
    if (parsed > 0) return parsed.toString();
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final m = RegExp(r'(?:قیمت|متری|هر متر)\s*([0-9]{5,})').firstMatch(t);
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

  String parseVoice(String s, {bool finalChunk = false}) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null) _setVoiceField(key, m.group(1) ?? '');
    }
    if (widget.kind == 'فایل') {
      // تشخیص خودکار منبع فایل از گفتار؛ عبارت‌های رایج و نام پلتفرم‌ها پوشش داده می‌شوند.
      final sourceRules = <String, List<String>>{
        'دیوار': ['دیوار','از دیوار','توی دیوار','داخل دیوار'],
        'کانال تلگرام': ['کانال تلگرام','تلگرام','از تلگرام','کانال'],
        'بله': ['نرم افزار بله','نرم‌افزار بله','اپلیکیشن بله','برنامه بله','از بله','توی بله'],
        'سایت یا نرم‌افزار بله': ['سایت بله','وب سایت بله','وب‌سایت بله'],
        'سایت کاشانو': ['کاشانو','سایت کاشانو','از کاشانو'],
        'املاک پلاس': ['املاک پلاس','املاک‌پلاس','از املاک پلاس'],
        'همکار': ['همکار','از همکار','فایل همکار'],
        'فایل دفتر': ['فایل دفتر','از فایل دفتر','دفتر فایل'],
      };
      for (final entry in sourceRules.entries) {
        if (entry.value.any((phrase) => text.contains(phrase))) {
          _setVoiceField('source', entry.key);
          break;
        }
      }
      const numberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد|اول|اولین|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم)';
      final numberToken = '([0-9]+|$numberWords(?:\\s+و\\s+$numberWords)?)';
      const numberValues = <String, int>{
        'یک':1,'یه':1,'دو':2,'سه':3,'چهار':4,'پنج':5,'شش':6,'شیش':6,'هفت':7,'هشت':8,'نه':9,
        'ده':10,'یازده':11,'دوازده':12,'سیزده':13,'چهارده':14,'پانزده':15,'شانزده':16,
        'هفده':17,'هجده':18,'هیجده':18,'نوزده':19,'بیست':20,'سی':30,'چهل':40,'پنجاه':50,
        'شصت':60,'هفتاد':70,'هشتاد':80,'نود':90,'صد':100,'دویست':200,'سیصد':300,
        'چهارصد':400,'پانصد':500,'ششصد':600,'هفتصد':700,'هشتصد':800,'نهصد':900,
        'اول':1,'اولین':1,'دوم':2,'سوم':3,'چهارم':4,'پنجم':5,'ششم':6,'هفتم':7,'هشتم':8,'نهم':9,'دهم':10,
      };
      int spokenNumber(String value) {
        final numeric = int.tryParse(value);
        if (numeric != null) return numeric;
        return value.split(RegExp(r'\s+و\s+|\s+')).fold<int>(0, (sum, token) => sum + (numberValues[token] ?? 0));
      }
      void matchNumber(String key, String suffix, {String? prefix}) {
        final pattern = prefix == null ? '$numberToken\\s*$suffix' : '$prefix\\s*$numberToken';
        final found = RegExp(pattern).firstMatch(text);
        if (found != null && c[key] != null) {
          _setVoiceField(key, spokenNumber(found.group(1)! ).toString());
        }
      }
      matchNumber('area', 'متر');
      matchNumber('bedrooms', r'خواب(?:ه)?');
      matchNumber('floor', '', prefix: 'طبقه');
      matchNumber('buildingFloors', r'طبقه(?:\s*ساختمان|\s*کل)?');
      matchNumber('unitCount', 'واحد');
      matchNumber('buildingAge', r'سال(?:ه)?');
      final facade = RegExp(r'(سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر)').firstMatch(s);
      if (facade != null) {
        final value = facade.group(1)!.replaceAll(RegExp(r'\s+'), ' ').trim();
        _setVoiceField('facade', value.contains('مرمر') ? 'مرمر' : value);
      }
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            _setVoiceField('pricePerMeter', _toman(n));
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) _setVoiceField('price', _toman(n * area));
          } else {
            _setVoiceField('price', _toman(n));
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        _setVoiceField('owner', owner.group(1)!.trim());
      }
      if (s.contains('فول امکانات') || s.contains('تمام امکانات')) {
        for (final k in ['parking','elevator','storage','balcony']) { _setVoiceField(k, 'دارد'); }
      }
      for (final entry in {'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
        if (s.contains(entry.value + ' ندارد') || s.contains('بدون ' + entry.value)) { _setVoiceField(entry.key, 'ندارد'); }
        else if (s.contains(entry.value + ' دارد') || s.contains('دارای ' + entry.value)) { _setVoiceField(entry.key, 'دارد'); }
      }
      for (final entry in {'renovation':['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],'direction':['جنوبی','شمالی','شرقی','غربی']}.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty) _setVoiceField(entry.key, found.first);
      }
      {
        // Normalize Persian/Arabic letter variants and spacing before matching locations.
        final addressSpeech = s
            .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
            .replaceAll('ۀ', 'ه').replaceAll('ة', 'ه')
            .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ').trim();
        // Parse addresses on partial and final results; Android speech engines
        // may stop without returning a final recognition callback.
        const places = [
          'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
          'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
          'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
          'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق',
          'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری',
          'سردار جنگل','میرزابابایی','شهرک هما','شهرک نفت','باغ فیض',
          'جنت‌آباد','جنت آباد','همیلا','پونک','گیشا','شهران','اباذر',
          'کمالی','بنفشه'
        ];
        void addAddress(String raw) {
          var value = raw.trim();
          value = value.replaceFirst(RegExp(r'^(?:در|محدوده(?: آدرس| درخواستی| مورد نظر| ملک| فایل)?|محله|آدرس(?: کامل)?|واقع در|لوکیشن(?: ملک| فایل| آدرس)?|موقعیت(?: ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*'), '');
          value = value.replaceFirst(RegExp(r'^ملک\s+'), '');
          value = value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '');
          value = value.replaceFirst(RegExp(r'[،؛,:：\s]+$'), '');
          if (value.isEmpty || value.length < 3) return;
          _setVoiceField('address', value, append: true);
        }
        String cleanAddressTail(String raw) {
          var value = raw.trim();
          final stop = RegExp(
            r'(?:[0-9]+\s*متر|[0-9]+\s*خواب|طبقه\s*[0-9]+|[0-9]+\s*واحد|قیمت|بودجه|میلیارد|میلیون|فول امکانات|تمام امکانات|پارکینگ|آسانسور|انباری|بالکن|سن بنا|بازسازی|مالک|شماره تماس|متراژ|متری|تعداد خواب|قیمت کل|قیمت هر متر)'
          ).firstMatch(value);
          if (stop != null) value = value.substring(0, stop.start);
          return value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '')
              .replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
        }

        // First capture explicitly spoken address/location phrases, including
        // streets, alleys and building details not present in the known-area list.
        final explicitAddresses = RegExp(
          r'(?:آدرس(?: کامل| اصلی| ملک| کاری)?|محدوده(?: آدرس(?: کامل| ملک)?| درخواستی| مورد نظر| ملک| فایل)?|محله|واقع در|لوکیشن(?: اصلی| ملک| فایل| آدرس)?|موقعیت(?: اصلی| ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*([^.!؟\n]+)'
        ).allMatches(addressSpeech);
        for (final match in explicitAddresses) {
          addAddress(cleanAddressTail(match.group(1) ?? ''));
        }

        // Also recognize known neighborhoods even when the speaker does not
        // introduce them with the word "address" or "location".
        final placeHits = <MapEntry<int, String>>[];
        for (final place in places) {
          var from = 0;
          while (from < addressSpeech.length) {
            final at = addressSpeech.indexOf(place, from);
            if (at < 0) break;
            if (!placeHits.any((hit) => hit.key == at)) {
              placeHits.add(MapEntry(at, place));
            }
            from = at + place.length;
          }
        }
        placeHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < placeHits.length; i++) {
          final hit = placeHits[i];
          final end = i + 1 < placeHits.length ? placeHits[i + 1].key : addressSpeech.length;
          final tail = cleanAddressTail(
            addressSpeech.substring((hit.key + hit.value.length).clamp(0, end).toInt(), end)
          );
          addAddress(tail.isEmpty ? hit.value : '${hit.value}، $tail');
        }
      }
    } else if (widget.kind == 'مشتری') {
      final phone = RegExp(r'(09[0-9]{9})').firstMatch(text);
      if (phone != null) _setVoiceField('phone', phone.group(1)!);
      // Prefer the shared money-phrase parser for customer budgets. It extracts
      // the amount even when the transcript continues with words such as
      // «خرید» or «تومان» (e.g. «سی و هشت میلیارد خرید»).
      final parsedBudget = extractCustomerBudgetToman(s) ?? spokenAmountToman(text);
      if (parsedBudget != null && parsedBudget > 0) {
        _setVoiceField('budget', formatCustomerBudgetToman(parsedBudget));
      }
      // Extract minimum requested area into the structured Request field,
      // while preserving the original full dictation in Notes below.
      const areaNumberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final minimumAreaMatch = RegExp(
        r'(?:حداقل(?:\\s*متراژ)?\\s*|از\\s*)?([0-9]+|' + areaNumberWords +
        r'(?:\\s+و\\s+' + areaNumberWords + r')?)\\s*متر\\s*(?:به\\s*بالا|و\\s*بیشتر|به\\s*بیشتر)?'
      ).firstMatch(text);
      if (minimumAreaMatch != null &&
          (RegExp(r'حداقل|به\\s*بالا|بیشتر').hasMatch(text))) {
        final rawArea = minimumAreaMatch.group(1)!.trim();
        final minimumArea = int.tryParse(rawArea) ?? _persianNumberWords(rawArea);
        if (minimumArea > 0) {
          _setVoiceField('request', 'حداقل متراژ: $minimumArea متر به بالا');
        }
      }
      if (s.contains('خانم')) _setVoiceField('gender', 'خانم');
      if (s.contains('آقای') || s.contains('اقای') || s.contains('آقا')) _setVoiceField('gender', 'آقا');
      if (finalChunk) {
        // Keep the full spoken customer location phrase, including multiple areas.
        final explicitArea = RegExp(
          r'(?:محدوده(?: درخواستی| درخواست| مورد نظر)?|لوکیشن(?: مشتری)?|موقعیت(?: مشتری)?)\s*(?:مشتری)?\s*[:：]?\s*([^.!؟\n]+)'
        ).firstMatch(s);
        if (explicitArea != null) {
          var requested = explicitArea.group(1)!.trim();
          final stop = RegExp(r'(?:بودجه|قیمت|تا سقف|خرید|فروش|آپارتمان|خانه|تلفن|شماره تماس|[0-9]+\s*متر|[0-9]+\s*خواب)').firstMatch(requested);
          if (stop != null) requested = requested.substring(0, stop.start).trim();
          requested = requested.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '').replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
          if (requested.isNotEmpty) _setVoiceField('preferredArea', requested, append: true);
        }
        const areas = customerPreferredVoiceAreas;
        final areaHits = <MapEntry<int, String>>[];
        for (final area in areas) {
          var from = 0;
          while (from < s.length) {
            final at = s.indexOf(area, from);
            if (at < 0) break;
            if (!areaHits.any((hit) => hit.key == at)) areaHits.add(MapEntry(at, area));
            from = at + area.length;
          }
        }
        areaHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < areaHits.length; i++) {
          final hit = areaHits[i];
          final end = i + 1 < areaHits.length ? areaHits[i + 1].key : s.length;
          var tail = s.substring((hit.key + hit.value.length).clamp(0, end)).trim();
          final stop = RegExp(r'(?:[0-9]+ *متر|[0-9]+ *خواب|قیمت|بودجه|میلیارد|میلیون|تلفن|شماره تماس|خرید|فروش|آپارتمان|خانه|تا سقف)').firstMatch(tail);
          if (stop != null) tail = tail.substring(0, stop.start).trim();
          tail = tail.replaceFirst(RegExp(r'^[،؛,:： ]+'), '').trim();
          tail = tail.replaceFirst(RegExp(r'[،؛,:： ]+$'), '').trim();
          final fullArea = tail.isEmpty ? hit.value : '${hit.value}، $tail';
          _setVoiceField('preferredArea', fullArea, append: true);
        }
      }
      final spokenGrade = customerGradeFromVoice(s);
      if (spokenGrade != null) _setVoiceField('grade', spokenGrade);
      // Wait for the final transcript so a partial first name cannot lock
      // the field before the surname arrives in the next speech chunk.
      if (finalChunk) {
        final name = extractSpokenFullName(s);
        if (name != null) _setVoiceField('name', name);
      }
    } else if (widget.kind == 'پیگیری') {
      match('phone', r'(09[0-9]{9})');
      if (s.contains('مالک')) _setVoiceField('person', 'مالک');
      else if (s.contains('مشتری')) _setVoiceField('person', 'مشتری');
      if (s.contains('بازدید')) _setVoiceField('type', 'بازدید');
      else if (s.contains('کارشناسی')) _setVoiceField('type', 'کارشناسی');
      else if (s.contains('مذاکره')) _setVoiceField('type', 'مذاکره');
      else if (s.contains('تماس')) _setVoiceField('type', 'تماس');
      else if (s.contains('سایر')) _setVoiceField('type', 'سایر');
      final titledPerson = RegExp(r'(?:آقای|آقا|خانم)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final namedPerson = RegExp(r'(?:برای|با|مالک|مشتری)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final personName = titledPerson ?? namedPerson;
      if (personName != null) _setVoiceField('personName', personName.group(1)!.trim());
      // The description field intentionally retains the complete transcript;
      // this optional phrase fills the separate subject field.
      final explicitSubject = RegExp(r'(?:موضوع|عنوان پیگیری)\s*[:：]?\s*([^،؛.!؟\n]{2,70})').firstMatch(s);
      if (explicitSubject != null) {
        _setVoiceField('subject', explicitSubject.group(1)!.trim());
      }
    }
    return s;
  }

  String _removeTransferredVoiceParts(String source) {
    var remaining = source;
    void remove(RegExp pattern) {
      remaining = remaining.replaceAll(pattern, ' ');
    }

    // Only remove source phrases for fields that were actually populated by
    // voice. Existing/manual values are deliberately left in the transcript.
    if (voiceTransferredFields.contains('phone') || voiceTransferredFields.contains('ownerPhone')) {
      remove(RegExp(r'09[0-9]{9}'));
    }
    if (widget.kind == 'فایل') {
      const n = r'(?:[0-9]+|یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final specs = <String, String>{
        'area': n + r'\s*متر',
        'bedrooms': n + r'\s*خواب(?:ه)?',
        'floor': r'طبقه\s*' + n,
        'buildingFloors': n + r'\s*طبقه(?:\s*ساختمان|\s*کل)?',
        'unitCount': n + r'\s*واحد',
        'buildingAge': n + r'\s*سال(?:ه)?',
      };
      for (final entry in specs.entries) {
        if (voiceTransferredFields.contains(entry.key)) remove(RegExp(entry.value));
      }
      if (voiceTransferredFields.contains('price') || voiceTransferredFields.contains('pricePerMeter')) {
        remove(RegExp(r'(?:قیمت|متری|هر متر)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
        remove(RegExp(r'(?:قیمت|متری|هر متر)\s*(?:یک|یه|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده)\s*(?:میلیارد|میلیون|هزار)'));
      }
      if (voiceTransferredFields.contains('facade')) remove(RegExp(r'سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر'));
      if (voiceTransferredFields.contains('owner')) remove(RegExp(r'(?:مالک|به نام آقای|آقای)\s*[آ-یءئ\u200c ]{2,30}'));
      if (['parking','elevator','storage','balcony'].any(voiceTransferredFields.contains)) {
        remove(RegExp(r'فول امکانات|تمام امکانات|پارکینگ(?:\s*(?:دارد|ندارد))?|آسانسور(?:\s*(?:دارد|ندارد))?|انباری(?:\s*(?:دارد|ندارد))?|بالکن(?:\s*(?:دارد|ندارد))?|بدون\s*(?:پارکینگ|آسانسور|انباری|بالکن)|دارای\s*(?:پارکینگ|آسانسور|انباری|بالکن)'));
      }
      if (voiceTransferredFields.contains('renovation')) remove(RegExp(r'بازسازی کامل|فول بازسازی|بازسازی شده|بازسازی'));
      if (voiceTransferredFields.contains('direction')) remove(RegExp(r'جنوبی|شمالی|شرقی|غربی'));
      if (voiceTransferredFields.contains('features')) {
        for (final phrase in _voiceHighlights(source).split('،').map((x) => x.trim()).where((x) => x.isNotEmpty)) {
          remove(RegExp(RegExp.escape(phrase)));
        }
      }
      if (voiceTransferredFields.contains('address')) {
        remove(RegExp(r'(?:آدرس|واقع در|محدوده(?: درخواستی| مورد نظر| ملک| فایل)?|محله)\s*[:：]?\s*[^،؛.!؟\n]{3,65}'));
        remove(RegExp(r'پونک|جنت‌آباد|جنت آباد|سردار جنگل|همیلا|شهرک نفت|شهرک هما|میرزابابایی|گیشا|اشرفی اصفهانی|بلوار فردوس|بنفشه|کمالی'));
      }
    } else if (widget.kind == 'مشتری') {
      if (voiceTransferredFields.contains('budget')) remove(RegExp(r'(?:بودجه|قیمت|تا سقف)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
      if (voiceTransferredFields.contains('name')) remove(RegExp(r'(?:خانم|آقای|اقای|آقا|مشتری|اسمش|نامش)\s*[آ-یءئ\u200c]{2,20}(?:\s+(?!بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه)[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('gender')) remove(RegExp(r'خانم|آقای|اقای|آقا'));
      if (voiceTransferredFields.contains('preferredArea')) remove(RegExp(r'پونک|همیلا|جنت‌آباد|جنت آباد|سردار جنگل|شهرک نفت|شهرک هما|گیشا|کمالی|بنفشه|میرزابابایی|اشرفی اصفهانی|بلوار فردوس|شهران'));
      if (voiceTransferredFields.contains('grade')) remove(RegExp(r'طلایی|نزدیک معامله|قرمز|مشتری داغ|داغ|زرد|مشتری گرم|گرم|خاکستری|مشتری سرد|سرد'));
    } else {
      if (voiceTransferredFields.contains('personName')) remove(RegExp(r'(?:آقای|آقا|خانم|برای|با|مالک|مشتری)\s*[آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('person')) remove(RegExp(r'مالک|مشتری'));
      if (voiceTransferredFields.contains('type')) remove(RegExp(r'بازدید|کارشناسی|مذاکره|تماس|سایر'));
    }
    return remaining
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*[،؛]\s*([،؛]\s*)+'), '، ')
        .replaceAll(RegExp(r'^[\s،؛.!؟]+|[\s،؛.!؟]+$'), '')
        .trim();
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

  Future<void> chooseTaskDate() async {
    final today = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    final limit = today.addDays(366);
    Jalali visibleMonth = today.copy(day: 1);
    final existing = (c['date']?.text ?? '').split('-');
    if (existing.length == 3) {
      final y = int.tryParse(existing[0]) ?? 0;
      final m = int.tryParse(existing[1]) ?? 0;
      final d = int.tryParse(existing[2]) ?? 0;
      try {
        if (y >= 1300 && y < 1700) visibleMonth = Jalali(y, m, 1);
        else if (y >= 1900) visibleMonth = Jalali.fromDateTime(DateTime(y, m, d)).copy(day: 1);
      } catch (_) {}
    }
    final picked = await showDialog<Jalali>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final first = Jalali(visibleMonth.year, visibleMonth.month, 1);
          final offset = first.weekDay - 1;
          final days = first.monthLength;
          return AlertDialog(
            title: Row(children: [
              IconButton(onPressed: visibleMonth.year == today.year && visibleMonth.month == today.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(-1); }), icon: const Icon(Icons.chevron_right)),
              Expanded(child: Text('${visibleMonth.formatter.mN} ${visibleMonth.year}', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold))),
              IconButton(onPressed: visibleMonth.year == limit.year && visibleMonth.month == limit.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(1); }), icon: const Icon(Icons.chevron_left)),
            ]),
            content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Row(children: [
                Expanded(child: Center(child: Text('ش'))), Expanded(child: Center(child: Text('ی'))),
                Expanded(child: Center(child: Text('د'))), Expanded(child: Center(child: Text('س'))),
                Expanded(child: Center(child: Text('چ'))), Expanded(child: Center(child: Text('پ'))),
                Expanded(child: Center(child: Text('ج'))),
              ]),
              const SizedBox(height: 8),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 7, mainAxisSpacing: 4, crossAxisSpacing: 4),
                itemCount: offset + days,
                itemBuilder: (_, index) {
                  if (index < offset) return const SizedBox.shrink();
                  final day = index - offset + 1;
                  final date = Jalali(visibleMonth.year, visibleMonth.month, day);
                  final disabled = date < today || date > limit;
                  return FilledButton.tonal(
                    onPressed: disabled ? null : () => Navigator.pop(dialogContext, date),
                    style: FilledButton.styleFrom(padding: EdgeInsets.zero, minimumSize: Size.zero),
                    child: Text(day.toString()),
                  );
                },
              ),
            ])),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف'))],
          );
        },
      ),
    );
    if (picked != null) {
      c['date']?.text = '${picked.year.toString().padLeft(4,'0')}-${picked.month.toString().padLeft(2,'0')}-${picked.day.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> chooseTaskTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (picked != null) {
      c['time']?.text = '${picked.hour.toString().padLeft(2,'0')}:${picked.minute.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> pasteAndParseFileText() async {
    final controller = TextEditingController();
    final pasted = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('متن کامل فایل را وارد کن'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(controller: controller, autofocus: true, minLines: 8, maxLines: 14,
            decoration: const InputDecoration(hintText: 'متن آگهی را اینجا Paste کن؛ متن اصلی بدون تغییر حفظ می‌شود.', alignLabelWithHint: true)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('استخراج اطلاعات')),
        ],
      ),
    );
    if (pasted == null || pasted.trim().isEmpty || !mounted) return;
    sourceText = pasted;
    voiceTranscriptController.text = pasted;
    final parsed = parseFileListing(pasted);
    for (final entry in parsed.entries) {
      final field = c[entry.key];
      if (field != null && field.text.trim().isEmpty) field.text = entry.value;
    }
    c['features']?.text = pasted;
    _recalculatePricePerMeter();
    scheduleDraftSave();
    if (mounted) setState(() {});
  }

  Future<void> save() async {
    draftFinalized = true;
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
      data['sourceText'] = sourceText.isNotEmpty ? sourceText : voiceTranscriptController.text;
      data['features'] = sourceText.isNotEmpty ? sourceText : (data['features'] ?? '');
      data['address'] = mergeFileAddress(data['address'], widget.old?['addressDetails']);
      data.remove('addressDetails');
    }
    if (widget.kind == 'فایل') {
      final area = double.tryParse((data['area'] ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
      final totalPrice = money(data['price']);
      if (totalPrice > 0) data['price'] = _toman(totalPrice);
      data['pricePerMeter'] = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    } else {
      final n = money(data['pricePerMeter']);
      if (n > 0) data['pricePerMeter'] = _toman(n);
    }
    if (widget.kind == 'مشتری' && (data['grade'] ?? '').toString().isEmpty) data['grade'] = 'خاکستری';
    data.remove('heating');
    data.remove('cooling');
    data['media'] = media;
    data['_recordKind'] = widget.kind;
    final now = DateTime.now();
    data['recordId'] = (widget.old?['recordId'] ?? now.microsecondsSinceEpoch.toString()).toString();
    data['createdAt'] = widget.old?['createdAt'] ?? now.toIso8601String();
    data['updatedAt'] = now.toIso8601String();
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
    }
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
      if (widget.kind == 'فایل') ...[
        OutlinedButton.icon(onPressed: pasteAndParseFileText, icon: const Icon(Icons.content_paste_search), label: const Text('چسباندن متن کامل فایل و استخراج خودکار')),
        if (sourceText.isNotEmpty) Text('متن اصلی فایل حفظ شده و قفل است.', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 12)),
        AnimatedBuilder(
          animation: c['address']!,
          builder: (context, _) {
            final address = c['address']!.text.trim();
            if (address.isEmpty) return const SizedBox.shrink();
            final normalized = address
                .replaceAll('ي', 'ی')
                .replaceAll('ك', 'ک')
                .replaceAll('آ', 'ا')
                .replaceAll(RegExp(r'[\s‌ـ]+'), '');
            final fixedColor = fileCardColor(address);
            final ribbonColor = fixedColor ?? Theme.of(context).colorScheme.surfaceContainerHighest;
            final textColor = fixedColor == null
                ? Theme.of(context).colorScheme.onSurface
                : fixedColor.computeLuminance() < 0.40
                    ? Colors.white
                    : const Color(0xFF241D12);
            return Container(
              height: 62,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Theme.of(context).dividerColor.withOpacity(.45)),
              ),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned(
                    top: 8,
                    right: 12,
                    child: Transform.rotate(
                      angle: -0.075,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 280),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                        decoration: BoxDecoration(
                          color: ribbonColor,
                          borderRadius: const BorderRadius.only(
                            topRight: Radius.circular(12),
                            bottomLeft: Radius.circular(12),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(.16),
                              blurRadius: 5,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Text(
                          address,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(
                            color: textColor,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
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
      if (widget.kind != 'مشتری' && recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),

      const SizedBox(height: 8),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: widget.kind == 'فایل' && k == 'source'
          ? DropdownButtonFormField<String>(
              value: ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('منبع پیدا کردن این فایل را انتخاب کن'),
              items: const ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'type'
          ? DropdownButtonFormField<String>(
              value: ['کارشناسی','بازدید','تماس','مذاکره','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('نوع کار پیگیری را انتخاب کن'),
              items: const ['کارشناسی','بازدید','تماس','مذاکره','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'person'
          ? DropdownButtonFormField<String>(value: ['مشتری','مالک'].contains(c[k]?.text) ? c[k]!.text : 'مشتری', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'مشتری', child: Text('پیگیری مشتری')), DropdownMenuItem(value: 'مالک', child: Text('پیگیری مالک'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); } })
          : widget.kind == 'پیگیری' && k == 'priority'
          ? DropdownButtonFormField<String>(value: ['فوری','بالا','عادی'].contains(c[k]?.text) ? c[k]!.text : 'عادی', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'فوری', child: Text('فوری')), DropdownMenuItem(value: 'بالا', child: Text('بالا')), DropdownMenuItem(value: 'عادی', child: Text('عادی'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } })
          : widget.kind == 'مشتری' && k == 'gender'
          ? DropdownButtonFormField<String>(value: ['خانم','آقا'].contains(c[k]?.text) ? c[k]!.text : null, decoration: InputDecoration(labelText: labels[k]), hint: const Text('تشخیص خودکار با ویس یا انتخاب دستی'), items: const [DropdownMenuItem(value: 'خانم', child: Text('خانم')), DropdownMenuItem(value: 'آقا', child: Text('آقا'))], onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); })
          : widget.kind == 'مشتری' && k == 'grade'
          ? DropdownButtonFormField<String>(
              value: ['طلایی','قرمز','زرد','خاکستری'].contains(c[k]?.text) ? c[k]!.text : 'خاکستری',
              decoration: InputDecoration(labelText: labels[k]),
              items: const [
                DropdownMenuItem(value: 'طلایی', child: Text('طلایی - نزدیک به معامله')),
                DropdownMenuItem(value: 'قرمز', child: Text('قرمز - مشتری داغ')),
                DropdownMenuItem(value: 'زرد', child: Text('زرد - مشتری گرم')),
                DropdownMenuItem(value: 'خاکستری', child: Text('خاکستری - مشتری سرد')),
              ],
              onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } },
            )
          : TextField(
          controller: c[k],
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && (k == 'pricePerMeter' || (k == 'features' && sourceText.isNotEmpty))),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea','result'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true, suffixIcon: widget.kind == 'پیگیری' && k == 'date' ? const Icon(Icons.calendar_month) : widget.kind == 'پیگیری' && k == 'time' ? const Icon(Icons.access_time) : null),
          onChanged: (_) { voiceLockedFields.remove(k); voiceFieldValues.remove(k); if (widget.kind == 'فایل' && (k == 'area' || k == 'price')) _recalculatePricePerMeter(); scheduleDraftSave(); },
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
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(tooltip: 'انتخاب به‌عنوان تصویر اصلی', icon: Icon(e.key == 0 ? Icons.star : Icons.star_border, color: e.key == 0 ? Colors.amber : null), onPressed: () { setState(() { final selected = media.removeAt(e.key); media.insert(0, selected); }); scheduleDraftSave(); }),
                IconButton(tooltip: 'حذف رسانه', icon: const Icon(Icons.close), onPressed: () { setState(() => media.removeAt(e.key)); scheduleDraftSave(); }),
              ]),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}


class RecordPreviewPage extends StatelessWidget {
  final String kind;
  final Map<String, dynamic> record;
  final Future<void> Function(String) onCall;
  const RecordPreviewPage({super.key, required this.kind, required this.record, required this.onCall});

  String _createdDate() {
    final parsed = DateTime.tryParse((record['createdAt'] ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    return '$date - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  String _createdDateTimeFromRaw(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd} - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  List<String> _details() {
    if (kind == 'فایل') return [
      'متراژ: ${record['area'] ?? '-'} متر',
      'تعداد خواب: ${record['bedrooms'] ?? '-'}',
      'طبقه واحد: ${record['floor'] ?? '-'}',
      'تعداد طبقات ساختمان: ${record['buildingFloors'] ?? '-'}',
      'تعداد واحد در ساختمان: ${record['unitCount'] ?? '-'}',
      'سن بنا: ${record['buildingAge'] ?? '-'}',
      'نمای ساختمان: ${record['facade'] ?? '-'}',
      'قیمت کل: ${record['price'] ?? '-'}',
      'قیمت هر متر: ${record['pricePerMeter'] ?? '-'}',
      'محل فایل‌یابی / منبع استخراج: ${record['source'] ?? '-'}',
      'آدرس کامل: ${mergeFileAddress(record['address'], record['addressDetails'])}',
      'پارکینگ: ${record['parking'] ?? '-'} | آسانسور: ${record['elevator'] ?? '-'}',
      'انباری: ${record['storage'] ?? '-'} | بالکن: ${record['balcony'] ?? '-'}',
      'امکانات: ${record['features'] ?? '-'}',
      'مالک: ${record['owner'] ?? '-'}',
      'شماره مالک: ${record['ownerPhone'] ?? '-'}',
      'تاریخ ثبت اولیه: ${_createdDateTimeFromRaw(record['createdAt'])}',
      'آخرین بروزرسانی: ${_createdDateTimeFromRaw(record['updatedAt'] ?? record['createdAt'])}',
    ];
    if (kind == 'مشتری') return [
      'نام: ${record['name'] ?? '-'}',
      'جنسیت: ${record['gender'] ?? '-'}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'بودجه: ${record['budget'] ?? '-'}',
      'محدوده درخواستی: ${record['preferredArea'] ?? '-'}',
      'درخواست: ${record['request'] ?? '-'}',
      'درجه مشتری: ${record['grade'] ?? 'خاکستری'}',
      'توضیحات: ${record['notes'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
    ];
    return [
      'عنوان: ${record['subject'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
      'نوع پیگیری: ${record['type'] ?? '-'}',
      'مربوط به: ${record['person'] ?? '-'} ${record['personName'] ?? ''}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'تاریخ: ${record['date'] ?? '-'}',
      'ساعت: ${record['time'] ?? '-'}',
      'وضعیت: ${record['completed'] == true ? 'انجام‌شده' : 'در انتظار'}',
      'شرح: ${record['description'] ?? '-'}',
    ];
  }

  @override
  Widget build(BuildContext context) {
    final media = List<String>.from(record['media'] ?? const []);
    return Scaffold(
      appBar: AppBar(
        title: Text(kind == 'فایل' ? 'پیش‌نمایش فایل ملک' : kind == 'مشتری' ? 'پیش‌نمایش مشتری' : 'پیش‌نمایش پیگیری'),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.edit),
            label: const Text('ویرایش'),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        if (media.isNotEmpty) ...[
          SizedBox(
            height: 270,
            child: PageView.builder(
              itemCount: media.length,
              itemBuilder: (_, index) => _PreviewMedia(path: media[index]),
            ),
          ),
          const SizedBox(height: 8),
          Center(child: Text('رسانه ${media.length} مورد | برای دیدن مورد بعدی ورق بزن')),
          const SizedBox(height: 14),
        ] else if (kind == 'فایل') ...[
          Container(height: 170, decoration: BoxDecoration(color: tiffany.withOpacity(.25), borderRadius: BorderRadius.circular(14)), child: const Icon(Icons.apartment, size: 64, color: brand)),
          const SizedBox(height: 14),
        ],
        Card(child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(kind == 'فایل' ? '${record['area'] ?? '-'} متر | ${record['bedrooms'] ?? '-'} خواب' : kind == 'مشتری' ? (record['name'] ?? 'مشتری').toString() : (record['subject'] ?? 'پیگیری').toString(), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const Divider(height: 22),
            ..._details().map((line) => Padding(padding: const EdgeInsets.only(bottom: 9), child: Text(line, style: const TextStyle(fontSize: 14, height: 1.4)))),
            if (kind == 'فایل' && (record['ownerPhone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['ownerPhone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم با مالک'))),
            if (kind != 'فایل' && (record['phone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['phone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم'))),
          ]),
        )),
      ]),
    );
  }
}

class _FullscreenVideoPage extends StatefulWidget {
  final String path;
  const _FullscreenVideoPage({required this.path});

  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  late final VideoPlayerController controller;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    controller = VideoPlayerController.file(File(widget.path));
    controller.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      controller.play();
    }).catchError((_) {
      if (mounted) setState(() => failed = true);
    });
    controller.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_refresh);
    controller.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  String _time(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final ready = controller.value.isInitialized;
    final duration = ready ? controller.value.duration : Duration.zero;
    final position = ready ? controller.value.position : Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: failed
            ? const Center(child: Text('پخش این ویدئو ممکن نشد.', style: TextStyle(color: Colors.white)))
            : !ready
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      Center(
                        child: AspectRatio(
                          aspectRatio: controller.value.aspectRatio > 0 ? controller.value.aspectRatio : 16 / 9,
                          child: VideoPlayer(controller),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: IconButton.filledTonal(
                          tooltip: 'بستن تمام صفحه',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 8,
                        child: Row(
                          children: [
                            IconButton.filled(
                              onPressed: () => controller.value.isPlaying ? controller.pause() : controller.play(),
                              icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow),
                            ),
                            const SizedBox(width: 8),
                            Text(_time(position), style: const TextStyle(color: Colors.white)),
                            Expanded(
                              child: Slider(
                                value: currentMs,
                                max: maxMs,
                                onChanged: (value) => controller.seekTo(Duration(milliseconds: value.round())),
                              ),
                            ),
                            Text(_time(duration), style: const TextStyle(color: Colors.white)),
                          ],
                        ),
                      ),
                    ],
                  ),
      ),
    );
  }
}

class _PreviewMedia extends StatefulWidget {
  final String path;
  const _PreviewMedia({required this.path});
  @override
  State<_PreviewMedia> createState() => _PreviewMediaState();
}

class _PreviewMediaState extends State<_PreviewMedia> {
  VideoPlayerController? controller;
  bool failed = false;

  bool get _isImage => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(widget.path);
  bool get _isVideo => RegExp(r'\.(mp4|mov|m4v|3gp|mkv)$', caseSensitive: false).hasMatch(widget.path);

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      controller = VideoPlayerController.file(File(widget.path));
      controller!.initialize().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {
        if (mounted) setState(() => failed = true);
      });
    }
  }

  @override
  void dispose() {
    controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isImage) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: InteractiveViewer(
          child: Image.file(
            File(widget.path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image, size: 56)),
          ),
        ),
      );
    }
    if (_isVideo) {
      if (failed) return const Center(child: Text('پخش این ویدئو ممکن نشد.'));
      if (controller == null || !controller!.value.isInitialized) {
        return const Center(child: CircularProgressIndicator());
      }
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          alignment: Alignment.center,
          children: [
            AspectRatio(
              aspectRatio: controller!.value.aspectRatio,
              child: VideoPlayer(controller!),
            ),
            IconButton.filled(
              onPressed: () {
                if (controller!.value.isPlaying) {
                  controller!.pause();
                } else {
                  controller!.play();
                }
                setState(() {});
              },
              iconSize: 42,
              icon: Icon(controller!.value.isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton.filledTonal(
                tooltip: 'نمایش تمام صفحه',
                onPressed: () async {
                  await controller!.pause();
                  if (!mounted) return;
                  await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => _FullscreenVideoPage(path: widget.path),
                  ));
                  if (mounted) setState(() {});
                },
                icon: const Icon(Icons.fullscreen, size: 28),
              ),
            ),
          ],
        ),
      );
    }
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.insert_drive_file, size: 54),
          Text('پیوست صوتی یا فایل دیگر'),
        ],
      ),
    );
  }
}
), '');
  value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  final extracted = extractSpokenFullName(title);
  if (extracted != null && extracted.isNotEmpty) return extracted;
  return value;
}

String? customerGradeFromVoice(String input) {
  final text = input.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  if (!RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)').hasMatch(text)) return null;
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:طلایی|نزدیک\s*معامله)').hasMatch(text)) return 'طلایی';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:قرمز|داغ)').hasMatch(text)) return 'قرمز';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:زرد|گرم)').hasMatch(text)) return 'زرد';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:خاکستری|سرد)').hasMatch(text)) return 'خاکستری';
  return null;
}

String? phoneContactCategory(String name) {
  final normalized = name
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[\u200c\s]+'), ' ')
      .trim();
  if (normalized.contains('مالک')) return 'مالک';
  if (normalized.contains('خرید')) return 'مشتری';
  return null;
}

const Map<String, int> _spokenPersianNumbers = <String, int>{
  'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5,
  'شش': 6, 'شیش': 6, 'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10,
  'یازده': 11, 'دوازده': 12, 'سیزده': 13, 'چهارده': 14,
  'پانزده': 15, 'شانزده': 16, 'هفده': 17, 'هجده': 18,
  'هیجده': 18, 'نوزده': 19, 'بیست': 20, 'سی': 30, 'چهل': 40,
  'پنجاه': 50, 'شصت': 60, 'هفتاد': 70, 'هشتاد': 80, 'نود': 90,
  'صد': 100, 'دویست': 200, 'سیصد': 300, 'چهارصد': 400,
  'پانصد': 500, 'ششصد': 600, 'هفتصد': 700, 'هشتصد': 800,
  'نهصد': 900,
};

int _spokenNumberValue(String token) {
  final digits = token.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  final normalizedDigits = digits
      .replaceAll('۰','0').replaceAll('۱','1').replaceAll('۲','2')
      .replaceAll('۳','3').replaceAll('۴','4').replaceAll('۵','5')
      .replaceAll('۶','6').replaceAll('۷','7').replaceAll('۸','8')
      .replaceAll('۹','9').replaceAll('٠','0').replaceAll('١','1')
      .replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7')
      .replaceAll('٨','8').replaceAll('٩','9');
  return int.tryParse(normalizedDigits) ?? _spokenPersianNumbers[digits] ?? 0;
}

/// Converts spoken Persian money into Toman. A remainder after "میلیارد"
/// without an explicit unit is interpreted as millions (e.g. 47 billion + 500
/// means 47.5 billion), matching common real-estate speech.
int spokenAmountToman(String input) {
  final normalized = input
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll('٬', ' ').replaceAll(',', ' ')
      .replaceAll('،', ' ').replaceAll('و', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final tokens = normalized.split(' ').where((x) => x.isNotEmpty).toList();
  var total = 0;
  var current = 0;
  var lastScale = 0;
  var foundScale = false;
  for (final token in tokens) {
    final number = _spokenNumberValue(token);
    if (number > 0) {
      current += number;
      continue;
    }
    if (token == 'میلیارد' || token == 'میلیون' || token == 'هزار') {
      final scale = token == 'میلیارد'
          ? 1000000000
          : token == 'میلیون' ? 1000000 : 1000;
      total += (current == 0 ? 1 : current) * scale;
      current = 0;
      lastScale = scale;
      foundScale = true;
    }
  }
  if (current > 0) {
    total += current * (lastScale == 1000000000 ? 1000000 : 1);
  }
  if (foundScale) return total;
  return _spokenNumberValue(normalized);
}

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';
final ValueNotifier<bool> darkMode = ValueNotifier<bool>(false);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Tehran'));
  await _initializeClientNotifications();
  final prefs = await SharedPreferences.getInstance();
  darkMode.value = prefs.getBool('taj_dark_mode') ?? false;
  runApp(const TajMahalApp());
}

class TajMahalApp extends StatelessWidget {
  const TajMahalApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: darkMode,
    builder: (context, isDark, _) => MaterialApp(
      title: 'تاج محل پونک',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa'),
      supportedLocales: const [Locale('fa'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: Brightness.light),
        scaffoldBackgroundColor: const Color(0xFFD2E0D7),
        textTheme: ThemeData.light().textTheme.apply(bodyColor: const Color(0xFF18332D), displayColor: const Color(0xFF18332D)),
        primaryTextTheme: ThemeData.light().primaryTextTheme.apply(bodyColor: const Color(0xFF163B36), displayColor: const Color(0xFF163B36)),
        iconTheme: const IconThemeData(color: Color(0xFF24483F)),
        appBarTheme: const AppBarTheme(backgroundColor: tiffany, foregroundColor: Color(0xFF163B36), centerTitle: true),
        cardTheme: CardThemeData(color: Colors.white, surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFFB7C9BE)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: Colors.white, hintStyle: const TextStyle(color: Color(0xFF687B73)), labelStyle: const TextStyle(color: Color(0xFF36564C)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
      ),
      darkTheme: ThemeData(
        useMaterial3: true, brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF75B9A6), brightness: Brightness.dark).copyWith(
          surface: const Color(0xFF293832), onSurface: const Color(0xFFF1F5F2),
          onSurfaceVariant: const Color(0xFFC1D0C8), surfaceContainerHighest: const Color(0xFF43564F),
        ),
        scaffoldBackgroundColor: const Color(0xFF344640),
        textTheme: ThemeData.dark().textTheme.apply(bodyColor: const Color(0xFFF1F5F2), displayColor: const Color(0xFFF1F5F2)),
        primaryTextTheme: ThemeData.dark().primaryTextTheme.apply(bodyColor: Colors.white, displayColor: Colors.white),
        iconTheme: const IconThemeData(color: Color(0xFFD7E8E0)),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF40574E), foregroundColor: Colors.white, centerTitle: true),
        cardTheme: CardThemeData(color: const Color(0xFF43564F), surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFF60776C)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: const Color(0xFF293832), hintStyle: const TextStyle(color: Color(0xFFB6C7BE)), labelStyle: const TextStyle(color: Color(0xFFD4E3DC)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
        dividerColor: const Color(0xFF60776C),
      ),
      home: const MainPage(),
    ),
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

// Customer-first matching: accept files within 5 billion toman below
// or above the customer's budget. Location, area and features are not filters.
const int clientBudgetMatchRangeToman = 3000000000;

String _normalizeAreaName(String value) => value
    .replaceAll('ي', 'ی')
    .replaceAll('ك', 'ک')
    .replaceAll('آ', 'ا')
    .replaceAll(RegExp(r'[\s‌ـ\-]+'), '');

String fileNeighborhoodLabel(dynamic rawAddress) {
  final address = (rawAddress ?? '').toString().trim();
  final normalized = _normalizeAreaName(address);
  const known = <String>[
    'سازمان برنامه شمالی', 'جنت‌آباد شمالی', 'جنت‌آباد جنوبی',
    'جنت‌آباد مرکزی', 'چهار دیواری', 'سردار جنگل', 'شهرک نفت',
    'شهرک هما', 'باغ فیض', 'سازمان برنامه', 'اباذر', 'شهر زیبا',
    'شهران', 'فردوس', 'همیلا', 'پونک', 'میرزابابایی', 'گیشا',
  ];
  for (final name in known) {
    if (normalized.contains(_normalizeAreaName(name))) return name;
  }
  final firstPart = address.split(RegExp(r'[،,؛]')).first.trim();
  return firstPart.isEmpty ? address : firstPart;
}

Color? fileCardColor(String rawAddress) {
  final address = _normalizeAreaName(rawAddress);
  if (address.contains('نفت') || address.contains('چهاردیواری')) {
    return const Color(0xFFE67E22);
  }
  if (['شهرکهما', 'همیلا', 'پونک'].any(address.contains)) {
    return const Color(0xFFE5BD55);
  }
  if (address.contains('جنتاباد') &&
      ['شمالی', 'جنوبی', 'مرکزی'].any(address.contains)) {
    return const Color(0xFF287A50);
  }
  return null;
}

String fileCardAmenities(Map<String, dynamic> record) {
  const labels = <String, String>{
    'parking': 'پارکینگ',
    'elevator': 'آسانسور',
    'storage': 'انباری',
    'balcony': 'بالکن',
  };
  final available = labels.entries
      .where((entry) => (record[entry.key] ?? '').toString().trim() == 'دارد')
      .map((entry) => entry.value)
      .toList();
  return available.isEmpty ? 'امکانات ثبت نشده' : available.join(' | ');
}

String mergeFileAddress(dynamic address, dynamic legacyDetails) {
  final main = (address ?? '').toString().trim();
  final details = (legacyDetails ?? '').toString().trim();
  if (details.isEmpty) return main;
  if (main.isEmpty) return details;
  if (_normalizeAreaName(main).contains(_normalizeAreaName(details))) return main;
  return '$main، $details';
}

int clientBudgetDifference(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return 0x7fffffffffffffff;
  return (totalPrice - budget).abs();
}

bool matchesClientBudgetRecords(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return false;
  return (totalPrice - budget).abs() <= clientBudgetMatchRangeToman;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  static const MethodChannel _contactChannel = MethodChannel('taj_mahal/contacts');
  static const EventChannel _contactEvents = EventChannel('taj_mahal/contacts/events');
  StreamSubscription<dynamic>? _contactSubscription;
  bool _contactWatcherStarted = false;
  bool _dailyBackupInProgress = false;
  bool _matchingCacheReady = false;
  final Map<String, List<String>> _matchingFileIdsByClient = <String, List<String>>{};
  final Map<String, List<String>> _matchingClientIdsByFile = <String, List<String>>{};
  final Map<String, Map<String, dynamic>> _matchingFilesById = <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _matchingClientsById = <String, Map<String, dynamic>>{};

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Do not re-query the entire Android address book on every app resume.
      // Contact import runs once after the initial data load.
      _archiveExpiredFiles();
    }
  }

  Future<void> _startContactWatcher() async {
    if (_contactWatcherStarted) return;
    _contactWatcherStarted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      // This timestamp is set once on first activation. Android queries only
      // contacts changed after it; it never imports the existing address book.
      var activation = prefs.getInt('taj_contacts_activation_ms');
      if (activation == null) {
        activation = DateTime.now().millisecondsSinceEpoch;
        await prefs.setInt('taj_contacts_activation_ms', activation);
      }
      _contactSubscription ??= _contactEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is List) _importContactRows(event);
        },
        onError: (Object error) => debugPrint('Contact watcher error: $error'),
      );
      final rows = await _contactChannel.invokeListMethod<dynamic>(
        'startWatchingContacts',
        <String, dynamic>{'since': activation},
      ) ?? <dynamic>[];
      await _importContactRows(rows);
    } catch (e) {
      debugPrint('Contact watcher start failed: $e');
      _contactWatcherStarted = false;
    }
  }

  Future<void> _importContactRows(List<dynamic> rows) async {
    if (rows.isEmpty || !mounted) return;
    var changed = false;
    final knownPhones = <String>{};
    for (final record in <Map<String, dynamic>>[...clients, ...owners]) {
      final value = (record['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '');
      if (value.length >= 7) knownPhones.add(value);
    }
    for (final rawContact in rows) {
      if (rawContact is! Map) continue;
      final phone = (rawContact['phone'] ?? '').toString().trim();
      final normalized = phone.replaceAll(RegExp(r'[^0-9+]'), '');
      if (normalized.length < 7 || !knownPhones.add(normalized)) continue;
      final name = (rawContact['name'] ?? '').toString().trim();
      final category = phoneContactCategory(name);
      if (category == null) continue; // Ignore rental and unrelated contacts.
      final now = DateTime.now().toIso8601String();
      final contactRecord = <String, dynamic>{
        'name': name,
        'phone': phone,
        'sourceContactId': (rawContact['contactId'] ?? '').toString(),
        'recordId': 'contact_$normalized',
        'createdAt': now,
        'updatedAt': now,
        'media': <String>[],
      };
      _logDailyActivity('مخاطب جدید از گوشی وارد شد', '$name | تماس: $phone | دسته: $category', category: 'مخاطبین');
      if (category == 'مالک') {
        owners.insert(0, contactRecord);
      } else {
        contactRecord['grade'] = 'خاکستری';
        contactRecord['isDraft'] = true;
        contactRecord['draftSource'] = 'phone_contact';
        clients.insert(0, contactRecord);
        await _scheduleClientReminder(contactRecord);
      }
      changed = true;
    }
    if (changed) {
      await persist();
      if (mounted) setState(() {});
    }
  }

  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> owners = [];
  List<Map<String, dynamic>> dailyLogs = [];
  List<Map<String, dynamic>> tasks = [];
  String fileSearch = '';
  String fileNeighborhood = 'همه محله‌ها';
  String fileBedrooms = 'همه خواب‌ها';
  String fileDateFilter = 'همه تاریخ‌ها';
  String fileSort = 'جدیدترین';
  String fileMinArea = '';
  String fileMaxArea = '';
  String fileMinPrice = '';
  String fileMaxPrice = '';
  String fileFloor = '';
  String fileYear = '';
  String fileParking = 'همه';
  String fileElevator = 'همه';
  String fileStorage = 'همه';
  String fileBalcony = 'همه';
  bool showTaskHistory = false;
  bool showArchivedFiles = false;
  final TextEditingController fileSearchController = TextEditingController();

  Future<void> _callPhone(String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (!await launchUrl(uri)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن شماره‌گیر ممکن نشد.')));
      }
    } catch (error) {
      debugPrint('Taj Mahal call action failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('شماره‌گیر گوشی در دسترس نیست.')));
    }
  }

  Future<void> toggleTheme() async {
    darkMode.value = !darkMode.value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('taj_dark_mode', darkMode.value);
  }

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); load(); }

  @override
  void dispose() {
    _contactSubscription?.cancel();
    fileSearchController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(dataKey);
    final rawFilters = p.getString('taj_file_filters_v1');
    if (rawFilters != null) {
      try {
        final saved = jsonDecode(rawFilters) as Map<String, dynamic>;
        fileSearch = (saved['search'] ?? '').toString();
        fileSearchController.text = fileSearch;
        fileNeighborhood = (saved['neighborhood'] ?? 'همه محله‌ها').toString();
        fileBedrooms = (saved['bedrooms'] ?? 'همه خواب‌ها').toString();
        fileDateFilter = (saved['dateFilter'] ?? 'همه تاریخ‌ها').toString();
        fileSort = (saved['sort'] ?? 'جدیدترین').toString();
        fileMinArea = (saved['minArea'] ?? '').toString();
        fileMaxArea = (saved['maxArea'] ?? '').toString();
        fileMinPrice = (saved['minPrice'] ?? '').toString();
        fileMaxPrice = (saved['maxPrice'] ?? '').toString();
        fileFloor = (saved['floor'] ?? '').toString();
        fileYear = (saved['year'] ?? '').toString();
        fileParking = (saved['parking'] ?? 'همه').toString();
        fileElevator = (saved['elevator'] ?? 'همه').toString();
        fileStorage = (saved['storage'] ?? 'همه').toString();
        fileBalcony = (saved['balcony'] ?? 'همه').toString();
      } catch (error) {
        debugPrint('Taj Mahal file filters restore failed: $error');
      }
    }
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        owners = (d['owners'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        dailyLogs = (d['dailyLogs'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (error) {
        debugPrint('Taj Mahal data loading failed: $error');
      }
    }
    await _archiveExpiredFiles();
    if (mounted) setState(() => busy = false);
    await _startContactWatcher();
  }

  Future<void> _archiveExpiredFiles() async {
    final now = DateTime.now();
    var changed = false;
    for (final file in files) {
      if (file['archived'] == true) continue;
      final createdAt = DateTime.tryParse((file['createdAt'] ?? '').toString());
      if (createdAt == null) continue;
      if (now.difference(createdAt).inDays >= 60) {
        file['archived'] = true;
        file['archivedAt'] = now.toIso8601String();
        _logDailyActivity('فایل به‌صورت خودکار بایگانی شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
        changed = true;
      }
    }
    if (!changed) return;
    _matchingCacheReady = false;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> restoreArchivedFile(Map<String, dynamic> file) async {
    file['archived'] = false;
    file.remove('archivedAt');
    _logDailyActivity('فایل از بایگانی بازگردانده شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
    _refreshMatchingForFile(file);
    await persist();
    if (mounted) setState(() {});
  }

  void _logDailyActivity(String title, String detail, {String category = 'فعالیت'}) {
    final now = DateTime.now();
    dailyLogs.insert(0, <String, dynamic>{
      'recordId': 'activity_${now.microsecondsSinceEpoch}',
      'date': _jalaliTodayKey(),
      'createdAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
      'text': detail.trim().isEmpty ? title : '$title\n$detail',
      'category': category,
      'isAutomatic': true,
    });
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    final encoded = jsonEncode({'files': files, 'clients': clients, 'owners': owners, 'dailyLogs': dailyLogs, 'tasks': tasks});
    final written = await p.setString(dataKey, encoded);
    if (!written) throw StateError('حافظه گوشی ذخیره اطلاعات را تأیید نکرد.');
    final readBack = p.getString(dataKey);
    if (readBack != encoded) {
      throw StateError('بررسی دوباره اطلاعات ذخیره‌شده با اطلاعات اصلی یکسان نیست.');
    }
    // Keep the interactive save path short. The full daily snapshot is written
    // asynchronously so large media collections cannot block the filing screen.
    unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
      debugPrint('Automatic local backup failed: $error');
    }));
  }

  // Write the existing v1 JSON backup format incrementally. Media bytes are
  // base64-encoded in chunks so a large photo/video collection is never loaded
  // into one giant in-memory Map<String, String>.
  Future<void> _writeBackupFile(File target) async {
    // Snapshot record metadata so the exported database and media paths belong
    // to one consistent point in time while files are streamed to disk.
    final fileSnapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final clientSnapshot = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final ownerSnapshot = owners.map((item) => Map<String, dynamic>.from(item)).toList();
    final dailyLogSnapshot = dailyLogs.map((item) => Map<String, dynamic>.from(item)).toList();
    final taskSnapshot = tasks.map((item) => Map<String, dynamic>.from(item)).toList();
    final mediaPaths = <String>{};
    for (final record in <Map<String, dynamic>>[...fileSnapshot, ...clientSnapshot, ...ownerSnapshot, ...taskSnapshot]) {
      for (final rawPath in List<String>.from(record['media'] ?? const [])) {
        final path = rawPath.trim();
        if (path.isNotEmpty) mediaPaths.add(path);
      }
    }

    final temp = File('${target.path}.partial_${DateTime.now().microsecondsSinceEpoch}');
    final sink = temp.openWrite();
    try {
      sink.write('{"format":"taj-mahal-poonak-backup","version":1,');
      sink.write('"createdAt":');
      sink.write(jsonEncode(DateTime.now().toIso8601String()));
      sink.write(',"data":');
      sink.write(jsonEncode({'files': fileSnapshot, 'clients': clientSnapshot, 'owners': ownerSnapshot, 'dailyLogs': dailyLogSnapshot, 'tasks': taskSnapshot}));
      sink.write(',"media":{');

      var first = true;
      for (final path in mediaPaths) {
        final mediaFile = File(path);
        if (!await mediaFile.exists()) {
          throw FileSystemException('رسانه ثبت‌شده پیدا نشد؛ پشتیبان کامل ساخته نشد.', path);
        }
        if (!first) sink.write(',');
        first = false;
        sink.write(jsonEncode(path));
        sink.write(':"');
        final encoder = base64.encoder.startChunkedConversion(
          StringConversionSink.fromStringSink(sink),
        );
        await for (final chunk in mediaFile.openRead()) {
          encoder.add(chunk);
        }
        encoder.close();
        sink.write('"');
      }
      sink.write('}}');
      await sink.flush();
      await sink.close();

      final check = await temp.open();
      try {
        final length = await check.length();
        if (length < 80) throw const FormatException('فایل پشتیبان خروجی ناقص است.');
        final header = await check.read(48);
        await check.setPosition(length - 2);
        final tail = await check.read(2);
        final headerText = utf8.decode(header, allowMalformed: true);
        final tailText = utf8.decode(tail, allowMalformed: true);
        if (!headerText.contains('taj-mahal-poonak-backup') || tailText != '}}') {
          throw const FormatException('بررسی سلامت فایل پشتیبان خروجی ناموفق بود.');
        }
      } finally {
        await check.close();
      }

      // Preserve the previous backup until the complete replacement is ready.
      File? previous;
      if (await target.exists()) {
        previous = File('${target.path}.previous_${DateTime.now().microsecondsSinceEpoch}');
        await target.rename(previous.path);
      }
      try {
        await temp.rename(target.path);
        if (previous != null && await previous.exists()) await previous.delete();
      } catch (_) {
        if (previous != null && await previous.exists() && !await target.exists()) {
          await previous.rename(target.path);
        }
        rethrow;
      }
    } catch (_) {
      await sink.close();
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  Future<void> _writeDailyLocalBackup() async {
    if (_dailyBackupInProgress) return;
    _dailyBackupInProgress = true;
    try {
      final root = await getApplicationDocumentsDirectory();
      final dir = Directory('${root.path}/taj_mahal_backups');
      if (!await dir.exists()) await dir.create(recursive: true);
      final now = tz.TZDateTime.now(tz.local);
      final day = Jalali.fromDateTime(now);
      final name = 'backup_${day.year}_${day.month.toString().padLeft(2, '0')}_${day.day.toString().padLeft(2, '0')}.json';
      await _writeBackupFile(File('${dir.path}/$name'));
    } finally {
      _dailyBackupInProgress = false;
    }
  }

  Future<void> exportBackup() async {
    File? stagedBackup;
    try {
      final now = DateTime.now();
      final fileName = 'taj_mahal_backup_${now.year}_${now.month}_${now.day}.json';
      // Build and verify the complete backup inside app-private temporary storage
      // before opening Android's document picker. This keeps incomplete exports
      // away from the destination selected by the user.
      final tempDir = await getTemporaryDirectory();
      stagedBackup = File('${tempDir.path}/$fileName');
      await _writeBackupFile(stagedBackup);

      final uri = await _backupStorageChannel.invokeMethod<String>(
        'createBackupDocument',
        <String, dynamic>{'fileName': fileName},
      );
      if (uri == null || uri.isEmpty) return;

      final copiedBytes = await _backupStorageChannel.invokeMethod<int>(
        'copyBackupToUri',
        <String, dynamic>{'sourcePath': stagedBackup.path, 'uri': uri},
      );
      final expectedBytes = await stagedBackup.length();
      if (copiedBytes == null || copiedBytes != expectedBytes) {
        throw StateError('تطبیق حجم فایل پشتیبان با مقصد ناموفق بود.');
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('نسخه پشتیبان کامل ذخیره شد.'),
        duration: Duration(seconds: 5),
      ));
    } catch (error, stack) {
      debugPrint('Backup export failed: $error\\n$stack');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ساخت نسخه پشتیبان ناموفق بود: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (stagedBackup != null) {
        try {
          if (await stagedBackup.exists()) await stagedBackup.delete();
        } catch (cleanupError) {
          debugPrint('Backup staging cleanup failed: $cleanupError');
        }
      }
    }
  }

  Future<void> importBackup() async {
    String? restoredMediaDir;
    var progressDialogShown = false;
    try {
      final picked = await FilePicker.platform.pickFiles(
        // Android document providers can report large JSON backups as octet-stream
        // and dim or hide them when a strict JSON MIME filter is applied. Let the
        // user select the backup, then validate its contents in the restore isolate.
        type: FileType.any,
        withData: false,
      );
      if (picked == null || picked.files.isEmpty) return;
      final backupPath = picked.files.single.path;
      if (backupPath == null || backupPath.isEmpty) {
        throw StateError('مسیر فایل پشتیبان در دسترس نیست؛ فایل را ابتدا در حافظه گوشی ذخیره کن.');
      }

      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
              SizedBox(width: 16),
              Expanded(child: Text('در حال بررسی و بازیابی نسخه پشتیبان...\nلطفاً برنامه را نبند.')),
            ],
          ),
        ),
      );
      progressDialogShown = true;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final root = await getApplicationDocumentsDirectory();
      // Parsing the large JSON and extracting base64 media happens in a worker
      // isolate. The current live records remain untouched until all files have
      // been restored and the new database payload has been verified.
      final restored = await compute(restoreBackupSnapshot, <String, dynamic>{
        'backupPath': backupPath,
        'rootPath': root.path,
      });
      restoredMediaDir = restored['mediaDirPath'] as String;
      final nextFiles = List<Map<String, dynamic>>.from(restored['files'] as List);
      final nextClients = List<Map<String, dynamic>>.from(restored['clients'] as List);
      final nextOwners = List<Map<String, dynamic>>.from(restored['owners'] as List);
      final nextDailyLogs = List<Map<String, dynamic>>.from(restored['dailyLogs'] as List);
      final nextTasks = List<Map<String, dynamic>>.from(restored['tasks'] as List);
      final encoded = jsonEncode({
        'files': nextFiles,
        'clients': nextClients,
        'owners': nextOwners,
        'dailyLogs': nextDailyLogs,
        'tasks': nextTasks,
      });

      final prefs = await SharedPreferences.getInstance();
      final previousStoredData = prefs.getString(dataKey);
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        // Roll back the persisted database if verification fails.
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        throw StateError('بررسی اطلاعات بازیابی‌شده ناموفق بود؛ اطلاعات قبلی حفظ شد.');
      }

      if (mounted) {
        setState(() {
          files = nextFiles;
          clients = nextClients;
          owners = nextOwners;
          dailyLogs = nextDailyLogs;
          tasks = nextTasks;
          _matchingCacheReady = false;
          _matchingFileIdsByClient.clear();
          _matchingClientIdsByFile.clear();
          _matchingFilesById.clear();
          _matchingClientsById.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی انجام شد؛ ${nextFiles.length} فایل، ${nextClients.length} مشتری و ${restored['mediaCount']} رسانه.'),
          duration: const Duration(seconds: 6),
        ));
      }
    } catch (error, stack) {
      debugPrint('Backup restore failed: $error\n$stack');
      if (restoredMediaDir != null) {
        try {
          final directory = Directory(restoredMediaDir);
          if (await directory.exists()) await directory.delete(recursive: true);
        } catch (cleanupError) {
          debugPrint('Restore staging cleanup failed: $cleanupError');
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی ناموفق بود؛ اطلاعات قبلی دست‌نخورده ماند. علت: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (progressDialogShown && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }

  Future<void> _saveFileFilters() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('taj_file_filters_v1', jsonEncode({
      'search': fileSearch, 'neighborhood': fileNeighborhood, 'bedrooms': fileBedrooms,
      'dateFilter': fileDateFilter, 'sort': fileSort, 'minArea': fileMinArea,
      'maxArea': fileMaxArea, 'minPrice': fileMinPrice, 'maxPrice': fileMaxPrice,
      'floor': fileFloor, 'year': fileYear, 'parking': fileParking,
      'elevator': fileElevator, 'storage': fileStorage, 'balcony': fileBalcony,
    }));
  }

  List<Map<String, dynamic>> listFor(String kind) {
    switch (kind) {
      case 'فایل': return files;
      case 'مشتری': return clients;
      case 'پیگیری': return tasks;
      default: throw ArgumentError.value(kind, 'kind', 'نوع پرونده نامعتبر است');
    }
  }

  Future<void> edit(String kind, {Map<String, dynamic>? old, int? index}) async {
    // Never let an unknown or mismatched form silently fall through into tasks.
    if (!const ['فایل', 'مشتری', 'پیگیری'].contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'نوع فرم نامعتبر است');
    }
    final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => RecordForm(kind: kind, old: old)));
    if (result == null) return;
    final savedKind = result['_recordKind'];
    if (savedKind != null && savedKind != kind) {
      throw StateError('نوع فرم ذخیره‌شده با بخش مقصد یکسان نیست: $savedKind / $kind');
    }
    final list = listFor(kind);
    final previousRecords = List<Map<String, dynamic>>.from(list);
    final previousDailyLogs = List<Map<String, dynamic>>.from(dailyLogs);
    if (kind == 'فایل') {
      // Commit file records to the dedicated files collection and verify the
      // SharedPreferences write before showing the new card in the UI.
      final previousFiles = files;
      final nextFiles = List<Map<String, dynamic>>.from(files);
      if (index == null) {
        nextFiles.insert(0, Map<String, dynamic>.from(result));
      } else {
        final safeIndex = nextFiles.indexWhere((item) => identical(item, old));
        final targetIndex = safeIndex >= 0 ? safeIndex : index;
        if (targetIndex < 0 || targetIndex >= nextFiles.length) {
          throw RangeError('فایل برای ویرایش در دفتر فایل‌ها پیدا نشد.');
        }
        nextFiles[targetIndex] = Map<String, dynamic>.from(result);
      }
      files = nextFiles;
      _refreshMatchingForFile(result);
      try {
        await persist();
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(dataKey);
        final decoded = saved == null ? <String, dynamic>{} : jsonDecode(saved) as Map<String, dynamic>;
        final savedFiles = (decoded['files'] as List? ?? []);
        final expectedRecordId = (result['recordId'] ?? '').toString();
        final confirmed = expectedRecordId.isNotEmpty && savedFiles.any((item) {
          if (item is! Map) return false;
          return (item['recordId'] ?? '').toString() == expectedRecordId;
        });
        if (!confirmed) throw StateError('تأیید ذخیره فایل در حافظه گوشی انجام نشد.');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('فایل با موفقیت در دفتر فایل‌ها ذخیره شد.'),
            duration: Duration(seconds: 3),
          ));
        }
      } catch (error) {
        files = previousFiles;
        debugPrint('Taj Mahal file save failed: $error');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('ذخیره فایل انجام نشد: $error'),
            duration: const Duration(seconds: 6),
          ));
        }
        return;
      }
    } else {
      setState(() { if (index == null) { list.insert(0, result); } else { list[index] = result; } });
    }
    if (kind == 'مشتری' && old != null) {
      result.remove('isDraft'); result.remove('draftSource'); result.remove('sourceContactId');
      const rank = {'خاکستری': 0, 'زرد': 1, 'قرمز': 2, 'طلایی': 3};
      final before = rank[(old['grade'] ?? 'خاکستری').toString()] ?? 0;
      final after = rank[(result['grade'] ?? 'خاکستری').toString()] ?? 0;
      if (after > before) {
        final now = DateTime.now();
        final date = _jalaliTodayKey();
        tasks.insert(0, {
          'subject': 'پیگیری مشتری ارتقایافته: ${result['name'] ?? ''}',
          'type': 'تماس', 'person': 'مشتری', 'phone': result['phone'] ?? '',
          'date': date, 'time': '', 'completed': false,
          'description': 'درجه مشتری از ${old['grade'] ?? 'خاکستری'} به ${result['grade']} تغییر کرد؛ تماس و پیگیری انجام شود.',
          'createdAt': now.toIso8601String(),
        });
      }
    }
    if (kind == 'مشتری') _refreshMatchingForClient(result);
    // ثبت مشتری و فایل فقط در آمار خانه انجام می‌شود؛ دفترچه روزانه
    // مخصوص رویدادهای عملیاتی و نتیجه پیگیری‌هاست.
    if (kind == 'پیگیری') {
      final activityTitle = 'پیگیری ${old == null ? 'ثبت شد' : 'ویرایش شد'}';
      final activityDetail = '${result['subject'] ?? 'پیگیری'} | ${result['type'] ?? ''} | ${result['date'] ?? ''} ${result['time'] ?? ''}';
      _logDailyActivity(activityTitle, activityDetail, category: 'پیگیری');
    }
    try {
      // Persist the record before scheduling optional notifications. A failure
      // in Android notification APIs must never prevent a customer from saving.
      await persist();
      final prefs = await SharedPreferences.getInstance();
      final rawSaved = prefs.getString(dataKey);
      if (rawSaved == null) throw StateError('اطلاعات در حافظه گوشی پیدا نشد.');
      final decoded = jsonDecode(rawSaved) as Map<String, dynamic>;
      final collectionName = kind == 'مشتری' ? 'clients' : kind == 'پیگیری' ? 'tasks' : 'files';
      final savedRecords = (decoded[collectionName] as List? ?? const []);
      final expectedId = (result['recordId'] ?? '').toString();
      final confirmed = expectedId.isNotEmpty && savedRecords.any((item) =>
        item is Map && (item['recordId'] ?? '').toString() == expectedId);
      if (!confirmed) throw StateError('تأیید ذخیره اطلاعات در حافظه گوشی انجام نشد.');
    } catch (error) {
      if (kind != 'فایل') {
        list
          ..clear()
          ..addAll(previousRecords);
        dailyLogs
          ..clear()
          ..addAll(previousDailyLogs);
      }
      debugPrint('Taj Mahal $kind save failed: $error');
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ذخیره $kind انجام نشد: $error'),
          duration: const Duration(seconds: 6),
        ));
      }
      return;
    }
    if (kind == 'مشتری' && index == null) {
      try {
        await _scheduleClientReminder(result);
      } catch (error) {
        // Keep the saved customer even if Android refuses to schedule a reminder.
        debugPrint('Customer reminder scheduling failed after save: $error');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('مشتری ذخیره شد؛ اما تنظیم اعلان یادآوری ناموفق بود.'),
          ));
        }
      }
    }
  }

  Future<void> moveTaskToTomorrow(Map<String, dynamic> task) async {
    final tomorrow = Jalali.fromDateTime(tz.TZDateTime.now(tz.local)).addDays(1);
    task['date'] = '${tomorrow.year.toString().padLeft(4,'0')}-${tomorrow.month.toString().padLeft(2,'0')}-${tomorrow.day.toString().padLeft(2,'0')}';
    task['completed'] = false;
    _logDailyActivity('پیگیری به فردا منتقل شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('پیگیری به فهرست فردا منتقل شد.'),
      ));
    }
  }

  Future<void> remove(String kind, int index) async {
    final list = listFor(kind);
    if (index < 0 || index >= list.length) return;
    final removed = list[index];
    if (kind == 'مشتری') await _cancelClientReminder(removed);
    if (_matchingCacheReady && kind == 'فایل') {
      final key = _matchKey(removed);
      _matchingFilesById.remove(key);
      _matchingClientIdsByFile.remove(key);
      for (final ids in _matchingFileIdsByClient.values) {
        ids.remove(key);
      }
    } else if (_matchingCacheReady && kind == 'مشتری') {
      final key = _matchKey(removed);
      _matchingClientsById.remove(key);
      _matchingFileIdsByClient.remove(key);
      for (final ids in _matchingClientIdsByFile.values) {
        ids.remove(key);
      }
    }
    setState(() => list.removeAt(index));
    final removedTitle = kind == 'فایل'
        ? '${removed['area'] ?? '-'} متر | ${removed['address'] ?? ''}'
        : kind == 'مشتری' ? '${removed['name'] ?? 'مشتری'} | ${removed['phone'] ?? '-'}'
        : '${removed['subject'] ?? 'پیگیری'}';
    _logDailyActivity('${kind} حذف شد', removedTitle, category: 'حذف');
    await persist();
  }

  // تنها معیار تطبیق: اختلاف قیمت کل فایل با بودجه مشتری حداکثر ۳ میلیارد.
  bool _matchesClientBudget(Map<String, dynamic> client, Map<String, dynamic> file) =>
      matchesClientBudgetRecords(client, file);

  String _matchKey(Map<String, dynamic> record) {
    final id = (record['recordId'] ?? '').toString().trim();
    return id.isNotEmpty ? id : 'legacy_${identityHashCode(record)}';
  }

  void _ensureMatchingCache() {
    if (_matchingCacheReady) return;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    for (final file in files.where((item) => item['archived'] != true)) {
      _matchingFilesById[_matchKey(file)] = file;
    }
    for (final client in clients.where((item) => item['isDraft'] != true)) {
      final clientKey = _matchKey(client);
      _matchingClientsById[clientKey] = client;
      final matchedFileIds = <String>[];
      for (final entry in _matchingFilesById.entries) {
        if (_matchesClientBudget(client, entry.value)) {
          matchedFileIds.add(entry.key);
          _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
        }
      }
      _matchingFileIdsByClient[clientKey] = matchedFileIds;
    }
    _matchingCacheReady = true;
  }

  void _refreshMatchingForClient(Map<String, dynamic> client) {
    if (!_matchingCacheReady) return;
    final clientKey = _matchKey(client);
    for (final ids in _matchingClientIdsByFile.values) {
      ids.remove(clientKey);
    }
    _matchingFileIdsByClient.remove(clientKey);
    _matchingClientsById.remove(clientKey);
    if (client['isDraft'] == true) return;
    _matchingClientsById[clientKey] = client;
    final matchedFileIds = <String>[];
    for (final entry in _matchingFilesById.entries) {
      if (_matchesClientBudget(client, entry.value)) {
        matchedFileIds.add(entry.key);
        _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
      }
    }
    _matchingFileIdsByClient[clientKey] = matchedFileIds;
  }

  void _refreshMatchingForFile(Map<String, dynamic> file) {
    if (!_matchingCacheReady) return;
    final fileKey = _matchKey(file);
    for (final ids in _matchingFileIdsByClient.values) {
      ids.remove(fileKey);
    }
    _matchingClientIdsByFile.remove(fileKey);
    _matchingFilesById.remove(fileKey);
    if (file['archived'] == true) return;
    _matchingFilesById[fileKey] = file;
    for (final entry in _matchingClientsById.entries) {
      if (_matchesClientBudget(entry.value, file)) {
        _matchingFileIdsByClient.putIfAbsent(entry.key, () => <String>[]).add(fileKey);
        _matchingClientIdsByFile.putIfAbsent(fileKey, () => <String>[]).add(entry.key);
      }
    }
  }

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> client) {
    _ensureMatchingCache();
    final ids = _matchingFileIdsByClient[_matchKey(client)] ?? const <String>[];
    final matches = ids.map((id) => _matchingFilesById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) {
      final difference = clientBudgetDifference(client, a).compareTo(clientBudgetDifference(client, b));
      if (difference != 0) return difference;
      return money(a['price']).compareTo(money(b['price']));
    });
    return matches;
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> file) {
    _ensureMatchingCache();
    final ids = _matchingClientIdsByFile[_matchKey(file)] ?? const <String>[];
    final matches = ids.map((id) => _matchingClientsById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) =>
      clientBudgetDifference(a, file).compareTo(clientBudgetDifference(b, file))
    );
    return matches;
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'مالکین', 'پیگیری‌ها', 'تنظیمات'];
    final dueTasks = _dueFollowUpTasks();
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold)), actions: [ValueListenableBuilder<bool>(valueListenable: darkMode, builder: (_, isDark, __) => IconButton(tooltip: isDark ? 'حالت روشن' : 'حالت تاریک', icon: Icon(isDark ? Icons.light_mode : Icons.dark_mode), onPressed: toggleTheme)), IconButton(tooltip: 'یادآور جدید', icon: const Icon(Icons.note_add), onPressed: () => edit('پیگیری')), IconButton(tooltip: 'جست‌وجوی مرکزی', icon: const Icon(Icons.search), onPressed: openGlobalSearch)]),
      body: busy ? const Center(child: CircularProgressIndicator()) : Column(children: [
        if (dueTasks.isNotEmpty) _dueFollowUpBanner(dueTasks),
        Expanded(child: IndexedStack(index: tab, children: [
          dashboard(),
          records('فایل', files),
          records('مشتری', clients),
          ownersPage(),
          records('پیگیری', tasks),
          settingsPage(),
        ])),
      ]),
      floatingActionButton: tab == 0 || tab == 3 || tab == 5 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: [
        const NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        const NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        const NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        const NavigationDestination(icon: Icon(Icons.person_outline), label: 'مالکین'),
        NavigationDestination(
          icon: Badge(
            isLabelVisible: dueTasks.isNotEmpty,
            label: Text(dueTasks.length.toString()),
            child: const Icon(Icons.event_note),
          ),
          label: 'پیگیری‌ها',
        ),
        const NavigationDestination(icon: Icon(Icons.settings), label: 'تنظیمات'),
      ]),
    );
  }

  void openGlobalSearch() {
    showDialog(context: context, builder: (dialogContext) {
      String query = '';
      return StatefulBuilder(builder: (context, refresh) {
        final q = query.trim().toLowerCase();
        final results = <Map<String, dynamic>>[];
        void addAll(String kind, List<Map<String, dynamic>> source) {
          for (final item in source) {
            final haystack = item.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
            if (q.isNotEmpty && haystack.contains(q)) results.add({'kind': kind, 'item': item});
          }
        }
        addAll('فایل', files); addAll('مشتری', clients); addAll('پیگیری', tasks);
        return AlertDialog(title: const Text('جست‌وجوی مرکزی'),
          content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(autofocus: true, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'نام، شماره، آدرس، متراژ یا قیمت...'), onChanged: (v) => refresh(() => query = v)),
            const SizedBox(height: 8),
            SizedBox(height: 300, child: q.isEmpty ? const Center(child: Text('برای جست‌وجو نام یا شماره را وارد کن.')) : results.isEmpty ? const Center(child: Text('نتیجه‌ای پیدا نشد.')) : ListView.builder(itemCount: results.length, itemBuilder: (_, i) {
              final item = results[i]['item'] as Map<String, dynamic>;
              final kind = results[i]['kind'] as String;
              final title = kind == 'فایل' ? '${item['area'] ?? '-'} متر | ${item['address'] ?? ''}' : kind == 'مشتری' ? '${item['name'] ?? 'مشتری'} | ${item['phone'] ?? ''}' : '${item['subject'] ?? 'پیگیری'} | ${item['phone'] ?? ''}';
              return ListTile(dense: true, leading: Icon(kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : Icons.event_note), title: Text(title), subtitle: Text(kind), onTap: () { Navigator.pop(dialogContext); setState(() => tab = kind == 'فایل' ? 1 : kind == 'مشتری' ? 2 : 4); edit(kind, old: item, index: listFor(kind).indexOf(item)); });
            })),
          ])), actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('بستن'))]);
      });
    });
  }

  String _tehranDayKey(DateTime value) {
    final d = tz.TZDateTime.from(value, tz.local);
    return '${d.year.toString().padLeft(4,'0')}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}';
  }

  String _createdAtJalaliLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd}';
  }

  String _createdAtDateTimeLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return 'ثبت قدیمی - ساعت نامشخص';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    final hour = tehran.hour.toString().padLeft(2, '0');
    final minute = tehran.minute.toString().padLeft(2, '0');
    return '$date - ساعت $hour:$minute';
  }

  String _jalaliTodayKey() {
    final j = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
  }

  String _normalizedTaskDateKey(dynamic raw) {
    final parts = (raw ?? '').toString().split('-');
    if (parts.length != 3) return '';
    final values = parts.map((part) => int.tryParse(part) ?? 0).toList();
    if (values[0] >= 1900) {
      final j = Jalali.fromDateTime(DateTime(values[0], values[1], values[2]));
      return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
    }
    if (values[0] >= 1300 && values[0] < 1700) {
      return '${values[0].toString().padLeft(4,'0')}-${values[1].toString().padLeft(2,'0')}-${values[2].toString().padLeft(2,'0')}';
    }
    return '';
  }

  bool _createdToday(Map<String, dynamic> item) {
    final raw = item['createdAt']?.toString() ?? '';
    final parsed = DateTime.tryParse(raw);
    return parsed != null && _tehranDayKey(parsed) == _tehranDayKey(DateTime.now());
  }

  bool _completedToday(Map<String, dynamic> task) {
    final completedAt = DateTime.tryParse((task['completedAt'] ?? '').toString());
    if (completedAt != null) return _tehranDayKey(completedAt) == _tehranDayKey(DateTime.now());
    return task['completed'] == true && _normalizedTaskDateKey(task['date']) == _jalaliTodayKey();
  }

  List<Map<String, dynamic>> _dueFollowUpTasks() {
    final today = _jalaliTodayKey();
    final now = tz.TZDateTime.now(tz.local);
    final currentMinutes = now.hour * 60 + now.minute;
    return tasks.where((task) {
      if (task['completed'] == true || task['acknowledged'] == true) return false;
      final date = _normalizedTaskDateKey(task['date']);
      if (date.isEmpty || date.compareTo(today) > 0) return false;
      if (date.compareTo(today) < 0) return true;
      var rawTime = (task['time'] ?? '').toString().trim();
      const fa = '۰۱۲۳۴۵۶۷۸۹';
      const ar = '٠١٢٣٤٥٦٧٨٩';
      for (var i = 0; i < 10; i++) {
        rawTime = rawTime.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
      }
      final parts = rawTime.split(':');
      if (parts.length != 2) return true;
      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) return true;
      return hour * 60 + minute <= currentMinutes;
    }).toList();
  }

  Future<void> _completeDueTask(Map<String, dynamic> task) async {
    final resultController = TextEditingController(text: (task['result'] ?? '').toString());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('نتیجه پیگیری'),
        content: TextField(
          controller: resultController,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: const InputDecoration(
            labelText: 'نتیجه تماس یا پیگیری',
            hintText: 'مثلاً تماس انجام شد؛ مشتری فایل را پسندید و برای بازدید فردا هماهنگ شد.',
            alignLabelWithHint: true,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ثبت نتیجه و تکمیل')),
        ],
      ),
    );
    if (confirmed != true) {
      resultController.dispose();
      return;
    }
    final result = resultController.text.trim();
    resultController.dispose();
    if (result.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('برای تکمیل پیگیری، نتیجه تماس را بنویس.'),
        ));
      }
      return;
    }
    final now = DateTime.now();
    task['result'] = result;
    task['completed'] = true;
    task['completedAt'] = now.toIso8601String();
    final detail = [
      (task['subject'] ?? task['type'] ?? 'پیگیری').toString(),
      if ((task['personName'] ?? '').toString().isNotEmpty) task['personName'].toString(),
      if ((task['phone'] ?? '').toString().isNotEmpty) task['phone'].toString(),
      if (result.isNotEmpty) 'نتیجه: $result' else 'نتیجه: بدون توضیح ثبت شد',
    ].join(' | ');
    _logDailyActivity('پیگیری انجام شد', detail, category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> _acknowledgeDueTask(Map<String, dynamic> task) async {
    task['acknowledged'] = true;
    task['acknowledgedAt'] = DateTime.now().toIso8601String();
    _logDailyActivity('اعلان پیگیری تأیید شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Widget _dueFollowUpBanner(List<Map<String, dynamic>> dueTasks) {
    return Material(
      color: const Color(0xFFFFF1C9),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.notifications_active, color: Color(0xFF8A5A00)),
              const SizedBox(width: 8),
              Expanded(child: Text('پیگیری‌های سررسیدشده: ${dueTasks.length}', style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF704900)))),
              TextButton(onPressed: () => setState(() => tab = 4), child: const Text('همه پیگیری‌ها')),
            ]),
            SizedBox(
              height: 92,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: dueTasks.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final task = dueTasks[index];
                  final person = '${task['person'] ?? ''} ${task['personName'] ?? ''}'.trim();
                  final title = (task['subject'] ?? task['type'] ?? 'پیگیری').toString();
                  final dateTime = '${task['date'] ?? '-'} | ${task['time'] ?? '-'}';
                  return Container(
                    width: 270,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFE0C77D))),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF40321A))),
                      Text('$person  •  $dateTime', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF594A31))),
                      const Spacer(),
                      Row(children: [
                        Expanded(child: Text('اولویت: ${(task['priority'] ?? 'عادی').toString()}', style: const TextStyle(fontSize: 11, color: Color(0xFF594A31)))),
                        IconButton(tooltip: 'انجام شد', visualDensity: VisualDensity.compact, onPressed: () => _completeDueTask(task), icon: const Icon(Icons.check_circle, color: Color(0xFF287A50), size: 20)),
                        IconButton(tooltip: 'تأیید و بستن اعلان', visualDensity: VisualDensity.compact, onPressed: () => _acknowledgeDueTask(task), icon: const Icon(Icons.visibility_off, color: Color(0xFF8A5A00), size: 20)),
                      ]),
                    ]),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _areaValue(dynamic value) =>
      double.tryParse((value ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;

  Future<void> _showFileFilters() async {
    final minArea = TextEditingController(text: fileMinArea);
    final maxArea = TextEditingController(text: fileMaxArea);
    final minPrice = TextEditingController(text: fileMinPrice);
    final maxPrice = TextEditingController(text: fileMaxPrice);
    final floor = TextEditingController(text: fileFloor);
    final year = TextEditingController(text: fileYear);
    var neighborhood = fileNeighborhood;
    var bedrooms = fileBedrooms;
    var dateFilter = fileDateFilter;
    var sort = fileSort;
    var parking = fileParking;
    var elevator = fileElevator;
    var storage = fileStorage;
    var balcony = fileBalcony;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        title: const Text('فیلتر فایل‌ها'),
        content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(value: neighborhood, decoration: const InputDecoration(labelText: 'محله'), items: const ['همه محله‌ها','پونک','سردار جنگل','همیلا','شهرک هما','جنت‌آباد مرکزی','جنت‌آباد جنوبی','جنت‌آباد شمالی','چهار دیواری','اباذر','شهرک نفت','باغ فیض','سازمان برنامه شمالی','سازمان برنامه','فردوس','شهران','شهر زیبا'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => neighborhood = v ?? 'همه محله‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: bedrooms, decoration: const InputDecoration(labelText: 'تعداد خواب'), items: const ['همه خواب‌ها','۱','۲','۳','۴'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => bedrooms = v ?? 'همه خواب‌ها')),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل متراژ'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر متراژ')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل قیمت'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر قیمت')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: floor, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'طبقه'))), const SizedBox(width: 8), Expanded(child: TextField(controller: year, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سن بنا')))]),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: parking, decoration: const InputDecoration(labelText: 'پارکینگ'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => parking = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: elevator, decoration: const InputDecoration(labelText: 'آسانسور'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => elevator = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: storage, decoration: const InputDecoration(labelText: 'انباری'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => storage = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: balcony, decoration: const InputDecoration(labelText: 'بالکن'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => balcony = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: dateFilter, decoration: const InputDecoration(labelText: 'تاریخ ثبت'), items: const ['همه تاریخ‌ها','امروز','۳ روز اخیر','یک هفته اخیر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => dateFilter = v ?? 'همه تاریخ‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: sort, decoration: const InputDecoration(labelText: 'مرتب‌سازی'), items: const ['جدیدترین','ارزان‌ترین','گران‌ترین','بیشترین متراژ'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => sort = v ?? 'جدیدترین')),
        ]))),
        actions: [
          TextButton(onPressed: () { minArea.clear(); maxArea.clear(); minPrice.clear(); maxPrice.clear(); floor.clear(); year.clear(); refresh(() { neighborhood='همه محله‌ها'; bedrooms='همه خواب‌ها'; parking='همه'; elevator='همه'; storage='همه'; balcony='همه'; dateFilter='همه تاریخ‌ها'; sort='جدیدترین'; }); }, child: const Text('پاک‌کردن فیلترها')),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () async { setState(() { fileNeighborhood=neighborhood; fileBedrooms=bedrooms; fileDateFilter=dateFilter; fileSort=sort; fileMinArea=minArea.text; fileMaxArea=maxArea.text; fileMinPrice=minPrice.text; fileMaxPrice=maxPrice.text; fileFloor=floor.text; fileYear=year.text; fileParking=parking; fileElevator=elevator; fileStorage=storage; fileBalcony=balcony; }); await _saveFileFilters(); if (dialogContext.mounted) Navigator.pop(dialogContext); }, child: const Text('اعمال فیلتر')),
        ],
      ),
    ));
    minArea.dispose(); maxArea.dispose(); minPrice.dispose(); maxPrice.dispose(); floor.dispose(); year.dispose();
  }

  Future<void> showDailyLogs() async {
    // Hide historical auto-entries for customer/file creation as well.
    final visibleLogs = dailyLogs.where((log) {
      final category = (log['category'] ?? '').toString();
      return category != 'مشتری' && category != 'فایل';
    }).toList();
    final todayKey = _jalaliTodayKey();
    final todayFiles = files.where(_createdToday).length;
    final todayClients = clients.where(_createdToday).length;
    final todayTasks = tasks.where((task) => _normalizedTaskDateKey(task['date']) == todayKey).length;
    final completedToday = tasks.where(_completedToday).length;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .78,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                const Expanded(child: Text('دفتر گزارش روزانه', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editDailyLog();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('یادداشت جدید'),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Align(
                alignment: Alignment.centerRight,
                child: Text('امروز: $todayFiles فایل ثبت‌شده | $todayClients مشتری | $todayTasks پیگیری | $completedToday انجام‌شده',
                  style: TextStyle(fontSize: 12, color: Theme.of(sheetContext).colorScheme.onSurfaceVariant)),
              ),
            ),
            Expanded(
              child: visibleLogs.isEmpty
                ? const Center(child: Text('هنوز گزارشی ثبت نشده است.'))
                : ListView.builder(
                    itemCount: visibleLogs.length,
                    itemBuilder: (_, index) {
                      final log = visibleLogs[index];
                      return ListTile(
                        title: Text('${log['date'] ?? ''}  |  ${log['category'] ?? 'یادداشت'}'),
                        subtitle: Text((log['text'] ?? '').toString(), maxLines: 4, overflow: TextOverflow.ellipsis),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _editDailyLog(existing: log);
                        },
                        trailing: IconButton(
                          tooltip: 'حذف گزارش',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            setState(() => dailyLogs.remove(log));
                            await persist();
                            if (sheetContext.mounted) Navigator.pop(sheetContext);
                            if (mounted) showDailyLogs();
                          },
                        ),
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _editDailyLog({Map<String, dynamic>? existing}) async {
    final controller = TextEditingController(text: (existing?['text'] ?? '').toString());
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(existing == null ? 'یادداشت روزانه جدید' : 'ویرایش گزارش روزانه'),
        content: TextField(
          controller: controller,
          minLines: 4,
          maxLines: 9,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'گزارش تماس‌ها، مذاکرات، نتیجه کارها و برنامه فردا...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ذخیره')),
        ],
      ),
    );
    if (saved == true && controller.text.trim().isNotEmpty) {
      final now = DateTime.now();
      final entry = existing ?? <String, dynamic>{
        'recordId': 'daily_${now.microsecondsSinceEpoch}',
        'createdAt': now.toIso8601String(),
      };
      entry['text'] = controller.text.trim();
      entry['date'] = existing == null ? _jalaliTodayKey() : (existing['date'] ?? _jalaliTodayKey());
      entry['updatedAt'] = now.toIso8601String();
      if (existing == null) dailyLogs.insert(0, entry);
      await persist();
      if (mounted) setState(() {});
    }
    controller.dispose();
  }

  void _showDailyReportDetails(String title, String kind, List<Map<String, dynamic>> records) {
    final ordered = List<Map<String, dynamic>>.from(records);
    if (kind == 'پیگیری') {
      ordered.sort((a, b) => ('${a['time'] ?? ''}').compareTo('${b['time'] ?? ''}'));
    } else {
      ordered.sort((a, b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .82,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
              child: Row(children: [
                Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                Text('${ordered.length} مورد', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: ordered.isEmpty
                ? const Center(child: Text('برای امروز موردی ثبت نشده است.'))
                : ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: ordered.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      final item = ordered[index];
                      final heading = kind == 'فایل'
                        ? '${item['area'] ?? '-'} متر | ${item['bedrooms'] ?? '-'} خواب'
                        : kind == 'مشتری'
                          ? (item['name'] ?? 'مشتری').toString()
                          : (item['subject'] ?? item['type'] ?? 'پیگیری').toString();
                      final subtitle = kind == 'فایل'
                        ? 'آخرین بروزرسانی: ${_createdAtDateTimeLabel(item['updatedAt'] ?? item['createdAt'])}'
                        : kind == 'مشتری'
                          ? 'بودجه: ${item['budget'] ?? '-'} | تماس: ${item['phone'] ?? '-'}\nمحدوده: ${item['preferredArea'] ?? '-'} | درجه: ${item['grade'] ?? 'خاکستری'}\nثبت: ${_createdAtDateTimeLabel(item['createdAt'])}'
                          : '${item['type'] ?? 'سایر'} | ${item['person'] ?? ''} ${item['personName'] ?? ''}\nساعت: ${item['time'] ?? '-'} | شرح: ${item['description'] ?? '-'}\nوضعیت: ${item['completed'] == true ? 'انجام‌شده' : 'در انتظار'}';
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                        leading: Icon(
                          kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : (item['completed'] == true ? Icons.check_circle : Icons.event_note),
                          color: item['completed'] == true ? Colors.green : brand,
                        ),
                        title: Text(heading, style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(subtitle, maxLines: 4, overflow: TextOverflow.ellipsis),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (((kind == 'فایل' ? item['ownerPhone'] : item['phone']) ?? '').toString().trim().isNotEmpty)
                            IconButton(tooltip: 'تماس مستقیم', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone((kind == 'فایل' ? item['ownerPhone'] : item['phone']).toString())),
                          const Icon(Icons.chevron_left),
                        ]),
                        onTap: () {
                          final originalIndex = listFor(kind).indexOf(item);
                          Navigator.pop(sheetContext);
                          if (originalIndex >= 0) openRecordPreview(kind, item, originalIndex);
                        },
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget dashboard() {
    final today = _jalaliTodayKey();
    final todaysTasks = tasks.where((t) => _normalizedTaskDateKey(t['date']) == today).toList();
    final completedTasks = tasks.where(_completedToday).toList();
    final dueOrOverdueTasks = tasks.where((t) {
      final key = _normalizedTaskDateKey(t['date']);
      return t['completed'] != true && key.isNotEmpty && key.compareTo(today) <= 0;
    }).toList();
    final todaysFiles = files.where(_createdToday).toList();
    final todaysClients = clients.where(_createdToday).toList();
    final completedInspections = completedTasks.where((t) => (t['type'] ?? '').toString() == 'کارشناسی').toList();
    final completedVisits = completedTasks.where((t) => (t['type'] ?? '').toString() == 'بازدید').toList();
    final completedCalls = completedTasks.where((t) => (t['type'] ?? '').toString() == 'تماس').toList();
    final completedNegotiations = completedTasks.where((t) => (t['type'] ?? '').toString() == 'مذاکره').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: tiffany, borderRadius: BorderRadius.circular(18)), child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('دستیار هوشمند تاج محل', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        SizedBox(height: 8), Text('مدیریت فایل‌های ملکی، مشتریان و پیگیری‌ها'),
        SizedBox(height: 12), Text('طراح و پیاده‌ساز: هاشم اسماعیلی'),
        Text('املاک تاج محل | شعبه پونک، میرزابابایی'),
      ])),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
        Expanded(child: metric('مشتری‌ها', clients.length, Icons.people)),
        Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.event_note)),
      ]),
      const SizedBox(height: 14),
      Card(child: Padding(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('گزارش عملکرد روزانه', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text('امروز: $today | برای دیدن جزئیات روی هر مورد بزن.', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _reportMetric('فایل ثبت‌شده', todaysFiles.length, () => _showDailyReportDetails('فایل‌های ثبت‌شده امروز', 'فایل', todaysFiles)),
          _reportMetric('مشتری ثبت‌شده', todaysClients.length, () => _showDailyReportDetails('مشتری‌های ثبت‌شده امروز', 'مشتری', todaysClients)),
          _reportMetric('کارهای برنامه‌ریزی‌شده', todaysTasks.length, () => _showDailyReportDetails('کارهایی که برای امروز برنامه‌ریزی شده', 'پیگیری', todaysTasks)),
          _reportMetric('کارهای انجام‌شده', completedTasks.length, () => _showDailyReportDetails('کارهایی که امروز انجام دادی', 'پیگیری', completedTasks)),
          _reportMetric('باقی‌مانده و عقب‌افتاده', dueOrOverdueTasks.length, () => _showDailyReportDetails('کارهای باقی‌مانده و عقب‌افتاده', 'پیگیری', dueOrOverdueTasks)),
          _reportMetric('کارشناسی انجام‌شده', completedInspections.length, () => _showDailyReportDetails('کارشناسی‌های انجام‌شده امروز', 'پیگیری', completedInspections)),
          _reportMetric('بازدید انجام‌شده', completedVisits.length, () => _showDailyReportDetails('بازدیدهای انجام‌شده امروز', 'پیگیری', completedVisits)),
          _reportMetric('تماس انجام‌شده', completedCalls.length, () => _showDailyReportDetails('تماس‌های انجام‌شده امروز', 'پیگیری', completedCalls)),
          _reportMetric('مذاکره انجام‌شده', completedNegotiations.length, () => _showDailyReportDetails('مذاکره‌های انجام‌شده امروز', 'پیگیری', completedNegotiations)),
        ]),
      ]))),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton.icon(
          onPressed: showDailyLogs,
          icon: const Icon(Icons.menu_book_outlined),
          label: Text('دفترچه بایگانی فعالیت‌های روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
        ),
      ),
      const SizedBox(height: 18),

    ]);
  }

  Widget ownersPage() {
    final grouped = <String, Map<String, dynamic>>{};
    for (final savedOwner in owners) {
      final name = (savedOwner['name'] ?? '').toString().trim();
      final phone = (savedOwner['phone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
    }
    for (final file in files) {
      final name = (file['owner'] ?? '').toString().trim();
      final phone = (file['ownerPhone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      final owner = grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
      (owner['files'] as List<Map<String, dynamic>>).add(file);
    }
    final entries = grouped.values.toList()
      ..sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));
    if (entries.isEmpty) return const Center(child: Padding(
      padding: EdgeInsets.all(24),
      child: Text('هنوز مالکی ثبت نشده است. هنگام ثبت فایل، نام و شماره مالک را وارد کن تا در این دفتر نمایش داده شود.'),
    ));
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final owner = entries[index];
        final ownerFiles = List<Map<String, dynamic>>.from(owner['files'] as List);
        return Card(
          margin: const EdgeInsets.only(bottom: 9),
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text((owner['name'] ?? 'مالک').toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: Text('تماس: ${owner['phone'] ?? '-'} | تعداد فایل: ${ownerFiles.length}'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if ((owner['phone'] ?? '').toString().trim().isNotEmpty)
                IconButton(tooltip: 'تماس مستقیم با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(owner['phone'].toString())),
              IconButton(
              tooltip: 'ثبت پیگیری برای مالک',
              icon: const Icon(Icons.add_alert, color: brand),
              onPressed: () => edit('پیگیری', old: {
                'subject': 'پیگیری مالک: ${owner['name']}',
                'type': 'تماس',
                'person': 'مالک',
                'personName': owner['name'],
                'phone': owner['phone'],
              }),
            ),
            ]),
          ),
        );
      },
    );
  }

  Widget settingsPage() => ListView(padding: const EdgeInsets.all(16), children: [
    Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Row(children: [Icon(Icons.backup, color: brand), SizedBox(width: 8), Text('نسخه پشتیبان و بازیابی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16))]),
      const SizedBox(height: 8),
      const Text('پس از ذخیره تغییرات، یک نسخه روزانه داخل حافظه خصوصی همین گوشی به‌روزرسانی می‌شود. برای نگهداری در Google Drive، فایل خروجی را ذخیره کن و محل Drive را در پنجره انتخاب فایل برگزین.'),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton.icon(onPressed: exportBackup, icon: const Icon(Icons.save_alt), label: const Text('ساخت و ذخیره پشتیبان')),
        OutlinedButton.icon(onPressed: importBackup, icon: const Icon(Icons.restore), label: const Text('بازیابی نسخه پشتیبان')),
      ]),
    ]))),
    const SizedBox(height: 10),
    Card(child: ValueListenableBuilder<bool>(
      valueListenable: darkMode,
      builder: (_, isDark, __) => SwitchListTile(
        secondary: Icon(isDark ? Icons.dark_mode : Icons.light_mode, color: brand),
        title: const Text('حالت تاریک و روشن'),
        subtitle: Text(isDark ? 'حالت تاریک فعال است' : 'حالت روشن فعال است'),
        value: isDark,
        onChanged: (_) => toggleTheme(),
      ),
    )),
    const SizedBox(height: 10),
    const Card(child: ListTile(
      leading: Icon(Icons.info_outline, color: brand),
      title: Text('دستیار هوشمند تاج محل'),
      subtitle: Text('نسخه خصوصی اندروید | طراح و پیاده‌ساز: هاشم اسماعیلی'),
    )),
  ]);

  Widget _reportMetric(String title, int value, VoidCallback onTap) => Material(
    color: brand.withOpacity(.10),
    borderRadius: BorderRadius.circular(10),
    child: InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$title: $value', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          const SizedBox(width: 5),
          const Icon(Icons.open_in_new, size: 13),
        ]),
      ),
    ),
  );

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty && kind != 'فایل' && kind != 'پیگیری') return Center(child: Text('هنوز موردی ثبت نشده است.'));
    var ordered = List<Map<String, dynamic>>.from(list);
    if (kind == 'فایل') {
      ordered = ordered.where((r) => (r['archived'] == true) == showArchivedFiles).toList();
      final q = fileSearch.trim().toLowerCase();
      ordered = ordered.where((r) {
        final hay = r.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
        if (q.isNotEmpty && !hay.contains(q)) return false;
        if (fileNeighborhood != 'همه محله‌ها') {
          final fullAddress = mergeFileAddress(r['address'], r['addressDetails']);
          final normalizedAddress = _normalizeAreaName(fullAddress);
          final normalizedFilter = _normalizeAreaName(fileNeighborhood);
          final aliases = <String, List<String>>{
            'شهرک هما': ['شهرک هما', 'هما'],
            'چهار دیواری': ['چهار دیواری', 'چهاردیواری'],
            'جنت‌آباد مرکزی': ['جنت‌آباد مرکزی', 'جنتاباد مرکزی'],
            'جنت‌آباد جنوبی': ['جنت‌آباد جنوبی', 'جنتاباد جنوبی'],
            'جنت‌آباد شمالی': ['جنت‌آباد شمالی', 'جنتاباد شمالی'],
            'سازمان برنامه شمالی': ['سازمان برنامه شمالی'],
          };
          final candidates = aliases[fileNeighborhood] ?? [fileNeighborhood];
          if (!candidates.any((name) => normalizedAddress.contains(_normalizeAreaName(name)))) return false;
        }
        if (fileBedrooms != 'همه خواب‌ها' && (r['bedrooms'] ?? '').toString() != fileBedrooms) return false;
        final area = _areaValue(r['area']);
        final price = money(r['price']);
        if (fileMinArea.isNotEmpty && area < _areaValue(fileMinArea)) return false;
        if (fileMaxArea.isNotEmpty && area > _areaValue(fileMaxArea)) return false;
        if (fileMinPrice.isNotEmpty && price < money(fileMinPrice)) return false;
        if (fileMaxPrice.isNotEmpty && price > money(fileMaxPrice)) return false;
        if (fileFloor.isNotEmpty && (r['floor'] ?? '').toString() != fileFloor) return false;
        if (fileYear.isNotEmpty && (r['buildingAge'] ?? '').toString() != fileYear) return false;
        if (fileParking != 'همه' && (r['parking'] ?? '').toString() != fileParking) return false;
        if (fileElevator != 'همه' && (r['elevator'] ?? '').toString() != fileElevator) return false;
        if (fileStorage != 'همه' && (r['storage'] ?? '').toString() != fileStorage) return false;
        if (fileBalcony != 'همه' && (r['balcony'] ?? '').toString() != fileBalcony) return false;
        if (fileDateFilter != 'همه تاریخ‌ها') {
          final created = DateTime.tryParse(r['createdAt']?.toString() ?? '');
          if (created == null) return false;
          final days = tz.TZDateTime.now(tz.local).difference(tz.TZDateTime.from(created, tz.local)).inDays;
          if (fileDateFilter == 'امروز' && _tehranDayKey(created) != _tehranDayKey(DateTime.now())) return false;
          if (fileDateFilter == '۳ روز اخیر' && (days < 0 || days > 2)) return false;
          if (fileDateFilter == 'یک هفته اخیر' && (days < 0 || days > 6)) return false;
        }
        return true;
      }).toList();
      if (fileSort == 'ارزان‌ترین') ordered.sort((a,b) => money(a['price']).compareTo(money(b['price'])));
      else if (fileSort == 'گران‌ترین') ordered.sort((a,b) => money(b['price']).compareTo(money(a['price'])));
      else if (fileSort == 'بیشترین متراژ') ordered.sort((a,b) => _areaValue(b['area']).compareTo(_areaValue(a['area'])));
      else ordered.sort((a,b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    } else if (kind == 'پیگیری') {
      ordered = ordered.where((task) => (task['completed'] == true) == showTaskHistory).toList();
      ordered.sort((a,b) => ('${a['date'] ?? ''} ${a['time'] ?? ''}').compareTo('${b['date'] ?? ''} ${b['time'] ?? ''}'));
    }
    final hasFileHeader = kind == 'فایل';
    final hasTaskHeader = kind == 'پیگیری';
    final headerCount = hasFileHeader || hasTaskHeader ? 1 : 0;
    return ListView.builder(padding: const EdgeInsets.fromLTRB(10, 10, 10, 90), itemCount: ordered.length + headerCount + (headerCount == 1 && ordered.isEmpty ? 1 : 0), itemBuilder: (context, i) {
      if (hasFileHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('فایل‌های فعال'), icon: Icon(Icons.apartment)),
              ButtonSegment<bool>(value: true, label: Text('بایگانی'), icon: Icon(Icons.archive_outlined)),
            ],
            selected: <bool>{showArchivedFiles},
            onSelectionChanged: (value) => setState(() => showArchivedFiles = value.first),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: TextField(controller: fileSearchController, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'جست‌وجوی مالک، شماره، محله یا مشخصات'), onChanged: (v) { setState(() => fileSearch = v); _saveFileFilters(); })),
            const SizedBox(width: 8),
            IconButton.filledTonal(tooltip: 'فیلترهای فایل', onPressed: _showFileFilters, icon: const Icon(Icons.filter_list)),
          ]),
        ]),
      );
      if (hasTaskHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('پیگیری‌های پیش‌رو'), icon: Icon(Icons.pending_actions)),
              ButtonSegment<bool>(value: true, label: Text('سوابق انجام‌شده'), icon: Icon(Icons.check_circle_outline)),
            ],
            selected: <bool>{showTaskHistory},
            onSelectionChanged: (value) => setState(() => showTaskHistory = value.first),
          ),
          const SizedBox(height: 8),
          Align(alignment: Alignment.centerRight, child: OutlinedButton.icon(
            onPressed: showDailyLogs,
            icon: const Icon(Icons.menu_book_outlined),
            label: Text('دفتر گزارش روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
          )),
        ]),
      );
      final recordIndex = i - headerCount;
      if (headerCount == 1 && ordered.isEmpty) return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(hasFileHeader
          ? (showArchivedFiles ? 'فایل بایگانی‌شده‌ای پیدا نشد.' : 'فایلی با این فیلترها پیدا نشد.')
          : showTaskHistory ? 'هنوز پیگیری انجام‌شده‌ای در سوابق نیست.' : 'پیگیری پیش‌رو ثبت نشده است.')),
      );
      final r = ordered[recordIndex];
      final originalIndex = list.indexOf(r);
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? ((r['name'] ?? '').toString().trim().isEmpty ? 'مشتری جدید' : r['name'].toString()) : (r['subject'] ?? 'پیگیری').toString();
      final String details = kind == 'فایل'
        ? fileCardAmenities(r)
        : kind == 'مشتری'
          ? [(r['isDraft'] == true ? 'پیش‌نویس خودکار از مخاطبین گوشی' : 'درجه: ${r['grade'] ?? 'خاکستری'}'), if (r['isDraft'] != true) 'بودجه: ${r['budget'] ?? '-'}', 'تماس: ${r['phone'] ?? '-'}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}'].join('\n')
          : ['نوع: ${r['type'] ?? '-'} | ${r['person'] ?? ''} ${r['personName'] ?? ''}', '${r['date'] ?? ''} ${r['time'] ?? ''}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}', '${r['description'] ?? '-'}'].join('\n');
      final clientGrade = (r['grade'] ?? 'خاکستری').toString();
      final address = mergeFileAddress(r['address'], r['addressDetails']);
      final neighborhoodLabel = fileNeighborhoodLabel(address);
      final cardTint = kind == 'مشتری'
        ? (clientGrade == 'طلایی' ? const Color(0xFFFFF0C2) : clientGrade == 'قرمز' ? const Color(0xFFFBE0E0) : clientGrade == 'زرد' ? const Color(0xFFFFF8D8) : const Color(0xFFE9ECEF))
        : kind == 'فایل'
            ? fileCardColor(address)
            : null;
      // Keep category colors fixed in light/dark mode and choose readable ink by contrast.
      // Purple and green use white text; gold and pale customer grades use deep charcoal.
      final cardTextColor = cardTint == null
          ? Theme.of(context).colorScheme.onSurface
          : (cardTint.computeLuminance() < 0.40
              ? Colors.white
              : const Color(0xFF241D12));
      return Card(
        color: cardTint,
        margin: const EdgeInsets.only(bottom: 6),
        child: InkWell(onTap: () => openRecordPreview(kind, r, originalIndex), child: Padding(padding: EdgeInsets.all(kind == 'فایل' ? 8 : 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (kind == 'پیگیری') Checkbox(
            value: r['completed'] == true,
            onChanged: (v) async {
              if (v == true) {
                await _completeDueTask(r);
              } else {
                setState(() {
                  r['completed'] = false;
                  r.remove('completedAt');
                });
                await persist();
              }
            },
          ),
          if (kind == 'مشتری')
            CircleAvatar(radius: 34, backgroundColor: r['gender'] == 'خانم' ? const Color(0xFFF6DCE8) : const Color(0xFFD9EAF8), child: Icon(r['gender'] == 'خانم' ? Icons.face_3_rounded : Icons.face_6_rounded, size: 38, color: r['gender'] == 'خانم' ? const Color(0xFFB84F83) : const Color(0xFF3976A8))),
          if (kind == 'فایل') const SizedBox(width: 2),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (kind == 'فایل' && neighborhoodLabel.isNotEmpty)
              Align(alignment: Alignment.centerRight, child: Container(
                margin: const EdgeInsets.only(bottom: 3),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xEFFFFFFF), borderRadius: BorderRadius.circular(30)),
                child: Text(neighborhoodLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFF171717), fontSize: 10.5, fontWeight: FontWeight.w600)),
              )),
            Text(title, style: TextStyle(fontWeight: FontWeight.bold, fontSize: kind == 'فایل' ? 13.5 : 15, color: cardTextColor)),
            SizedBox(height: kind == 'فایل' ? 2 : 5),
            Text(details, style: TextStyle(fontSize: kind == 'فایل' ? 11 : 12.5, height: kind == 'فایل' ? 1.28 : 1.5, color: cardTextColor)),
            if (kind == 'فایل') ...[
              const SizedBox(height: 3),
              Text('قیمت کل: ${r['price'] ?? '-'} تومان',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cardTextColor)),
              if ((r['pricePerMeter'] ?? '').toString().trim().isNotEmpty)
                Text('متری ${r['pricePerMeter']} تومان',
                  style: TextStyle(fontSize: 10.5, color: cardTextColor)),
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = fileClients(r);
                  showMatches('مشتری‌های منطبق با این فایل', matches, false);
                },
                icon: const Icon(Icons.people_outline, size: 17),
                label: Text('${fileClients(r).length} مشتری منطبق - نمایش فهرست'),
              )),
            ],
            if (kind == 'مشتری')
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = clientFiles(r);
                  showMatches('فایل‌های منطبق با ${r['name'] ?? 'مشتری'}', matches, true);
                },
                icon: const Icon(Icons.apartment, size: 17),
                label: Text('${clientFiles(r).length} فایل منطبق - نمایش فهرست'),
              )),

            if (kind != 'فایل' && (r['phone'] ?? '').toString().trim().isNotEmpty)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () => _callPhone(r['phone'].toString()), icon: const Icon(Icons.call, size: 17), label: const Text('تماس مستقیم'))),
            Row(children: [
              const Spacer(),
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'edit') edit(kind, old: r, index: originalIndex);
                  if (v == 'tomorrow') moveTaskToTomorrow(r);
                  if (v == 'restore') restoreArchivedFile(r);
                  if (v == 'delete') remove(kind, originalIndex);
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('ویرایش')),
                  if (kind == 'فایل' && r['archived'] == true)
                    const PopupMenuItem(value: 'restore', child: Text('بازگرداندن به فایل‌های فعال')),
                  if (kind == 'پیگیری' && r['completed'] != true)
                    const PopupMenuItem(value: 'tomorrow', child: Text('انتقال به فردا')),
                  const PopupMenuItem(value: 'delete', child: Text('حذف')),
                ],
              )
            ])
          ]))
        ]))),
      );
    });
  }

  String _toman(int value) {
    final raw = value.toString();
    final buffer = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) buffer.write(',');
      buffer.write(raw[i]);
    }
    return buffer.toString();
  }

  Future<void> createImmediateFollowUp(Map<String, dynamic> customer) async {
    final now = tz.TZDateTime.now(tz.local);
    final jalali = Jalali.fromDateTime(now);
    final dateKey = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
    final timeKey = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final name = (customer['name'] ?? 'مشتری').toString().trim();
    final task = <String, dynamic>{
      'recordId': DateTime.now().microsecondsSinceEpoch.toString(),
      'createdAt': DateTime.now().toIso8601String(),
      'subject': 'پیگیری فوری: $name',
      'type': 'تماس',
      'person': 'مشتری',
      'personName': name,
      'phone': (customer['phone'] ?? '').toString(),
      'date': dateKey,
      'time': '',
      'description': 'پیگیری فوری ثبت شد؛ همین حالا با مشتری تماس بگیر.',
      'completed': false,
    };
    setState(() {
      tasks.insert(0, task);
      tab = 4;
      showTaskHistory = false;
    });
    await persist();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('پیگیری فوری به فهرست کارهای امروز اضافه شد.'),
      ));
    }
  }

  Future<void> openRecordPreview(String kind, Map<String, dynamic> record, int index) async {
    final editRequested = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => RecordPreviewPage(kind: kind, record: record, onCall: _callPhone)),
    );
    if (editRequested == true && mounted) {
      edit(kind, old: record, index: index);
    }
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        leading: Icon(showFile ? Icons.apartment : Icons.person_outline, color: brand),
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب | طبقه ' + (m['floor'] ?? '-').toString()) : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() + ' | تماس: ' + (m['ownerPhone'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (showFile && (m['ownerPhone'] ?? '').toString().trim().isNotEmpty)
            IconButton(tooltip: 'تماس با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(m['ownerPhone'].toString())),
          const Icon(Icons.chevron_left),
        ]),
        onTap: () {
          // Keep the matched-results sheet underneath the preview. Android
          // Back then returns to the same matched list instead of exiting it.
          final source = showFile ? files : clients;
          final idx = source.indexOf(m);
          if (idx >= 0) openRecordPreview(showFile ? 'فایل' : 'مشتری', m, idx);
        },
      )).toList())),
    ]))));
  }
}

const customerPreferredVoiceAreas = <String>[
  'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
  'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
  'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
  'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق','فردوس',
  'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری','سردار جنگل',
  'میرزابابایی','شهرک نفت','شهرک هما','هما','باغ فیض','جنت‌آباد','جنت آباد',
  'پونک','همیلا','گیشا','شهران','اباذر','کمالی','بنفشه',
];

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
  bool listening = false;
  bool speechInitialized = false;
  bool draftFinalized = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';
  final TextEditingController voiceTranscriptController = TextEditingController();
  final Set<String> voiceLockedFields = <String>{};
  final Set<String> voiceTransferredFields = <String>{};
  final Map<String, String> voiceFieldValues = <String, String>{};
  String sourceText = '';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','facade','price','pricePerMeter','source','address','parking','elevator','storage','balcony','renovation','features','owner','ownerPhone']
    : widget.kind == 'مشتری'
      ? ['name','gender','phone','budget','preferredArea','request','grade','notes']
      : ['subject','type','person','personName','phone','date','time','priority','description','result'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحد در هر طبقه','buildingAge':'سن بنا','facade':'نوع نمای ساختمان','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','source':'محل فایل‌یابی / منبع استخراج فایل','deposit':'توضیحات قیمت',
    'address':'محدوده / آدرس کامل','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','renovation':'وضعیت بازسازی','features':'توضیحات تکمیلی',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام و نام خانوادگی مشتری','gender':'جنسیت مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','grade':'درجه مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'type':'نوع پیگیری','personName':'نام مشتری یا مالک','date':'تاریخ پیگیری','time':'ساعت پیگیری','priority':'اولویت پیگیری','description':'شرح پیگیری','result':'نتیجه پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    sourceText = (widget.old?['sourceText'] ?? widget.old?['voiceTranscript'] ?? '').toString();
    if (widget.kind == 'پیگیری' && widget.old == null) c['priority']?.text = 'عادی';
    if (widget.kind == 'فایل') {
      c['area']?.addListener(_recalculatePricePerMeter);
      c['price']?.addListener(_recalculatePricePerMeter);
      _recalculatePricePerMeter();
    }
    if (widget.kind == 'فایل' && widget.old != null) {
      c['address']?.text = mergeFileAddress(widget.old?['address'], widget.old?['addressDetails']);
    }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => offerDraftRestore());
    }
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  void _recalculatePricePerMeter() {
    if (widget.kind != 'فایل') return;
    final areaText = (c['area']?.text ?? '').replaceAll('٫', '.');
    final area = double.tryParse(areaText.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
    final totalPrice = money(c['price']?.text);
    final target = c['pricePerMeter'];
    if (target == null) return;
    final calculated = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    if (target.text != calculated) target.text = calculated;
  }

  Future<void> offerDraftRestore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(draftKey);
    if (raw == null || raw.isEmpty || !mounted) return;
    var hasContent = false;
    try {
      final draft = jsonDecode(raw) as Map<String, dynamic>;
      hasContent = keys.any((key) => (draft[key] ?? '').toString().trim().isNotEmpty) ||
          (draft['voiceTranscript'] ?? '').toString().trim().isNotEmpty ||
          (draft['media'] is List && (draft['media'] as List).isNotEmpty);
    } catch (error) {
      debugPrint('Taj Mahal draft validation failed: $error');
      await prefs.remove(draftKey);
      return;
    }
    if (!hasContent) {
      await prefs.remove(draftKey);
      return;
    }
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('پیش‌نویس قبلی پیدا شد'),
        content: const Text('می‌خواهی اطلاعات ثبت‌نشده قبلی را ادامه بدهی یا فرم کاملاً خالی باز شود؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('فرم خالی')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ادامه پیش‌نویس')),
        ],
      ),
    );
    if (!mounted) return;
    if (resume == true) {
      await restoreDraft();
    } else {
      await prefs.remove(draftKey);
    }
  }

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
      voiceTranscriptController.text = (d['voiceTranscript'] ?? '').toString();
      voiceBase = voiceTranscriptController.text;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    if (draftFinalized) return;
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    if (draftFinalized) return;
    final p = await SharedPreferences.getInstance();
    if (draftFinalized) return;
    final d = <String, dynamic>{
      for (final k in keys) k: c[k]?.text ?? '',
      if (widget.kind != 'مشتری') 'voiceTranscript': voiceTranscriptController.text,
      'media': media,
    };
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    voiceTranscriptController.dispose();
    speech.stop();
    super.dispose();
  }

  // Persist the complete accumulated speech before parsing structured fields.
  // Android may omit a final onResult callback on manual stop or auto shutdown.
  void _persistCompleteVoiceText(String value) {
    final combined = value.trim();
    if (combined.isEmpty) return;
    if (widget.kind == 'مشتری') {
      // Keep the complete customer dictation in Notes only. Structured fields
      // such as budget, preferred area and request are populated separately.
      final field = c['notes'];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    } else {
      if (widget.kind == 'فایل') {
        sourceText = combined;
        final parsed = parseFileListing(combined);
        for (final entry in parsed.entries) {
          final field = c[entry.key];
          if (field != null && field.text.trim().isEmpty) field.text = entry.value;
        }
      }
      voiceTranscriptController.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
      final targetKey = widget.kind == 'فایل' ? 'features' : 'description';
      final field = c[targetKey];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    }
    scheduleDraftSave();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      // Some Android speech services do not emit a finalResult when the user
      // manually stops the microphone. Parse the accumulated transcript here
      // as a final pass so location fields are populated reliably.
      final finalTranscript = [voiceBase, recognized]
          .where((part) => part.trim().isNotEmpty)
          .join(' ')
          .trim();
      if (finalTranscript.isNotEmpty) {
        _persistCompleteVoiceText(finalTranscript);
        parseVoice(finalTranscript, finalChunk: true);
      }
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = widget.kind == 'مشتری'
        ? ((c['notes']?.text.trim().isNotEmpty == true) ? c['notes']!.text.trim() : (c['request']?.text.trim() ?? ''))
        : widget.kind == 'پیگیری'
            ? (c['description']?.text.trim() ?? '')
            : (voiceTranscriptController.text.trim().isNotEmpty
                ? voiceTranscriptController.text.trim()
                : (c['features']?.text.trim() ?? ''));
    recognized = '';
    voiceTransferredFields.clear();
    try {
      if (!speechInitialized) {
        final ok = await speech.initialize(
          onStatus: (status) {
            if (status == 'done' || status == 'notListening') {
              Future.delayed(const Duration(milliseconds: 450), () {
                if (!mounted || !listening) return;
                final finalTranscript = [voiceBase, recognized]
                    .where((part) => part.trim().isNotEmpty)
                    .join(' ')
                    .trim();
                if (finalTranscript.isNotEmpty) {
                  _persistCompleteVoiceText(finalTranscript);
                  parseVoice(finalTranscript, finalChunk: true);
                }
                recognized = '';
                if (mounted) setState(() => listening = false);
              });
            }
          },
          onError: (error) {
            final finalTranscript = [voiceBase, recognized]
                .where((part) => part.trim().isNotEmpty)
                .join(' ')
                .trim();
            if (finalTranscript.isNotEmpty) {
              _persistCompleteVoiceText(finalTranscript);
              parseVoice(finalTranscript, finalChunk: true);
            }
            recognized = '';
            if (mounted) {
              setState(() => listening = false);
              final code = error.errorMsg.toLowerCase();
              final message = code.contains('no_match') || code.contains('no-match')
                  ? 'صدای واضحی تشخیص داده نشد؛ متن‌های قبلی حفظ شدند. کمی نزدیک‌تر و شمرده‌تر صحبت کن.'
                  : 'تشخیص صدا با خطا روبه‌رو شد؛ متن‌های قبلی حفظ شدند. دوباره تلاش کن. ($code)';
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
            }
          },
        );
        if (!ok) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
          return;
        }
        speechInitialized = true;
      }
      final locales = await speech.locales();
      String? persianLocaleId;
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa' || id.startsWith('fa_')) {
          persianLocaleId = locale.localeId;
          break;
        }
      }
      final systemLocale = persianLocaleId == null ? await speech.systemLocale() : null;
      final systemId = systemLocale?.localeId.toLowerCase().replaceAll('-', '_') ?? '';
      final localeId = persianLocaleId ??
          ((systemId == 'fa' || systemId.startsWith('fa_')) ? systemLocale!.localeId : null);
      if (localeId == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('زبان فارسی در سرویس تشخیص گفتار گوشی فعال نیست. زبان فارسی را در تنظیمات تایپ صوتی یا Google Speech Services فعال کن.'),
            duration: Duration(seconds: 5),
          ));
        }
        return;
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          final chunk = result.recognizedWords.trim();
          if (result.finalResult) {
            if (chunk.isNotEmpty) {
              voiceBase = [voiceBase, chunk].where((x) => x.trim().isNotEmpty).join(' ');
              // Parse the entire accumulated session, not only the latest
              // speech-engine final segment. This preserves every area spoken
              // across pauses and separate recognition results.
              parseVoice(voiceBase, finalChunk: true);
            }
            recognized = '';
          } else {
            // Transfer complete field phrases while the user is still speaking.
            // Number-only partial hypotheses (for example "7" before "74 متر")
            // do not match because every numeric field requires its unit/label.
            recognized = result.recognizedWords;
            if (chunk.isNotEmpty) parseVoice(chunk);
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          _persistCompleteVoiceText(combined);
          // Voice-filled fields stay protected from subsequent speech but remain
          // editable manually in their respective text fields.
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

  // A field filled by voice is protected from later voice chunks, but stays
  // editable in its TextField. Manually entered values are never overwritten.
  void _setVoiceField(String key, String value, {bool append = false}) {
    final controller = c[key];
    final clean = value.trim();
    if (controller == null || clean.isEmpty) return;
    final current = controller.text.trim();
    // Only location fields may accumulate multiple spoken areas. All other
    // populated fields remain protected from later voice commands.
    String next;
    if (append && (key == 'address' || key == 'preferredArea')) {
      final currentNormalized = _normalizeAreaName(current);
      final incomingNormalized = _normalizeAreaName(clean);
      if (currentNormalized.contains(incomingNormalized)) return;
      if (current.isNotEmpty && incomingNormalized.contains(currentNormalized)) {
        next = clean;
      } else {
        next = current.isEmpty ? clean : '$current، $clean';
      }
    } else {
      if (current.isNotEmpty) return;
      next = clean;
    }
    if (next == current) return;
    controller.text = next;
    voiceLockedFields.add(key);
    voiceTransferredFields.add(key);
    voiceFieldValues[key] = next;
    scheduleDraftSave();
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
    for (final token in text.replaceAll('و', ' ').split(RegExp(r'\s+'))) {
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

  String _amountFromSpeech(String text) {
    // A plain property number (e.g. "۸۵ متر، دو خواب") is not a price.
    // Require explicit monetary context before converting speech to a price.
    final hasMoneyContext = RegExp(
      r'(?:میلیارد|میلیون|هزار|تومان|قیمت|متری|هر\s*متر)',
    ).hasMatch(text);
    if (!hasMoneyContext) return '';
    final parsed = spokenAmountToman(text);
    if (parsed > 0) return parsed.toString();
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final m = RegExp(r'(?:قیمت|متری|هر متر)\s*([0-9]{5,})').firstMatch(t);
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

  String parseVoice(String s, {bool finalChunk = false}) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null) _setVoiceField(key, m.group(1) ?? '');
    }
    if (widget.kind == 'فایل') {
      // تشخیص خودکار منبع فایل از گفتار؛ عبارت‌های رایج و نام پلتفرم‌ها پوشش داده می‌شوند.
      final sourceRules = <String, List<String>>{
        'دیوار': ['دیوار','از دیوار','توی دیوار','داخل دیوار'],
        'کانال تلگرام': ['کانال تلگرام','تلگرام','از تلگرام','کانال'],
        'بله': ['نرم افزار بله','نرم‌افزار بله','اپلیکیشن بله','برنامه بله','از بله','توی بله'],
        'سایت یا نرم‌افزار بله': ['سایت بله','وب سایت بله','وب‌سایت بله'],
        'سایت کاشانو': ['کاشانو','سایت کاشانو','از کاشانو'],
        'املاک پلاس': ['املاک پلاس','املاک‌پلاس','از املاک پلاس'],
        'همکار': ['همکار','از همکار','فایل همکار'],
        'فایل دفتر': ['فایل دفتر','از فایل دفتر','دفتر فایل'],
      };
      for (final entry in sourceRules.entries) {
        if (entry.value.any((phrase) => text.contains(phrase))) {
          _setVoiceField('source', entry.key);
          break;
        }
      }
      const numberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد|اول|اولین|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم)';
      final numberToken = '([0-9]+|$numberWords(?:\\s+و\\s+$numberWords)?)';
      const numberValues = <String, int>{
        'یک':1,'یه':1,'دو':2,'سه':3,'چهار':4,'پنج':5,'شش':6,'شیش':6,'هفت':7,'هشت':8,'نه':9,
        'ده':10,'یازده':11,'دوازده':12,'سیزده':13,'چهارده':14,'پانزده':15,'شانزده':16,
        'هفده':17,'هجده':18,'هیجده':18,'نوزده':19,'بیست':20,'سی':30,'چهل':40,'پنجاه':50,
        'شصت':60,'هفتاد':70,'هشتاد':80,'نود':90,'صد':100,'دویست':200,'سیصد':300,
        'چهارصد':400,'پانصد':500,'ششصد':600,'هفتصد':700,'هشتصد':800,'نهصد':900,
        'اول':1,'اولین':1,'دوم':2,'سوم':3,'چهارم':4,'پنجم':5,'ششم':6,'هفتم':7,'هشتم':8,'نهم':9,'دهم':10,
      };
      int spokenNumber(String value) {
        final numeric = int.tryParse(value);
        if (numeric != null) return numeric;
        return value.split(RegExp(r'\s+و\s+|\s+')).fold<int>(0, (sum, token) => sum + (numberValues[token] ?? 0));
      }
      void matchNumber(String key, String suffix, {String? prefix}) {
        final pattern = prefix == null ? '$numberToken\\s*$suffix' : '$prefix\\s*$numberToken';
        final found = RegExp(pattern).firstMatch(text);
        if (found != null && c[key] != null) {
          _setVoiceField(key, spokenNumber(found.group(1)! ).toString());
        }
      }
      matchNumber('area', 'متر');
      matchNumber('bedrooms', r'خواب(?:ه)?');
      matchNumber('floor', '', prefix: 'طبقه');
      matchNumber('buildingFloors', r'طبقه(?:\s*ساختمان|\s*کل)?');
      matchNumber('unitCount', 'واحد');
      matchNumber('buildingAge', r'سال(?:ه)?');
      final facade = RegExp(r'(سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر)').firstMatch(s);
      if (facade != null) {
        final value = facade.group(1)!.replaceAll(RegExp(r'\s+'), ' ').trim();
        _setVoiceField('facade', value.contains('مرمر') ? 'مرمر' : value);
      }
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            _setVoiceField('pricePerMeter', _toman(n));
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) _setVoiceField('price', _toman(n * area));
          } else {
            _setVoiceField('price', _toman(n));
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        _setVoiceField('owner', owner.group(1)!.trim());
      }
      if (s.contains('فول امکانات') || s.contains('تمام امکانات')) {
        for (final k in ['parking','elevator','storage','balcony']) { _setVoiceField(k, 'دارد'); }
      }
      for (final entry in {'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
        if (s.contains(entry.value + ' ندارد') || s.contains('بدون ' + entry.value)) { _setVoiceField(entry.key, 'ندارد'); }
        else if (s.contains(entry.value + ' دارد') || s.contains('دارای ' + entry.value)) { _setVoiceField(entry.key, 'دارد'); }
      }
      for (final entry in {'renovation':['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],'direction':['جنوبی','شمالی','شرقی','غربی']}.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty) _setVoiceField(entry.key, found.first);
      }
      {
        // Normalize Persian/Arabic letter variants and spacing before matching locations.
        final addressSpeech = s
            .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
            .replaceAll('ۀ', 'ه').replaceAll('ة', 'ه')
            .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ').trim();
        // Parse addresses on partial and final results; Android speech engines
        // may stop without returning a final recognition callback.
        const places = [
          'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
          'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
          'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
          'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق',
          'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری',
          'سردار جنگل','میرزابابایی','شهرک هما','شهرک نفت','باغ فیض',
          'جنت‌آباد','جنت آباد','همیلا','پونک','گیشا','شهران','اباذر',
          'کمالی','بنفشه'
        ];
        void addAddress(String raw) {
          var value = raw.trim();
          value = value.replaceFirst(RegExp(r'^(?:در|محدوده(?: آدرس| درخواستی| مورد نظر| ملک| فایل)?|محله|آدرس(?: کامل)?|واقع در|لوکیشن(?: ملک| فایل| آدرس)?|موقعیت(?: ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*'), '');
          value = value.replaceFirst(RegExp(r'^ملک\s+'), '');
          value = value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '');
          value = value.replaceFirst(RegExp(r'[،؛,:：\s]+$'), '');
          if (value.isEmpty || value.length < 3) return;
          _setVoiceField('address', value, append: true);
        }
        String cleanAddressTail(String raw) {
          var value = raw.trim();
          final stop = RegExp(
            r'(?:[0-9]+\s*متر|[0-9]+\s*خواب|طبقه\s*[0-9]+|[0-9]+\s*واحد|قیمت|بودجه|میلیارد|میلیون|فول امکانات|تمام امکانات|پارکینگ|آسانسور|انباری|بالکن|سن بنا|بازسازی|مالک|شماره تماس|متراژ|متری|تعداد خواب|قیمت کل|قیمت هر متر)'
          ).firstMatch(value);
          if (stop != null) value = value.substring(0, stop.start);
          return value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '')
              .replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
        }

        // First capture explicitly spoken address/location phrases, including
        // streets, alleys and building details not present in the known-area list.
        final explicitAddresses = RegExp(
          r'(?:آدرس(?: کامل| اصلی| ملک| کاری)?|محدوده(?: آدرس(?: کامل| ملک)?| درخواستی| مورد نظر| ملک| فایل)?|محله|واقع در|لوکیشن(?: اصلی| ملک| فایل| آدرس)?|موقعیت(?: اصلی| ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*([^.!؟\n]+)'
        ).allMatches(addressSpeech);
        for (final match in explicitAddresses) {
          addAddress(cleanAddressTail(match.group(1) ?? ''));
        }

        // Also recognize known neighborhoods even when the speaker does not
        // introduce them with the word "address" or "location".
        final placeHits = <MapEntry<int, String>>[];
        for (final place in places) {
          var from = 0;
          while (from < addressSpeech.length) {
            final at = addressSpeech.indexOf(place, from);
            if (at < 0) break;
            if (!placeHits.any((hit) => hit.key == at)) {
              placeHits.add(MapEntry(at, place));
            }
            from = at + place.length;
          }
        }
        placeHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < placeHits.length; i++) {
          final hit = placeHits[i];
          final end = i + 1 < placeHits.length ? placeHits[i + 1].key : addressSpeech.length;
          final tail = cleanAddressTail(
            addressSpeech.substring((hit.key + hit.value.length).clamp(0, end).toInt(), end)
          );
          addAddress(tail.isEmpty ? hit.value : '${hit.value}، $tail');
        }
      }
    } else if (widget.kind == 'مشتری') {
      final phone = RegExp(r'(09[0-9]{9})').firstMatch(text);
      if (phone != null) _setVoiceField('phone', phone.group(1)!);
      // Prefer the shared money-phrase parser for customer budgets. It extracts
      // the amount even when the transcript continues with words such as
      // «خرید» or «تومان» (e.g. «سی و هشت میلیارد خرید»).
      final parsedBudget = parseMoneyPhraseToman(s) ?? spokenAmountToman(text);
      if (parsedBudget != null && parsedBudget > 0) {
        _setVoiceField('budget', _toman(parsedBudget));
      }
      // Extract minimum requested area into the structured Request field,
      // while preserving the original full dictation in Notes below.
      const areaNumberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final minimumAreaMatch = RegExp(
        r'(?:حداقل(?:\\s*متراژ)?\\s*|از\\s*)?([0-9]+|' + areaNumberWords +
        r'(?:\\s+و\\s+' + areaNumberWords + r')?)\\s*متر\\s*(?:به\\s*بالا|و\\s*بیشتر|به\\s*بیشتر)?'
      ).firstMatch(text);
      if (minimumAreaMatch != null &&
          (RegExp(r'حداقل|به\\s*بالا|بیشتر').hasMatch(text))) {
        final rawArea = minimumAreaMatch.group(1)!.trim();
        final minimumArea = int.tryParse(rawArea) ?? _persianNumberWords(rawArea);
        if (minimumArea > 0) {
          _setVoiceField('request', 'حداقل متراژ: $minimumArea متر به بالا');
        }
      }
      if (s.contains('خانم')) _setVoiceField('gender', 'خانم');
      if (s.contains('آقای') || s.contains('اقای') || s.contains('آقا')) _setVoiceField('gender', 'آقا');
      if (finalChunk) {
        // Keep the full spoken customer location phrase, including multiple areas.
        final explicitArea = RegExp(
          r'(?:محدوده(?: درخواستی| درخواست| مورد نظر)?|لوکیشن(?: مشتری)?|موقعیت(?: مشتری)?)\s*(?:مشتری)?\s*[:：]?\s*([^.!؟\n]+)'
        ).firstMatch(s);
        if (explicitArea != null) {
          var requested = explicitArea.group(1)!.trim();
          final stop = RegExp(r'(?:بودجه|قیمت|تا سقف|خرید|فروش|آپارتمان|خانه|تلفن|شماره تماس|[0-9]+\s*متر|[0-9]+\s*خواب)').firstMatch(requested);
          if (stop != null) requested = requested.substring(0, stop.start).trim();
          requested = requested.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '').replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
          if (requested.isNotEmpty) _setVoiceField('preferredArea', requested, append: true);
        }
        const areas = customerPreferredVoiceAreas;
        final areaHits = <MapEntry<int, String>>[];
        for (final area in areas) {
          var from = 0;
          while (from < s.length) {
            final at = s.indexOf(area, from);
            if (at < 0) break;
            if (!areaHits.any((hit) => hit.key == at)) areaHits.add(MapEntry(at, area));
            from = at + area.length;
          }
        }
        areaHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < areaHits.length; i++) {
          final hit = areaHits[i];
          final end = i + 1 < areaHits.length ? areaHits[i + 1].key : s.length;
          var tail = s.substring((hit.key + hit.value.length).clamp(0, end)).trim();
          final stop = RegExp(r'(?:[0-9]+ *متر|[0-9]+ *خواب|قیمت|بودجه|میلیارد|میلیون|تلفن|شماره تماس|خرید|فروش|آپارتمان|خانه|تا سقف)').firstMatch(tail);
          if (stop != null) tail = tail.substring(0, stop.start).trim();
          tail = tail.replaceFirst(RegExp(r'^[،؛,:： ]+'), '').trim();
          tail = tail.replaceFirst(RegExp(r'[،؛,:： ]+$'), '').trim();
          final fullArea = tail.isEmpty ? hit.value : '${hit.value}، $tail';
          _setVoiceField('preferredArea', fullArea, append: true);
        }
      }
      final spokenGrade = customerGradeFromVoice(s);
      if (spokenGrade != null) _setVoiceField('grade', spokenGrade);
      // Wait for the final transcript so a partial first name cannot lock
      // the field before the surname arrives in the next speech chunk.
      if (finalChunk) {
        final name = extractSpokenFullName(s);
        if (name != null) _setVoiceField('name', name);
      }
    } else if (widget.kind == 'پیگیری') {
      match('phone', r'(09[0-9]{9})');
      if (s.contains('مالک')) _setVoiceField('person', 'مالک');
      else if (s.contains('مشتری')) _setVoiceField('person', 'مشتری');
      if (s.contains('بازدید')) _setVoiceField('type', 'بازدید');
      else if (s.contains('کارشناسی')) _setVoiceField('type', 'کارشناسی');
      else if (s.contains('مذاکره')) _setVoiceField('type', 'مذاکره');
      else if (s.contains('تماس')) _setVoiceField('type', 'تماس');
      else if (s.contains('سایر')) _setVoiceField('type', 'سایر');
      final titledPerson = RegExp(r'(?:آقای|آقا|خانم)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final namedPerson = RegExp(r'(?:برای|با|مالک|مشتری)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final personName = titledPerson ?? namedPerson;
      if (personName != null) _setVoiceField('personName', personName.group(1)!.trim());
      // The description field intentionally retains the complete transcript;
      // this optional phrase fills the separate subject field.
      final explicitSubject = RegExp(r'(?:موضوع|عنوان پیگیری)\s*[:：]?\s*([^،؛.!؟\n]{2,70})').firstMatch(s);
      if (explicitSubject != null) {
        _setVoiceField('subject', explicitSubject.group(1)!.trim());
      }
    }
    return s;
  }

  String _removeTransferredVoiceParts(String source) {
    var remaining = source;
    void remove(RegExp pattern) {
      remaining = remaining.replaceAll(pattern, ' ');
    }

    // Only remove source phrases for fields that were actually populated by
    // voice. Existing/manual values are deliberately left in the transcript.
    if (voiceTransferredFields.contains('phone') || voiceTransferredFields.contains('ownerPhone')) {
      remove(RegExp(r'09[0-9]{9}'));
    }
    if (widget.kind == 'فایل') {
      const n = r'(?:[0-9]+|یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final specs = <String, String>{
        'area': n + r'\s*متر',
        'bedrooms': n + r'\s*خواب(?:ه)?',
        'floor': r'طبقه\s*' + n,
        'buildingFloors': n + r'\s*طبقه(?:\s*ساختمان|\s*کل)?',
        'unitCount': n + r'\s*واحد',
        'buildingAge': n + r'\s*سال(?:ه)?',
      };
      for (final entry in specs.entries) {
        if (voiceTransferredFields.contains(entry.key)) remove(RegExp(entry.value));
      }
      if (voiceTransferredFields.contains('price') || voiceTransferredFields.contains('pricePerMeter')) {
        remove(RegExp(r'(?:قیمت|متری|هر متر)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
        remove(RegExp(r'(?:قیمت|متری|هر متر)\s*(?:یک|یه|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده)\s*(?:میلیارد|میلیون|هزار)'));
      }
      if (voiceTransferredFields.contains('facade')) remove(RegExp(r'سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر'));
      if (voiceTransferredFields.contains('owner')) remove(RegExp(r'(?:مالک|به نام آقای|آقای)\s*[آ-یءئ\u200c ]{2,30}'));
      if (['parking','elevator','storage','balcony'].any(voiceTransferredFields.contains)) {
        remove(RegExp(r'فول امکانات|تمام امکانات|پارکینگ(?:\s*(?:دارد|ندارد))?|آسانسور(?:\s*(?:دارد|ندارد))?|انباری(?:\s*(?:دارد|ندارد))?|بالکن(?:\s*(?:دارد|ندارد))?|بدون\s*(?:پارکینگ|آسانسور|انباری|بالکن)|دارای\s*(?:پارکینگ|آسانسور|انباری|بالکن)'));
      }
      if (voiceTransferredFields.contains('renovation')) remove(RegExp(r'بازسازی کامل|فول بازسازی|بازسازی شده|بازسازی'));
      if (voiceTransferredFields.contains('direction')) remove(RegExp(r'جنوبی|شمالی|شرقی|غربی'));
      if (voiceTransferredFields.contains('features')) {
        for (final phrase in _voiceHighlights(source).split('،').map((x) => x.trim()).where((x) => x.isNotEmpty)) {
          remove(RegExp(RegExp.escape(phrase)));
        }
      }
      if (voiceTransferredFields.contains('address')) {
        remove(RegExp(r'(?:آدرس|واقع در|محدوده(?: درخواستی| مورد نظر| ملک| فایل)?|محله)\s*[:：]?\s*[^،؛.!؟\n]{3,65}'));
        remove(RegExp(r'پونک|جنت‌آباد|جنت آباد|سردار جنگل|همیلا|شهرک نفت|شهرک هما|میرزابابایی|گیشا|اشرفی اصفهانی|بلوار فردوس|بنفشه|کمالی'));
      }
    } else if (widget.kind == 'مشتری') {
      if (voiceTransferredFields.contains('budget')) remove(RegExp(r'(?:بودجه|قیمت|تا سقف)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
      if (voiceTransferredFields.contains('name')) remove(RegExp(r'(?:خانم|آقای|اقای|آقا|مشتری|اسمش|نامش)\s*[آ-یءئ\u200c]{2,20}(?:\s+(?!بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه)[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('gender')) remove(RegExp(r'خانم|آقای|اقای|آقا'));
      if (voiceTransferredFields.contains('preferredArea')) remove(RegExp(r'پونک|همیلا|جنت‌آباد|جنت آباد|سردار جنگل|شهرک نفت|شهرک هما|گیشا|کمالی|بنفشه|میرزابابایی|اشرفی اصفهانی|بلوار فردوس|شهران'));
      if (voiceTransferredFields.contains('grade')) remove(RegExp(r'طلایی|نزدیک معامله|قرمز|مشتری داغ|داغ|زرد|مشتری گرم|گرم|خاکستری|مشتری سرد|سرد'));
    } else {
      if (voiceTransferredFields.contains('personName')) remove(RegExp(r'(?:آقای|آقا|خانم|برای|با|مالک|مشتری)\s*[آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('person')) remove(RegExp(r'مالک|مشتری'));
      if (voiceTransferredFields.contains('type')) remove(RegExp(r'بازدید|کارشناسی|مذاکره|تماس|سایر'));
    }
    return remaining
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*[،؛]\s*([،؛]\s*)+'), '، ')
        .replaceAll(RegExp(r'^[\s،؛.!؟]+|[\s،؛.!؟]+$'), '')
        .trim();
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

  Future<void> chooseTaskDate() async {
    final today = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    final limit = today.addDays(366);
    Jalali visibleMonth = today.copy(day: 1);
    final existing = (c['date']?.text ?? '').split('-');
    if (existing.length == 3) {
      final y = int.tryParse(existing[0]) ?? 0;
      final m = int.tryParse(existing[1]) ?? 0;
      final d = int.tryParse(existing[2]) ?? 0;
      try {
        if (y >= 1300 && y < 1700) visibleMonth = Jalali(y, m, 1);
        else if (y >= 1900) visibleMonth = Jalali.fromDateTime(DateTime(y, m, d)).copy(day: 1);
      } catch (_) {}
    }
    final picked = await showDialog<Jalali>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final first = Jalali(visibleMonth.year, visibleMonth.month, 1);
          final offset = first.weekDay - 1;
          final days = first.monthLength;
          return AlertDialog(
            title: Row(children: [
              IconButton(onPressed: visibleMonth.year == today.year && visibleMonth.month == today.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(-1); }), icon: const Icon(Icons.chevron_right)),
              Expanded(child: Text('${visibleMonth.formatter.mN} ${visibleMonth.year}', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold))),
              IconButton(onPressed: visibleMonth.year == limit.year && visibleMonth.month == limit.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(1); }), icon: const Icon(Icons.chevron_left)),
            ]),
            content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Row(children: [
                Expanded(child: Center(child: Text('ش'))), Expanded(child: Center(child: Text('ی'))),
                Expanded(child: Center(child: Text('د'))), Expanded(child: Center(child: Text('س'))),
                Expanded(child: Center(child: Text('چ'))), Expanded(child: Center(child: Text('پ'))),
                Expanded(child: Center(child: Text('ج'))),
              ]),
              const SizedBox(height: 8),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 7, mainAxisSpacing: 4, crossAxisSpacing: 4),
                itemCount: offset + days,
                itemBuilder: (_, index) {
                  if (index < offset) return const SizedBox.shrink();
                  final day = index - offset + 1;
                  final date = Jalali(visibleMonth.year, visibleMonth.month, day);
                  final disabled = date < today || date > limit;
                  return FilledButton.tonal(
                    onPressed: disabled ? null : () => Navigator.pop(dialogContext, date),
                    style: FilledButton.styleFrom(padding: EdgeInsets.zero, minimumSize: Size.zero),
                    child: Text(day.toString()),
                  );
                },
              ),
            ])),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف'))],
          );
        },
      ),
    );
    if (picked != null) {
      c['date']?.text = '${picked.year.toString().padLeft(4,'0')}-${picked.month.toString().padLeft(2,'0')}-${picked.day.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> chooseTaskTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (picked != null) {
      c['time']?.text = '${picked.hour.toString().padLeft(2,'0')}:${picked.minute.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> pasteAndParseFileText() async {
    final controller = TextEditingController();
    final pasted = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('متن کامل فایل را وارد کن'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(controller: controller, autofocus: true, minLines: 8, maxLines: 14,
            decoration: const InputDecoration(hintText: 'متن آگهی را اینجا Paste کن؛ متن اصلی بدون تغییر حفظ می‌شود.', alignLabelWithHint: true)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('استخراج اطلاعات')),
        ],
      ),
    );
    if (pasted == null || pasted.trim().isEmpty || !mounted) return;
    sourceText = pasted;
    voiceTranscriptController.text = pasted;
    final parsed = parseFileListing(pasted);
    for (final entry in parsed.entries) {
      final field = c[entry.key];
      if (field != null && field.text.trim().isEmpty) field.text = entry.value;
    }
    c['features']?.text = pasted;
    _recalculatePricePerMeter();
    scheduleDraftSave();
    if (mounted) setState(() {});
  }

  Future<void> save() async {
    draftFinalized = true;
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
      data['sourceText'] = sourceText.isNotEmpty ? sourceText : voiceTranscriptController.text;
      data['features'] = sourceText.isNotEmpty ? sourceText : (data['features'] ?? '');
      data['address'] = mergeFileAddress(data['address'], widget.old?['addressDetails']);
      data.remove('addressDetails');
    }
    if (widget.kind == 'فایل') {
      final area = double.tryParse((data['area'] ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
      final totalPrice = money(data['price']);
      if (totalPrice > 0) data['price'] = _toman(totalPrice);
      data['pricePerMeter'] = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    } else {
      final n = money(data['pricePerMeter']);
      if (n > 0) data['pricePerMeter'] = _toman(n);
    }
    if (widget.kind == 'مشتری' && (data['grade'] ?? '').toString().isEmpty) data['grade'] = 'خاکستری';
    data.remove('heating');
    data.remove('cooling');
    data['media'] = media;
    data['_recordKind'] = widget.kind;
    final now = DateTime.now();
    data['recordId'] = (widget.old?['recordId'] ?? now.microsecondsSinceEpoch.toString()).toString();
    data['createdAt'] = widget.old?['createdAt'] ?? now.toIso8601String();
    data['updatedAt'] = now.toIso8601String();
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
    }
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
      if (widget.kind == 'فایل') ...[
        OutlinedButton.icon(onPressed: pasteAndParseFileText, icon: const Icon(Icons.content_paste_search), label: const Text('چسباندن متن کامل فایل و استخراج خودکار')),
        if (sourceText.isNotEmpty) Text('متن اصلی فایل حفظ شده و قفل است.', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 12)),
        AnimatedBuilder(
          animation: c['address']!,
          builder: (context, _) {
            final address = c['address']!.text.trim();
            if (address.isEmpty) return const SizedBox.shrink();
            final normalized = address
                .replaceAll('ي', 'ی')
                .replaceAll('ك', 'ک')
                .replaceAll('آ', 'ا')
                .replaceAll(RegExp(r'[\s‌ـ]+'), '');
            final fixedColor = fileCardColor(address);
            final ribbonColor = fixedColor ?? Theme.of(context).colorScheme.surfaceContainerHighest;
            final textColor = fixedColor == null
                ? Theme.of(context).colorScheme.onSurface
                : fixedColor.computeLuminance() < 0.40
                    ? Colors.white
                    : const Color(0xFF241D12);
            return Container(
              height: 62,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Theme.of(context).dividerColor.withOpacity(.45)),
              ),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned(
                    top: 8,
                    right: 12,
                    child: Transform.rotate(
                      angle: -0.075,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 280),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                        decoration: BoxDecoration(
                          color: ribbonColor,
                          borderRadius: const BorderRadius.only(
                            topRight: Radius.circular(12),
                            bottomLeft: Radius.circular(12),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(.16),
                              blurRadius: 5,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Text(
                          address,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(
                            color: textColor,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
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
      if (widget.kind != 'مشتری' && recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),

      const SizedBox(height: 8),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: widget.kind == 'فایل' && k == 'source'
          ? DropdownButtonFormField<String>(
              value: ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('منبع پیدا کردن این فایل را انتخاب کن'),
              items: const ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'type'
          ? DropdownButtonFormField<String>(
              value: ['کارشناسی','بازدید','تماس','مذاکره','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('نوع کار پیگیری را انتخاب کن'),
              items: const ['کارشناسی','بازدید','تماس','مذاکره','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'person'
          ? DropdownButtonFormField<String>(value: ['مشتری','مالک'].contains(c[k]?.text) ? c[k]!.text : 'مشتری', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'مشتری', child: Text('پیگیری مشتری')), DropdownMenuItem(value: 'مالک', child: Text('پیگیری مالک'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); } })
          : widget.kind == 'پیگیری' && k == 'priority'
          ? DropdownButtonFormField<String>(value: ['فوری','بالا','عادی'].contains(c[k]?.text) ? c[k]!.text : 'عادی', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'فوری', child: Text('فوری')), DropdownMenuItem(value: 'بالا', child: Text('بالا')), DropdownMenuItem(value: 'عادی', child: Text('عادی'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } })
          : widget.kind == 'مشتری' && k == 'gender'
          ? DropdownButtonFormField<String>(value: ['خانم','آقا'].contains(c[k]?.text) ? c[k]!.text : null, decoration: InputDecoration(labelText: labels[k]), hint: const Text('تشخیص خودکار با ویس یا انتخاب دستی'), items: const [DropdownMenuItem(value: 'خانم', child: Text('خانم')), DropdownMenuItem(value: 'آقا', child: Text('آقا'))], onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); })
          : widget.kind == 'مشتری' && k == 'grade'
          ? DropdownButtonFormField<String>(
              value: ['طلایی','قرمز','زرد','خاکستری'].contains(c[k]?.text) ? c[k]!.text : 'خاکستری',
              decoration: InputDecoration(labelText: labels[k]),
              items: const [
                DropdownMenuItem(value: 'طلایی', child: Text('طلایی - نزدیک به معامله')),
                DropdownMenuItem(value: 'قرمز', child: Text('قرمز - مشتری داغ')),
                DropdownMenuItem(value: 'زرد', child: Text('زرد - مشتری گرم')),
                DropdownMenuItem(value: 'خاکستری', child: Text('خاکستری - مشتری سرد')),
              ],
              onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } },
            )
          : TextField(
          controller: c[k],
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && (k == 'pricePerMeter' || (k == 'features' && sourceText.isNotEmpty))),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea','result'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true, suffixIcon: widget.kind == 'پیگیری' && k == 'date' ? const Icon(Icons.calendar_month) : widget.kind == 'پیگیری' && k == 'time' ? const Icon(Icons.access_time) : null),
          onChanged: (_) { voiceLockedFields.remove(k); voiceFieldValues.remove(k); if (widget.kind == 'فایل' && (k == 'area' || k == 'price')) _recalculatePricePerMeter(); scheduleDraftSave(); },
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
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(tooltip: 'انتخاب به‌عنوان تصویر اصلی', icon: Icon(e.key == 0 ? Icons.star : Icons.star_border, color: e.key == 0 ? Colors.amber : null), onPressed: () { setState(() { final selected = media.removeAt(e.key); media.insert(0, selected); }); scheduleDraftSave(); }),
                IconButton(tooltip: 'حذف رسانه', icon: const Icon(Icons.close), onPressed: () { setState(() => media.removeAt(e.key)); scheduleDraftSave(); }),
              ]),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}


class RecordPreviewPage extends StatelessWidget {
  final String kind;
  final Map<String, dynamic> record;
  final Future<void> Function(String) onCall;
  const RecordPreviewPage({super.key, required this.kind, required this.record, required this.onCall});

  String _createdDate() {
    final parsed = DateTime.tryParse((record['createdAt'] ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    return '$date - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  String _createdDateTimeFromRaw(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd} - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  List<String> _details() {
    if (kind == 'فایل') return [
      'متراژ: ${record['area'] ?? '-'} متر',
      'تعداد خواب: ${record['bedrooms'] ?? '-'}',
      'طبقه واحد: ${record['floor'] ?? '-'}',
      'تعداد طبقات ساختمان: ${record['buildingFloors'] ?? '-'}',
      'تعداد واحد در ساختمان: ${record['unitCount'] ?? '-'}',
      'سن بنا: ${record['buildingAge'] ?? '-'}',
      'نمای ساختمان: ${record['facade'] ?? '-'}',
      'قیمت کل: ${record['price'] ?? '-'}',
      'قیمت هر متر: ${record['pricePerMeter'] ?? '-'}',
      'محل فایل‌یابی / منبع استخراج: ${record['source'] ?? '-'}',
      'آدرس کامل: ${mergeFileAddress(record['address'], record['addressDetails'])}',
      'پارکینگ: ${record['parking'] ?? '-'} | آسانسور: ${record['elevator'] ?? '-'}',
      'انباری: ${record['storage'] ?? '-'} | بالکن: ${record['balcony'] ?? '-'}',
      'امکانات: ${record['features'] ?? '-'}',
      'مالک: ${record['owner'] ?? '-'}',
      'شماره مالک: ${record['ownerPhone'] ?? '-'}',
      'تاریخ ثبت اولیه: ${_createdDateTimeFromRaw(record['createdAt'])}',
      'آخرین بروزرسانی: ${_createdDateTimeFromRaw(record['updatedAt'] ?? record['createdAt'])}',
    ];
    if (kind == 'مشتری') return [
      'نام: ${record['name'] ?? '-'}',
      'جنسیت: ${record['gender'] ?? '-'}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'بودجه: ${record['budget'] ?? '-'}',
      'محدوده درخواستی: ${record['preferredArea'] ?? '-'}',
      'درخواست: ${record['request'] ?? '-'}',
      'درجه مشتری: ${record['grade'] ?? 'خاکستری'}',
      'توضیحات: ${record['notes'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
    ];
    return [
      'عنوان: ${record['subject'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
      'نوع پیگیری: ${record['type'] ?? '-'}',
      'مربوط به: ${record['person'] ?? '-'} ${record['personName'] ?? ''}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'تاریخ: ${record['date'] ?? '-'}',
      'ساعت: ${record['time'] ?? '-'}',
      'وضعیت: ${record['completed'] == true ? 'انجام‌شده' : 'در انتظار'}',
      'شرح: ${record['description'] ?? '-'}',
    ];
  }

  @override
  Widget build(BuildContext context) {
    final media = List<String>.from(record['media'] ?? const []);
    return Scaffold(
      appBar: AppBar(
        title: Text(kind == 'فایل' ? 'پیش‌نمایش فایل ملک' : kind == 'مشتری' ? 'پیش‌نمایش مشتری' : 'پیش‌نمایش پیگیری'),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.edit),
            label: const Text('ویرایش'),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        if (media.isNotEmpty) ...[
          SizedBox(
            height: 270,
            child: PageView.builder(
              itemCount: media.length,
              itemBuilder: (_, index) => _PreviewMedia(path: media[index]),
            ),
          ),
          const SizedBox(height: 8),
          Center(child: Text('رسانه ${media.length} مورد | برای دیدن مورد بعدی ورق بزن')),
          const SizedBox(height: 14),
        ] else if (kind == 'فایل') ...[
          Container(height: 170, decoration: BoxDecoration(color: tiffany.withOpacity(.25), borderRadius: BorderRadius.circular(14)), child: const Icon(Icons.apartment, size: 64, color: brand)),
          const SizedBox(height: 14),
        ],
        Card(child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(kind == 'فایل' ? '${record['area'] ?? '-'} متر | ${record['bedrooms'] ?? '-'} خواب' : kind == 'مشتری' ? (record['name'] ?? 'مشتری').toString() : (record['subject'] ?? 'پیگیری').toString(), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const Divider(height: 22),
            ..._details().map((line) => Padding(padding: const EdgeInsets.only(bottom: 9), child: Text(line, style: const TextStyle(fontSize: 14, height: 1.4)))),
            if (kind == 'فایل' && (record['ownerPhone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['ownerPhone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم با مالک'))),
            if (kind != 'فایل' && (record['phone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['phone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم'))),
          ]),
        )),
      ]),
    );
  }
}

class _FullscreenVideoPage extends StatefulWidget {
  final String path;
  const _FullscreenVideoPage({required this.path});

  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  late final VideoPlayerController controller;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    controller = VideoPlayerController.file(File(widget.path));
    controller.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      controller.play();
    }).catchError((_) {
      if (mounted) setState(() => failed = true);
    });
    controller.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_refresh);
    controller.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  String _time(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final ready = controller.value.isInitialized;
    final duration = ready ? controller.value.duration : Duration.zero;
    final position = ready ? controller.value.position : Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: failed
            ? const Center(child: Text('پخش این ویدئو ممکن نشد.', style: TextStyle(color: Colors.white)))
            : !ready
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      Center(
                        child: AspectRatio(
                          aspectRatio: controller.value.aspectRatio > 0 ? controller.value.aspectRatio : 16 / 9,
                          child: VideoPlayer(controller),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: IconButton.filledTonal(
                          tooltip: 'بستن تمام صفحه',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 8,
                        child: Row(
                          children: [
                            IconButton.filled(
                              onPressed: () => controller.value.isPlaying ? controller.pause() : controller.play(),
                              icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow),
                            ),
                            const SizedBox(width: 8),
                            Text(_time(position), style: const TextStyle(color: Colors.white)),
                            Expanded(
                              child: Slider(
                                value: currentMs,
                                max: maxMs,
                                onChanged: (value) => controller.seekTo(Duration(milliseconds: value.round())),
                              ),
                            ),
                            Text(_time(duration), style: const TextStyle(color: Colors.white)),
                          ],
                        ),
                      ),
                    ],
                  ),
      ),
    );
  }
}

class _PreviewMedia extends StatefulWidget {
  final String path;
  const _PreviewMedia({required this.path});
  @override
  State<_PreviewMedia> createState() => _PreviewMediaState();
}

class _PreviewMediaState extends State<_PreviewMedia> {
  VideoPlayerController? controller;
  bool failed = false;

  bool get _isImage => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(widget.path);
  bool get _isVideo => RegExp(r'\.(mp4|mov|m4v|3gp|mkv)$', caseSensitive: false).hasMatch(widget.path);

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      controller = VideoPlayerController.file(File(widget.path));
      controller!.initialize().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {
        if (mounted) setState(() => failed = true);
      });
    }
  }

  @override
  void dispose() {
    controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isImage) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: InteractiveViewer(
          child: Image.file(
            File(widget.path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image, size: 56)),
          ),
        ),
      );
    }
    if (_isVideo) {
      if (failed) return const Center(child: Text('پخش این ویدئو ممکن نشد.'));
      if (controller == null || !controller!.value.isInitialized) {
        return const Center(child: CircularProgressIndicator());
      }
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          alignment: Alignment.center,
          children: [
            AspectRatio(
              aspectRatio: controller!.value.aspectRatio,
              child: VideoPlayer(controller!),
            ),
            IconButton.filled(
              onPressed: () {
                if (controller!.value.isPlaying) {
                  controller!.pause();
                } else {
                  controller!.play();
                }
                setState(() {});
              },
              iconSize: 42,
              icon: Icon(controller!.value.isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton.filledTonal(
                tooltip: 'نمایش تمام صفحه',
                onPressed: () async {
                  await controller!.pause();
                  if (!mounted) return;
                  await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => _FullscreenVideoPage(path: widget.path),
                  ));
                  if (mounted) setState(() {});
                },
                icon: const Icon(Icons.fullscreen, size: 28),
              ),
            ),
          ],
        ),
      );
    }
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.insert_drive_file, size: 54),
          Text('پیوست صوتی یا فایل دیگر'),
        ],
      ),
    );
  }
}
), ' ');
}

String? customerGradeFromVoice(String input) {
  final text = input.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  if (!RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)').hasMatch(text)) return null;
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:طلایی|نزدیک\s*معامله)').hasMatch(text)) return 'طلایی';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:قرمز|داغ)').hasMatch(text)) return 'قرمز';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:زرد|گرم)').hasMatch(text)) return 'زرد';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:خاکستری|سرد)').hasMatch(text)) return 'خاکستری';
  return null;
}

String? phoneContactCategory(String name) {
  final normalized = name
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[\u200c\s]+'), ' ')
      .trim();
  if (normalized.contains('مالک')) return 'مالک';
  if (normalized.contains('خرید')) return 'مشتری';
  return null;
}

const Map<String, int> _spokenPersianNumbers = <String, int>{
  'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5,
  'شش': 6, 'شیش': 6, 'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10,
  'یازده': 11, 'دوازده': 12, 'سیزده': 13, 'چهارده': 14,
  'پانزده': 15, 'شانزده': 16, 'هفده': 17, 'هجده': 18,
  'هیجده': 18, 'نوزده': 19, 'بیست': 20, 'سی': 30, 'چهل': 40,
  'پنجاه': 50, 'شصت': 60, 'هفتاد': 70, 'هشتاد': 80, 'نود': 90,
  'صد': 100, 'دویست': 200, 'سیصد': 300, 'چهارصد': 400,
  'پانصد': 500, 'ششصد': 600, 'هفتصد': 700, 'هشتصد': 800,
  'نهصد': 900,
};

int _spokenNumberValue(String token) {
  final digits = token.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  final normalizedDigits = digits
      .replaceAll('۰','0').replaceAll('۱','1').replaceAll('۲','2')
      .replaceAll('۳','3').replaceAll('۴','4').replaceAll('۵','5')
      .replaceAll('۶','6').replaceAll('۷','7').replaceAll('۸','8')
      .replaceAll('۹','9').replaceAll('٠','0').replaceAll('١','1')
      .replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7')
      .replaceAll('٨','8').replaceAll('٩','9');
  return int.tryParse(normalizedDigits) ?? _spokenPersianNumbers[digits] ?? 0;
}

/// Converts spoken Persian money into Toman. A remainder after "میلیارد"
/// without an explicit unit is interpreted as millions (e.g. 47 billion + 500
/// means 47.5 billion), matching common real-estate speech.
int spokenAmountToman(String input) {
  final normalized = input
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll('٬', ' ').replaceAll(',', ' ')
      .replaceAll('،', ' ').replaceAll('و', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final tokens = normalized.split(' ').where((x) => x.isNotEmpty).toList();
  var total = 0;
  var current = 0;
  var lastScale = 0;
  var foundScale = false;
  for (final token in tokens) {
    final number = _spokenNumberValue(token);
    if (number > 0) {
      current += number;
      continue;
    }
    if (token == 'میلیارد' || token == 'میلیون' || token == 'هزار') {
      final scale = token == 'میلیارد'
          ? 1000000000
          : token == 'میلیون' ? 1000000 : 1000;
      total += (current == 0 ? 1 : current) * scale;
      current = 0;
      lastScale = scale;
      foundScale = true;
    }
  }
  if (current > 0) {
    total += current * (lastScale == 1000000000 ? 1000000 : 1);
  }
  if (foundScale) return total;
  return _spokenNumberValue(normalized);
}

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';
final ValueNotifier<bool> darkMode = ValueNotifier<bool>(false);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Tehran'));
  await _initializeClientNotifications();
  final prefs = await SharedPreferences.getInstance();
  darkMode.value = prefs.getBool('taj_dark_mode') ?? false;
  runApp(const TajMahalApp());
}

class TajMahalApp extends StatelessWidget {
  const TajMahalApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: darkMode,
    builder: (context, isDark, _) => MaterialApp(
      title: 'تاج محل پونک',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa'),
      supportedLocales: const [Locale('fa'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: Brightness.light),
        scaffoldBackgroundColor: const Color(0xFFD2E0D7),
        textTheme: ThemeData.light().textTheme.apply(bodyColor: const Color(0xFF18332D), displayColor: const Color(0xFF18332D)),
        primaryTextTheme: ThemeData.light().primaryTextTheme.apply(bodyColor: const Color(0xFF163B36), displayColor: const Color(0xFF163B36)),
        iconTheme: const IconThemeData(color: Color(0xFF24483F)),
        appBarTheme: const AppBarTheme(backgroundColor: tiffany, foregroundColor: Color(0xFF163B36), centerTitle: true),
        cardTheme: CardThemeData(color: Colors.white, surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFFB7C9BE)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: Colors.white, hintStyle: const TextStyle(color: Color(0xFF687B73)), labelStyle: const TextStyle(color: Color(0xFF36564C)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
      ),
      darkTheme: ThemeData(
        useMaterial3: true, brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF75B9A6), brightness: Brightness.dark).copyWith(
          surface: const Color(0xFF293832), onSurface: const Color(0xFFF1F5F2),
          onSurfaceVariant: const Color(0xFFC1D0C8), surfaceContainerHighest: const Color(0xFF43564F),
        ),
        scaffoldBackgroundColor: const Color(0xFF344640),
        textTheme: ThemeData.dark().textTheme.apply(bodyColor: const Color(0xFFF1F5F2), displayColor: const Color(0xFFF1F5F2)),
        primaryTextTheme: ThemeData.dark().primaryTextTheme.apply(bodyColor: Colors.white, displayColor: Colors.white),
        iconTheme: const IconThemeData(color: Color(0xFFD7E8E0)),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF40574E), foregroundColor: Colors.white, centerTitle: true),
        cardTheme: CardThemeData(color: const Color(0xFF43564F), surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFF60776C)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: const Color(0xFF293832), hintStyle: const TextStyle(color: Color(0xFFB6C7BE)), labelStyle: const TextStyle(color: Color(0xFFD4E3DC)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
        dividerColor: const Color(0xFF60776C),
      ),
      home: const MainPage(),
    ),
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

// Customer-first matching: accept files within 5 billion toman below
// or above the customer's budget. Location, area and features are not filters.
const int clientBudgetMatchRangeToman = 3000000000;

String _normalizeAreaName(String value) => value
    .replaceAll('ي', 'ی')
    .replaceAll('ك', 'ک')
    .replaceAll('آ', 'ا')
    .replaceAll(RegExp(r'[\s‌ـ\-]+'), '');

String fileNeighborhoodLabel(dynamic rawAddress) {
  final address = (rawAddress ?? '').toString().trim();
  final normalized = _normalizeAreaName(address);
  const known = <String>[
    'سازمان برنامه شمالی', 'جنت‌آباد شمالی', 'جنت‌آباد جنوبی',
    'جنت‌آباد مرکزی', 'چهار دیواری', 'سردار جنگل', 'شهرک نفت',
    'شهرک هما', 'باغ فیض', 'سازمان برنامه', 'اباذر', 'شهر زیبا',
    'شهران', 'فردوس', 'همیلا', 'پونک', 'میرزابابایی', 'گیشا',
  ];
  for (final name in known) {
    if (normalized.contains(_normalizeAreaName(name))) return name;
  }
  final firstPart = address.split(RegExp(r'[،,؛]')).first.trim();
  return firstPart.isEmpty ? address : firstPart;
}

Color? fileCardColor(String rawAddress) {
  final address = _normalizeAreaName(rawAddress);
  if (address.contains('نفت') || address.contains('چهاردیواری')) {
    return const Color(0xFFE67E22);
  }
  if (['شهرکهما', 'همیلا', 'پونک'].any(address.contains)) {
    return const Color(0xFFE5BD55);
  }
  if (address.contains('جنتاباد') &&
      ['شمالی', 'جنوبی', 'مرکزی'].any(address.contains)) {
    return const Color(0xFF287A50);
  }
  return null;
}

String fileCardAmenities(Map<String, dynamic> record) {
  const labels = <String, String>{
    'parking': 'پارکینگ',
    'elevator': 'آسانسور',
    'storage': 'انباری',
    'balcony': 'بالکن',
  };
  final available = labels.entries
      .where((entry) => (record[entry.key] ?? '').toString().trim() == 'دارد')
      .map((entry) => entry.value)
      .toList();
  return available.isEmpty ? 'امکانات ثبت نشده' : available.join(' | ');
}

String mergeFileAddress(dynamic address, dynamic legacyDetails) {
  final main = (address ?? '').toString().trim();
  final details = (legacyDetails ?? '').toString().trim();
  if (details.isEmpty) return main;
  if (main.isEmpty) return details;
  if (_normalizeAreaName(main).contains(_normalizeAreaName(details))) return main;
  return '$main، $details';
}

int clientBudgetDifference(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return 0x7fffffffffffffff;
  return (totalPrice - budget).abs();
}

bool matchesClientBudgetRecords(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return false;
  return (totalPrice - budget).abs() <= clientBudgetMatchRangeToman;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  static const MethodChannel _contactChannel = MethodChannel('taj_mahal/contacts');
  static const EventChannel _contactEvents = EventChannel('taj_mahal/contacts/events');
  StreamSubscription<dynamic>? _contactSubscription;
  bool _contactWatcherStarted = false;
  bool _dailyBackupInProgress = false;
  bool _matchingCacheReady = false;
  final Map<String, List<String>> _matchingFileIdsByClient = <String, List<String>>{};
  final Map<String, List<String>> _matchingClientIdsByFile = <String, List<String>>{};
  final Map<String, Map<String, dynamic>> _matchingFilesById = <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _matchingClientsById = <String, Map<String, dynamic>>{};

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Do not re-query the entire Android address book on every app resume.
      // Contact import runs once after the initial data load.
      _archiveExpiredFiles();
    }
  }

  Future<void> _startContactWatcher() async {
    if (_contactWatcherStarted) return;
    _contactWatcherStarted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      // This timestamp is set once on first activation. Android queries only
      // contacts changed after it; it never imports the existing address book.
      var activation = prefs.getInt('taj_contacts_activation_ms');
      if (activation == null) {
        activation = DateTime.now().millisecondsSinceEpoch;
        await prefs.setInt('taj_contacts_activation_ms', activation);
      }
      _contactSubscription ??= _contactEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is List) _importContactRows(event);
        },
        onError: (Object error) => debugPrint('Contact watcher error: $error'),
      );
      final rows = await _contactChannel.invokeListMethod<dynamic>(
        'startWatchingContacts',
        <String, dynamic>{'since': activation},
      ) ?? <dynamic>[];
      await _importContactRows(rows);
    } catch (e) {
      debugPrint('Contact watcher start failed: $e');
      _contactWatcherStarted = false;
    }
  }

  Future<void> _importContactRows(List<dynamic> rows) async {
    if (rows.isEmpty || !mounted) return;
    var changed = false;
    final knownPhones = <String>{};
    for (final record in <Map<String, dynamic>>[...clients, ...owners]) {
      final value = (record['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '');
      if (value.length >= 7) knownPhones.add(value);
    }
    for (final rawContact in rows) {
      if (rawContact is! Map) continue;
      final phone = (rawContact['phone'] ?? '').toString().trim();
      final normalized = phone.replaceAll(RegExp(r'[^0-9+]'), '');
      if (normalized.length < 7 || !knownPhones.add(normalized)) continue;
      final contactTitle = (rawContact['name'] ?? '').toString().trim();
      final category = phoneContactCategory(contactTitle);
      if (category == null) continue; // Ignore rental and unrelated contacts.
      final customerName = customerNameFromContactTitle(contactTitle);
      final parsedBudget = category == 'مشتری'
          ? extractCustomerBudgetToman(contactTitle)
          : null;
      final now = DateTime.now().toIso8601String();
      final contactRecord = <String, dynamic>{
        'name': customerName.isNotEmpty ? customerName : contactTitle,
        'phone': phone,
        if (parsedBudget != null) 'budget': formatCustomerBudgetToman(parsedBudget),
        'sourceContactId': (rawContact['contactId'] ?? '').toString(),
        'recordId': 'contact_$normalized',
        'createdAt': now,
        'updatedAt': now,
        'media': <String>[],
      };
      _logDailyActivity('مخاطب جدید از گوشی وارد شد', '$name | تماس: $phone | دسته: $category', category: 'مخاطبین');
      if (category == 'مالک') {
        owners.insert(0, contactRecord);
      } else {
        contactRecord['grade'] = 'خاکستری';
        contactRecord['isDraft'] = true;
        contactRecord['draftSource'] = 'phone_contact';
        clients.insert(0, contactRecord);
        await _scheduleClientReminder(contactRecord);
      }
      changed = true;
    }
    if (changed) {
      await persist();
      if (mounted) setState(() {});
    }
  }

  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> owners = [];
  List<Map<String, dynamic>> dailyLogs = [];
  List<Map<String, dynamic>> tasks = [];
  String fileSearch = '';
  String fileNeighborhood = 'همه محله‌ها';
  String fileBedrooms = 'همه خواب‌ها';
  String fileDateFilter = 'همه تاریخ‌ها';
  String fileSort = 'جدیدترین';
  String fileMinArea = '';
  String fileMaxArea = '';
  String fileMinPrice = '';
  String fileMaxPrice = '';
  String fileFloor = '';
  String fileYear = '';
  String fileParking = 'همه';
  String fileElevator = 'همه';
  String fileStorage = 'همه';
  String fileBalcony = 'همه';
  bool showTaskHistory = false;
  bool showArchivedFiles = false;
  final TextEditingController fileSearchController = TextEditingController();

  Future<void> _callPhone(String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (!await launchUrl(uri)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن شماره‌گیر ممکن نشد.')));
      }
    } catch (error) {
      debugPrint('Taj Mahal call action failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('شماره‌گیر گوشی در دسترس نیست.')));
    }
  }

  Future<void> toggleTheme() async {
    darkMode.value = !darkMode.value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('taj_dark_mode', darkMode.value);
  }

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); load(); }

  @override
  void dispose() {
    _contactSubscription?.cancel();
    fileSearchController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(dataKey);
    final rawFilters = p.getString('taj_file_filters_v1');
    if (rawFilters != null) {
      try {
        final saved = jsonDecode(rawFilters) as Map<String, dynamic>;
        fileSearch = (saved['search'] ?? '').toString();
        fileSearchController.text = fileSearch;
        fileNeighborhood = (saved['neighborhood'] ?? 'همه محله‌ها').toString();
        fileBedrooms = (saved['bedrooms'] ?? 'همه خواب‌ها').toString();
        fileDateFilter = (saved['dateFilter'] ?? 'همه تاریخ‌ها').toString();
        fileSort = (saved['sort'] ?? 'جدیدترین').toString();
        fileMinArea = (saved['minArea'] ?? '').toString();
        fileMaxArea = (saved['maxArea'] ?? '').toString();
        fileMinPrice = (saved['minPrice'] ?? '').toString();
        fileMaxPrice = (saved['maxPrice'] ?? '').toString();
        fileFloor = (saved['floor'] ?? '').toString();
        fileYear = (saved['year'] ?? '').toString();
        fileParking = (saved['parking'] ?? 'همه').toString();
        fileElevator = (saved['elevator'] ?? 'همه').toString();
        fileStorage = (saved['storage'] ?? 'همه').toString();
        fileBalcony = (saved['balcony'] ?? 'همه').toString();
      } catch (error) {
        debugPrint('Taj Mahal file filters restore failed: $error');
      }
    }
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        owners = (d['owners'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        dailyLogs = (d['dailyLogs'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (error) {
        debugPrint('Taj Mahal data loading failed: $error');
      }
    }
    await _archiveExpiredFiles();
    if (mounted) setState(() => busy = false);
    await _startContactWatcher();
  }

  Future<void> _archiveExpiredFiles() async {
    final now = DateTime.now();
    var changed = false;
    for (final file in files) {
      if (file['archived'] == true) continue;
      final createdAt = DateTime.tryParse((file['createdAt'] ?? '').toString());
      if (createdAt == null) continue;
      if (now.difference(createdAt).inDays >= 60) {
        file['archived'] = true;
        file['archivedAt'] = now.toIso8601String();
        _logDailyActivity('فایل به‌صورت خودکار بایگانی شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
        changed = true;
      }
    }
    if (!changed) return;
    _matchingCacheReady = false;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> restoreArchivedFile(Map<String, dynamic> file) async {
    file['archived'] = false;
    file.remove('archivedAt');
    _logDailyActivity('فایل از بایگانی بازگردانده شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
    _refreshMatchingForFile(file);
    await persist();
    if (mounted) setState(() {});
  }

  void _logDailyActivity(String title, String detail, {String category = 'فعالیت'}) {
    final now = DateTime.now();
    dailyLogs.insert(0, <String, dynamic>{
      'recordId': 'activity_${now.microsecondsSinceEpoch}',
      'date': _jalaliTodayKey(),
      'createdAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
      'text': detail.trim().isEmpty ? title : '$title\n$detail',
      'category': category,
      'isAutomatic': true,
    });
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    final encoded = jsonEncode({'files': files, 'clients': clients, 'owners': owners, 'dailyLogs': dailyLogs, 'tasks': tasks});
    final written = await p.setString(dataKey, encoded);
    if (!written) throw StateError('حافظه گوشی ذخیره اطلاعات را تأیید نکرد.');
    final readBack = p.getString(dataKey);
    if (readBack != encoded) {
      throw StateError('بررسی دوباره اطلاعات ذخیره‌شده با اطلاعات اصلی یکسان نیست.');
    }
    // Keep the interactive save path short. The full daily snapshot is written
    // asynchronously so large media collections cannot block the filing screen.
    unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
      debugPrint('Automatic local backup failed: $error');
    }));
  }

  // Write the existing v1 JSON backup format incrementally. Media bytes are
  // base64-encoded in chunks so a large photo/video collection is never loaded
  // into one giant in-memory Map<String, String>.
  Future<void> _writeBackupFile(File target) async {
    // Snapshot record metadata so the exported database and media paths belong
    // to one consistent point in time while files are streamed to disk.
    final fileSnapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final clientSnapshot = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final ownerSnapshot = owners.map((item) => Map<String, dynamic>.from(item)).toList();
    final dailyLogSnapshot = dailyLogs.map((item) => Map<String, dynamic>.from(item)).toList();
    final taskSnapshot = tasks.map((item) => Map<String, dynamic>.from(item)).toList();
    final mediaPaths = <String>{};
    for (final record in <Map<String, dynamic>>[...fileSnapshot, ...clientSnapshot, ...ownerSnapshot, ...taskSnapshot]) {
      for (final rawPath in List<String>.from(record['media'] ?? const [])) {
        final path = rawPath.trim();
        if (path.isNotEmpty) mediaPaths.add(path);
      }
    }

    final temp = File('${target.path}.partial_${DateTime.now().microsecondsSinceEpoch}');
    final sink = temp.openWrite();
    try {
      sink.write('{"format":"taj-mahal-poonak-backup","version":1,');
      sink.write('"createdAt":');
      sink.write(jsonEncode(DateTime.now().toIso8601String()));
      sink.write(',"data":');
      sink.write(jsonEncode({'files': fileSnapshot, 'clients': clientSnapshot, 'owners': ownerSnapshot, 'dailyLogs': dailyLogSnapshot, 'tasks': taskSnapshot}));
      sink.write(',"media":{');

      var first = true;
      for (final path in mediaPaths) {
        final mediaFile = File(path);
        if (!await mediaFile.exists()) {
          throw FileSystemException('رسانه ثبت‌شده پیدا نشد؛ پشتیبان کامل ساخته نشد.', path);
        }
        if (!first) sink.write(',');
        first = false;
        sink.write(jsonEncode(path));
        sink.write(':"');
        final encoder = base64.encoder.startChunkedConversion(
          StringConversionSink.fromStringSink(sink),
        );
        await for (final chunk in mediaFile.openRead()) {
          encoder.add(chunk);
        }
        encoder.close();
        sink.write('"');
      }
      sink.write('}}');
      await sink.flush();
      await sink.close();

      final check = await temp.open();
      try {
        final length = await check.length();
        if (length < 80) throw const FormatException('فایل پشتیبان خروجی ناقص است.');
        final header = await check.read(48);
        await check.setPosition(length - 2);
        final tail = await check.read(2);
        final headerText = utf8.decode(header, allowMalformed: true);
        final tailText = utf8.decode(tail, allowMalformed: true);
        if (!headerText.contains('taj-mahal-poonak-backup') || tailText != '}}') {
          throw const FormatException('بررسی سلامت فایل پشتیبان خروجی ناموفق بود.');
        }
      } finally {
        await check.close();
      }

      // Preserve the previous backup until the complete replacement is ready.
      File? previous;
      if (await target.exists()) {
        previous = File('${target.path}.previous_${DateTime.now().microsecondsSinceEpoch}');
        await target.rename(previous.path);
      }
      try {
        await temp.rename(target.path);
        if (previous != null && await previous.exists()) await previous.delete();
      } catch (_) {
        if (previous != null && await previous.exists() && !await target.exists()) {
          await previous.rename(target.path);
        }
        rethrow;
      }
    } catch (_) {
      await sink.close();
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  Future<void> _writeDailyLocalBackup() async {
    if (_dailyBackupInProgress) return;
    _dailyBackupInProgress = true;
    try {
      final root = await getApplicationDocumentsDirectory();
      final dir = Directory('${root.path}/taj_mahal_backups');
      if (!await dir.exists()) await dir.create(recursive: true);
      final now = tz.TZDateTime.now(tz.local);
      final day = Jalali.fromDateTime(now);
      final name = 'backup_${day.year}_${day.month.toString().padLeft(2, '0')}_${day.day.toString().padLeft(2, '0')}.json';
      await _writeBackupFile(File('${dir.path}/$name'));
    } finally {
      _dailyBackupInProgress = false;
    }
  }

  Future<void> exportBackup() async {
    File? stagedBackup;
    try {
      final now = DateTime.now();
      final fileName = 'taj_mahal_backup_${now.year}_${now.month}_${now.day}.json';
      // Build and verify the complete backup inside app-private temporary storage
      // before opening Android's document picker. This keeps incomplete exports
      // away from the destination selected by the user.
      final tempDir = await getTemporaryDirectory();
      stagedBackup = File('${tempDir.path}/$fileName');
      await _writeBackupFile(stagedBackup);

      final uri = await _backupStorageChannel.invokeMethod<String>(
        'createBackupDocument',
        <String, dynamic>{'fileName': fileName},
      );
      if (uri == null || uri.isEmpty) return;

      final copiedBytes = await _backupStorageChannel.invokeMethod<int>(
        'copyBackupToUri',
        <String, dynamic>{'sourcePath': stagedBackup.path, 'uri': uri},
      );
      final expectedBytes = await stagedBackup.length();
      if (copiedBytes == null || copiedBytes != expectedBytes) {
        throw StateError('تطبیق حجم فایل پشتیبان با مقصد ناموفق بود.');
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('نسخه پشتیبان کامل ذخیره شد.'),
        duration: Duration(seconds: 5),
      ));
    } catch (error, stack) {
      debugPrint('Backup export failed: $error\\n$stack');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ساخت نسخه پشتیبان ناموفق بود: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (stagedBackup != null) {
        try {
          if (await stagedBackup.exists()) await stagedBackup.delete();
        } catch (cleanupError) {
          debugPrint('Backup staging cleanup failed: $cleanupError');
        }
      }
    }
  }

  Future<void> importBackup() async {
    String? restoredMediaDir;
    var progressDialogShown = false;
    try {
      final picked = await FilePicker.platform.pickFiles(
        // Android document providers can report large JSON backups as octet-stream
        // and dim or hide them when a strict JSON MIME filter is applied. Let the
        // user select the backup, then validate its contents in the restore isolate.
        type: FileType.any,
        withData: false,
      );
      if (picked == null || picked.files.isEmpty) return;
      final backupPath = picked.files.single.path;
      if (backupPath == null || backupPath.isEmpty) {
        throw StateError('مسیر فایل پشتیبان در دسترس نیست؛ فایل را ابتدا در حافظه گوشی ذخیره کن.');
      }

      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
              SizedBox(width: 16),
              Expanded(child: Text('در حال بررسی و بازیابی نسخه پشتیبان...\nلطفاً برنامه را نبند.')),
            ],
          ),
        ),
      );
      progressDialogShown = true;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final root = await getApplicationDocumentsDirectory();
      // Parsing the large JSON and extracting base64 media happens in a worker
      // isolate. The current live records remain untouched until all files have
      // been restored and the new database payload has been verified.
      final restored = await compute(restoreBackupSnapshot, <String, dynamic>{
        'backupPath': backupPath,
        'rootPath': root.path,
      });
      restoredMediaDir = restored['mediaDirPath'] as String;
      final nextFiles = List<Map<String, dynamic>>.from(restored['files'] as List);
      final nextClients = List<Map<String, dynamic>>.from(restored['clients'] as List);
      final nextOwners = List<Map<String, dynamic>>.from(restored['owners'] as List);
      final nextDailyLogs = List<Map<String, dynamic>>.from(restored['dailyLogs'] as List);
      final nextTasks = List<Map<String, dynamic>>.from(restored['tasks'] as List);
      final encoded = jsonEncode({
        'files': nextFiles,
        'clients': nextClients,
        'owners': nextOwners,
        'dailyLogs': nextDailyLogs,
        'tasks': nextTasks,
      });

      final prefs = await SharedPreferences.getInstance();
      final previousStoredData = prefs.getString(dataKey);
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        // Roll back the persisted database if verification fails.
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        throw StateError('بررسی اطلاعات بازیابی‌شده ناموفق بود؛ اطلاعات قبلی حفظ شد.');
      }

      if (mounted) {
        setState(() {
          files = nextFiles;
          clients = nextClients;
          owners = nextOwners;
          dailyLogs = nextDailyLogs;
          tasks = nextTasks;
          _matchingCacheReady = false;
          _matchingFileIdsByClient.clear();
          _matchingClientIdsByFile.clear();
          _matchingFilesById.clear();
          _matchingClientsById.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی انجام شد؛ ${nextFiles.length} فایل، ${nextClients.length} مشتری و ${restored['mediaCount']} رسانه.'),
          duration: const Duration(seconds: 6),
        ));
      }
    } catch (error, stack) {
      debugPrint('Backup restore failed: $error\n$stack');
      if (restoredMediaDir != null) {
        try {
          final directory = Directory(restoredMediaDir);
          if (await directory.exists()) await directory.delete(recursive: true);
        } catch (cleanupError) {
          debugPrint('Restore staging cleanup failed: $cleanupError');
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی ناموفق بود؛ اطلاعات قبلی دست‌نخورده ماند. علت: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (progressDialogShown && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }

  Future<void> _saveFileFilters() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('taj_file_filters_v1', jsonEncode({
      'search': fileSearch, 'neighborhood': fileNeighborhood, 'bedrooms': fileBedrooms,
      'dateFilter': fileDateFilter, 'sort': fileSort, 'minArea': fileMinArea,
      'maxArea': fileMaxArea, 'minPrice': fileMinPrice, 'maxPrice': fileMaxPrice,
      'floor': fileFloor, 'year': fileYear, 'parking': fileParking,
      'elevator': fileElevator, 'storage': fileStorage, 'balcony': fileBalcony,
    }));
  }

  List<Map<String, dynamic>> listFor(String kind) {
    switch (kind) {
      case 'فایل': return files;
      case 'مشتری': return clients;
      case 'پیگیری': return tasks;
      default: throw ArgumentError.value(kind, 'kind', 'نوع پرونده نامعتبر است');
    }
  }

  Future<void> edit(String kind, {Map<String, dynamic>? old, int? index}) async {
    // Never let an unknown or mismatched form silently fall through into tasks.
    if (!const ['فایل', 'مشتری', 'پیگیری'].contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'نوع فرم نامعتبر است');
    }
    final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => RecordForm(kind: kind, old: old)));
    if (result == null) return;
    final savedKind = result['_recordKind'];
    if (savedKind != null && savedKind != kind) {
      throw StateError('نوع فرم ذخیره‌شده با بخش مقصد یکسان نیست: $savedKind / $kind');
    }
    final list = listFor(kind);
    final previousRecords = List<Map<String, dynamic>>.from(list);
    final previousDailyLogs = List<Map<String, dynamic>>.from(dailyLogs);
    if (kind == 'فایل') {
      // Commit file records to the dedicated files collection and verify the
      // SharedPreferences write before showing the new card in the UI.
      final previousFiles = files;
      final nextFiles = List<Map<String, dynamic>>.from(files);
      if (index == null) {
        nextFiles.insert(0, Map<String, dynamic>.from(result));
      } else {
        final safeIndex = nextFiles.indexWhere((item) => identical(item, old));
        final targetIndex = safeIndex >= 0 ? safeIndex : index;
        if (targetIndex < 0 || targetIndex >= nextFiles.length) {
          throw RangeError('فایل برای ویرایش در دفتر فایل‌ها پیدا نشد.');
        }
        nextFiles[targetIndex] = Map<String, dynamic>.from(result);
      }
      files = nextFiles;
      _refreshMatchingForFile(result);
      try {
        await persist();
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(dataKey);
        final decoded = saved == null ? <String, dynamic>{} : jsonDecode(saved) as Map<String, dynamic>;
        final savedFiles = (decoded['files'] as List? ?? []);
        final expectedRecordId = (result['recordId'] ?? '').toString();
        final confirmed = expectedRecordId.isNotEmpty && savedFiles.any((item) {
          if (item is! Map) return false;
          return (item['recordId'] ?? '').toString() == expectedRecordId;
        });
        if (!confirmed) throw StateError('تأیید ذخیره فایل در حافظه گوشی انجام نشد.');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('فایل با موفقیت در دفتر فایل‌ها ذخیره شد.'),
            duration: Duration(seconds: 3),
          ));
        }
      } catch (error) {
        files = previousFiles;
        debugPrint('Taj Mahal file save failed: $error');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('ذخیره فایل انجام نشد: $error'),
            duration: const Duration(seconds: 6),
          ));
        }
        return;
      }
    } else {
      setState(() { if (index == null) { list.insert(0, result); } else { list[index] = result; } });
    }
    if (kind == 'مشتری' && old != null) {
      result.remove('isDraft'); result.remove('draftSource'); result.remove('sourceContactId');
      const rank = {'خاکستری': 0, 'زرد': 1, 'قرمز': 2, 'طلایی': 3};
      final before = rank[(old['grade'] ?? 'خاکستری').toString()] ?? 0;
      final after = rank[(result['grade'] ?? 'خاکستری').toString()] ?? 0;
      if (after > before) {
        final now = DateTime.now();
        final date = _jalaliTodayKey();
        tasks.insert(0, {
          'subject': 'پیگیری مشتری ارتقایافته: ${result['name'] ?? ''}',
          'type': 'تماس', 'person': 'مشتری', 'phone': result['phone'] ?? '',
          'date': date, 'time': '', 'completed': false,
          'description': 'درجه مشتری از ${old['grade'] ?? 'خاکستری'} به ${result['grade']} تغییر کرد؛ تماس و پیگیری انجام شود.',
          'createdAt': now.toIso8601String(),
        });
      }
    }
    if (kind == 'مشتری') _refreshMatchingForClient(result);
    // ثبت مشتری و فایل فقط در آمار خانه انجام می‌شود؛ دفترچه روزانه
    // مخصوص رویدادهای عملیاتی و نتیجه پیگیری‌هاست.
    if (kind == 'پیگیری') {
      final activityTitle = 'پیگیری ${old == null ? 'ثبت شد' : 'ویرایش شد'}';
      final activityDetail = '${result['subject'] ?? 'پیگیری'} | ${result['type'] ?? ''} | ${result['date'] ?? ''} ${result['time'] ?? ''}';
      _logDailyActivity(activityTitle, activityDetail, category: 'پیگیری');
    }
    try {
      // Persist the record before scheduling optional notifications. A failure
      // in Android notification APIs must never prevent a customer from saving.
      await persist();
      final prefs = await SharedPreferences.getInstance();
      final rawSaved = prefs.getString(dataKey);
      if (rawSaved == null) throw StateError('اطلاعات در حافظه گوشی پیدا نشد.');
      final decoded = jsonDecode(rawSaved) as Map<String, dynamic>;
      final collectionName = kind == 'مشتری' ? 'clients' : kind == 'پیگیری' ? 'tasks' : 'files';
      final savedRecords = (decoded[collectionName] as List? ?? const []);
      final expectedId = (result['recordId'] ?? '').toString();
      final confirmed = expectedId.isNotEmpty && savedRecords.any((item) =>
        item is Map && (item['recordId'] ?? '').toString() == expectedId);
      if (!confirmed) throw StateError('تأیید ذخیره اطلاعات در حافظه گوشی انجام نشد.');
    } catch (error) {
      if (kind != 'فایل') {
        list
          ..clear()
          ..addAll(previousRecords);
        dailyLogs
          ..clear()
          ..addAll(previousDailyLogs);
      }
      debugPrint('Taj Mahal $kind save failed: $error');
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ذخیره $kind انجام نشد: $error'),
          duration: const Duration(seconds: 6),
        ));
      }
      return;
    }
    if (kind == 'مشتری' && index == null) {
      try {
        await _scheduleClientReminder(result);
      } catch (error) {
        // Keep the saved customer even if Android refuses to schedule a reminder.
        debugPrint('Customer reminder scheduling failed after save: $error');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('مشتری ذخیره شد؛ اما تنظیم اعلان یادآوری ناموفق بود.'),
          ));
        }
      }
    }
  }

  Future<void> moveTaskToTomorrow(Map<String, dynamic> task) async {
    final tomorrow = Jalali.fromDateTime(tz.TZDateTime.now(tz.local)).addDays(1);
    task['date'] = '${tomorrow.year.toString().padLeft(4,'0')}-${tomorrow.month.toString().padLeft(2,'0')}-${tomorrow.day.toString().padLeft(2,'0')}';
    task['completed'] = false;
    _logDailyActivity('پیگیری به فردا منتقل شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('پیگیری به فهرست فردا منتقل شد.'),
      ));
    }
  }

  Future<void> remove(String kind, int index) async {
    final list = listFor(kind);
    if (index < 0 || index >= list.length) return;
    final removed = list[index];
    if (kind == 'مشتری') await _cancelClientReminder(removed);
    if (_matchingCacheReady && kind == 'فایل') {
      final key = _matchKey(removed);
      _matchingFilesById.remove(key);
      _matchingClientIdsByFile.remove(key);
      for (final ids in _matchingFileIdsByClient.values) {
        ids.remove(key);
      }
    } else if (_matchingCacheReady && kind == 'مشتری') {
      final key = _matchKey(removed);
      _matchingClientsById.remove(key);
      _matchingFileIdsByClient.remove(key);
      for (final ids in _matchingClientIdsByFile.values) {
        ids.remove(key);
      }
    }
    setState(() => list.removeAt(index));
    final removedTitle = kind == 'فایل'
        ? '${removed['area'] ?? '-'} متر | ${removed['address'] ?? ''}'
        : kind == 'مشتری' ? '${removed['name'] ?? 'مشتری'} | ${removed['phone'] ?? '-'}'
        : '${removed['subject'] ?? 'پیگیری'}';
    _logDailyActivity('${kind} حذف شد', removedTitle, category: 'حذف');
    await persist();
  }

  // تنها معیار تطبیق: اختلاف قیمت کل فایل با بودجه مشتری حداکثر ۳ میلیارد.
  bool _matchesClientBudget(Map<String, dynamic> client, Map<String, dynamic> file) =>
      matchesClientBudgetRecords(client, file);

  String _matchKey(Map<String, dynamic> record) {
    final id = (record['recordId'] ?? '').toString().trim();
    return id.isNotEmpty ? id : 'legacy_${identityHashCode(record)}';
  }

  void _ensureMatchingCache() {
    if (_matchingCacheReady) return;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    for (final file in files.where((item) => item['archived'] != true)) {
      _matchingFilesById[_matchKey(file)] = file;
    }
    for (final client in clients.where((item) => item['isDraft'] != true)) {
      final clientKey = _matchKey(client);
      _matchingClientsById[clientKey] = client;
      final matchedFileIds = <String>[];
      for (final entry in _matchingFilesById.entries) {
        if (_matchesClientBudget(client, entry.value)) {
          matchedFileIds.add(entry.key);
          _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
        }
      }
      _matchingFileIdsByClient[clientKey] = matchedFileIds;
    }
    _matchingCacheReady = true;
  }

  void _refreshMatchingForClient(Map<String, dynamic> client) {
    if (!_matchingCacheReady) return;
    final clientKey = _matchKey(client);
    for (final ids in _matchingClientIdsByFile.values) {
      ids.remove(clientKey);
    }
    _matchingFileIdsByClient.remove(clientKey);
    _matchingClientsById.remove(clientKey);
    if (client['isDraft'] == true) return;
    _matchingClientsById[clientKey] = client;
    final matchedFileIds = <String>[];
    for (final entry in _matchingFilesById.entries) {
      if (_matchesClientBudget(client, entry.value)) {
        matchedFileIds.add(entry.key);
        _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
      }
    }
    _matchingFileIdsByClient[clientKey] = matchedFileIds;
  }

  void _refreshMatchingForFile(Map<String, dynamic> file) {
    if (!_matchingCacheReady) return;
    final fileKey = _matchKey(file);
    for (final ids in _matchingFileIdsByClient.values) {
      ids.remove(fileKey);
    }
    _matchingClientIdsByFile.remove(fileKey);
    _matchingFilesById.remove(fileKey);
    if (file['archived'] == true) return;
    _matchingFilesById[fileKey] = file;
    for (final entry in _matchingClientsById.entries) {
      if (_matchesClientBudget(entry.value, file)) {
        _matchingFileIdsByClient.putIfAbsent(entry.key, () => <String>[]).add(fileKey);
        _matchingClientIdsByFile.putIfAbsent(fileKey, () => <String>[]).add(entry.key);
      }
    }
  }

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> client) {
    _ensureMatchingCache();
    final ids = _matchingFileIdsByClient[_matchKey(client)] ?? const <String>[];
    final matches = ids.map((id) => _matchingFilesById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) {
      final difference = clientBudgetDifference(client, a).compareTo(clientBudgetDifference(client, b));
      if (difference != 0) return difference;
      return money(a['price']).compareTo(money(b['price']));
    });
    return matches;
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> file) {
    _ensureMatchingCache();
    final ids = _matchingClientIdsByFile[_matchKey(file)] ?? const <String>[];
    final matches = ids.map((id) => _matchingClientsById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) =>
      clientBudgetDifference(a, file).compareTo(clientBudgetDifference(b, file))
    );
    return matches;
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'مالکین', 'پیگیری‌ها', 'تنظیمات'];
    final dueTasks = _dueFollowUpTasks();
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold)), actions: [ValueListenableBuilder<bool>(valueListenable: darkMode, builder: (_, isDark, __) => IconButton(tooltip: isDark ? 'حالت روشن' : 'حالت تاریک', icon: Icon(isDark ? Icons.light_mode : Icons.dark_mode), onPressed: toggleTheme)), IconButton(tooltip: 'یادآور جدید', icon: const Icon(Icons.note_add), onPressed: () => edit('پیگیری')), IconButton(tooltip: 'جست‌وجوی مرکزی', icon: const Icon(Icons.search), onPressed: openGlobalSearch)]),
      body: busy ? const Center(child: CircularProgressIndicator()) : Column(children: [
        if (dueTasks.isNotEmpty) _dueFollowUpBanner(dueTasks),
        Expanded(child: IndexedStack(index: tab, children: [
          dashboard(),
          records('فایل', files),
          records('مشتری', clients),
          ownersPage(),
          records('پیگیری', tasks),
          settingsPage(),
        ])),
      ]),
      floatingActionButton: tab == 0 || tab == 3 || tab == 5 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: [
        const NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        const NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        const NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        const NavigationDestination(icon: Icon(Icons.person_outline), label: 'مالکین'),
        NavigationDestination(
          icon: Badge(
            isLabelVisible: dueTasks.isNotEmpty,
            label: Text(dueTasks.length.toString()),
            child: const Icon(Icons.event_note),
          ),
          label: 'پیگیری‌ها',
        ),
        const NavigationDestination(icon: Icon(Icons.settings), label: 'تنظیمات'),
      ]),
    );
  }

  void openGlobalSearch() {
    showDialog(context: context, builder: (dialogContext) {
      String query = '';
      return StatefulBuilder(builder: (context, refresh) {
        final q = query.trim().toLowerCase();
        final results = <Map<String, dynamic>>[];
        void addAll(String kind, List<Map<String, dynamic>> source) {
          for (final item in source) {
            final haystack = item.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
            if (q.isNotEmpty && haystack.contains(q)) results.add({'kind': kind, 'item': item});
          }
        }
        addAll('فایل', files); addAll('مشتری', clients); addAll('پیگیری', tasks);
        return AlertDialog(title: const Text('جست‌وجوی مرکزی'),
          content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(autofocus: true, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'نام، شماره، آدرس، متراژ یا قیمت...'), onChanged: (v) => refresh(() => query = v)),
            const SizedBox(height: 8),
            SizedBox(height: 300, child: q.isEmpty ? const Center(child: Text('برای جست‌وجو نام یا شماره را وارد کن.')) : results.isEmpty ? const Center(child: Text('نتیجه‌ای پیدا نشد.')) : ListView.builder(itemCount: results.length, itemBuilder: (_, i) {
              final item = results[i]['item'] as Map<String, dynamic>;
              final kind = results[i]['kind'] as String;
              final title = kind == 'فایل' ? '${item['area'] ?? '-'} متر | ${item['address'] ?? ''}' : kind == 'مشتری' ? '${item['name'] ?? 'مشتری'} | ${item['phone'] ?? ''}' : '${item['subject'] ?? 'پیگیری'} | ${item['phone'] ?? ''}';
              return ListTile(dense: true, leading: Icon(kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : Icons.event_note), title: Text(title), subtitle: Text(kind), onTap: () { Navigator.pop(dialogContext); setState(() => tab = kind == 'فایل' ? 1 : kind == 'مشتری' ? 2 : 4); edit(kind, old: item, index: listFor(kind).indexOf(item)); });
            })),
          ])), actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('بستن'))]);
      });
    });
  }

  String _tehranDayKey(DateTime value) {
    final d = tz.TZDateTime.from(value, tz.local);
    return '${d.year.toString().padLeft(4,'0')}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}';
  }

  String _createdAtJalaliLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd}';
  }

  String _createdAtDateTimeLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return 'ثبت قدیمی - ساعت نامشخص';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    final hour = tehran.hour.toString().padLeft(2, '0');
    final minute = tehran.minute.toString().padLeft(2, '0');
    return '$date - ساعت $hour:$minute';
  }

  String _jalaliTodayKey() {
    final j = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
  }

  String _normalizedTaskDateKey(dynamic raw) {
    final parts = (raw ?? '').toString().split('-');
    if (parts.length != 3) return '';
    final values = parts.map((part) => int.tryParse(part) ?? 0).toList();
    if (values[0] >= 1900) {
      final j = Jalali.fromDateTime(DateTime(values[0], values[1], values[2]));
      return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
    }
    if (values[0] >= 1300 && values[0] < 1700) {
      return '${values[0].toString().padLeft(4,'0')}-${values[1].toString().padLeft(2,'0')}-${values[2].toString().padLeft(2,'0')}';
    }
    return '';
  }

  bool _createdToday(Map<String, dynamic> item) {
    final raw = item['createdAt']?.toString() ?? '';
    final parsed = DateTime.tryParse(raw);
    return parsed != null && _tehranDayKey(parsed) == _tehranDayKey(DateTime.now());
  }

  bool _completedToday(Map<String, dynamic> task) {
    final completedAt = DateTime.tryParse((task['completedAt'] ?? '').toString());
    if (completedAt != null) return _tehranDayKey(completedAt) == _tehranDayKey(DateTime.now());
    return task['completed'] == true && _normalizedTaskDateKey(task['date']) == _jalaliTodayKey();
  }

  List<Map<String, dynamic>> _dueFollowUpTasks() {
    final today = _jalaliTodayKey();
    final now = tz.TZDateTime.now(tz.local);
    final currentMinutes = now.hour * 60 + now.minute;
    return tasks.where((task) {
      if (task['completed'] == true || task['acknowledged'] == true) return false;
      final date = _normalizedTaskDateKey(task['date']);
      if (date.isEmpty || date.compareTo(today) > 0) return false;
      if (date.compareTo(today) < 0) return true;
      var rawTime = (task['time'] ?? '').toString().trim();
      const fa = '۰۱۲۳۴۵۶۷۸۹';
      const ar = '٠١٢٣٤٥٦٧٨٩';
      for (var i = 0; i < 10; i++) {
        rawTime = rawTime.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
      }
      final parts = rawTime.split(':');
      if (parts.length != 2) return true;
      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) return true;
      return hour * 60 + minute <= currentMinutes;
    }).toList();
  }

  Future<void> _completeDueTask(Map<String, dynamic> task) async {
    final resultController = TextEditingController(text: (task['result'] ?? '').toString());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('نتیجه پیگیری'),
        content: TextField(
          controller: resultController,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: const InputDecoration(
            labelText: 'نتیجه تماس یا پیگیری',
            hintText: 'مثلاً تماس انجام شد؛ مشتری فایل را پسندید و برای بازدید فردا هماهنگ شد.',
            alignLabelWithHint: true,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ثبت نتیجه و تکمیل')),
        ],
      ),
    );
    if (confirmed != true) {
      resultController.dispose();
      return;
    }
    final result = resultController.text.trim();
    resultController.dispose();
    if (result.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('برای تکمیل پیگیری، نتیجه تماس را بنویس.'),
        ));
      }
      return;
    }
    final now = DateTime.now();
    task['result'] = result;
    task['completed'] = true;
    task['completedAt'] = now.toIso8601String();
    final detail = [
      (task['subject'] ?? task['type'] ?? 'پیگیری').toString(),
      if ((task['personName'] ?? '').toString().isNotEmpty) task['personName'].toString(),
      if ((task['phone'] ?? '').toString().isNotEmpty) task['phone'].toString(),
      if (result.isNotEmpty) 'نتیجه: $result' else 'نتیجه: بدون توضیح ثبت شد',
    ].join(' | ');
    _logDailyActivity('پیگیری انجام شد', detail, category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> _acknowledgeDueTask(Map<String, dynamic> task) async {
    task['acknowledged'] = true;
    task['acknowledgedAt'] = DateTime.now().toIso8601String();
    _logDailyActivity('اعلان پیگیری تأیید شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Widget _dueFollowUpBanner(List<Map<String, dynamic>> dueTasks) {
    return Material(
      color: const Color(0xFFFFF1C9),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.notifications_active, color: Color(0xFF8A5A00)),
              const SizedBox(width: 8),
              Expanded(child: Text('پیگیری‌های سررسیدشده: ${dueTasks.length}', style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF704900)))),
              TextButton(onPressed: () => setState(() => tab = 4), child: const Text('همه پیگیری‌ها')),
            ]),
            SizedBox(
              height: 92,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: dueTasks.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final task = dueTasks[index];
                  final person = '${task['person'] ?? ''} ${task['personName'] ?? ''}'.trim();
                  final title = (task['subject'] ?? task['type'] ?? 'پیگیری').toString();
                  final dateTime = '${task['date'] ?? '-'} | ${task['time'] ?? '-'}';
                  return Container(
                    width: 270,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFE0C77D))),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF40321A))),
                      Text('$person  •  $dateTime', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF594A31))),
                      const Spacer(),
                      Row(children: [
                        Expanded(child: Text('اولویت: ${(task['priority'] ?? 'عادی').toString()}', style: const TextStyle(fontSize: 11, color: Color(0xFF594A31)))),
                        IconButton(tooltip: 'انجام شد', visualDensity: VisualDensity.compact, onPressed: () => _completeDueTask(task), icon: const Icon(Icons.check_circle, color: Color(0xFF287A50), size: 20)),
                        IconButton(tooltip: 'تأیید و بستن اعلان', visualDensity: VisualDensity.compact, onPressed: () => _acknowledgeDueTask(task), icon: const Icon(Icons.visibility_off, color: Color(0xFF8A5A00), size: 20)),
                      ]),
                    ]),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _areaValue(dynamic value) =>
      double.tryParse((value ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;

  Future<void> _showFileFilters() async {
    final minArea = TextEditingController(text: fileMinArea);
    final maxArea = TextEditingController(text: fileMaxArea);
    final minPrice = TextEditingController(text: fileMinPrice);
    final maxPrice = TextEditingController(text: fileMaxPrice);
    final floor = TextEditingController(text: fileFloor);
    final year = TextEditingController(text: fileYear);
    var neighborhood = fileNeighborhood;
    var bedrooms = fileBedrooms;
    var dateFilter = fileDateFilter;
    var sort = fileSort;
    var parking = fileParking;
    var elevator = fileElevator;
    var storage = fileStorage;
    var balcony = fileBalcony;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        title: const Text('فیلتر فایل‌ها'),
        content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(value: neighborhood, decoration: const InputDecoration(labelText: 'محله'), items: const ['همه محله‌ها','پونک','سردار جنگل','همیلا','شهرک هما','جنت‌آباد مرکزی','جنت‌آباد جنوبی','جنت‌آباد شمالی','چهار دیواری','اباذر','شهرک نفت','باغ فیض','سازمان برنامه شمالی','سازمان برنامه','فردوس','شهران','شهر زیبا'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => neighborhood = v ?? 'همه محله‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: bedrooms, decoration: const InputDecoration(labelText: 'تعداد خواب'), items: const ['همه خواب‌ها','۱','۲','۳','۴'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => bedrooms = v ?? 'همه خواب‌ها')),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل متراژ'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر متراژ')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل قیمت'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر قیمت')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: floor, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'طبقه'))), const SizedBox(width: 8), Expanded(child: TextField(controller: year, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سن بنا')))]),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: parking, decoration: const InputDecoration(labelText: 'پارکینگ'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => parking = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: elevator, decoration: const InputDecoration(labelText: 'آسانسور'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => elevator = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: storage, decoration: const InputDecoration(labelText: 'انباری'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => storage = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: balcony, decoration: const InputDecoration(labelText: 'بالکن'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => balcony = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: dateFilter, decoration: const InputDecoration(labelText: 'تاریخ ثبت'), items: const ['همه تاریخ‌ها','امروز','۳ روز اخیر','یک هفته اخیر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => dateFilter = v ?? 'همه تاریخ‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: sort, decoration: const InputDecoration(labelText: 'مرتب‌سازی'), items: const ['جدیدترین','ارزان‌ترین','گران‌ترین','بیشترین متراژ'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => sort = v ?? 'جدیدترین')),
        ]))),
        actions: [
          TextButton(onPressed: () { minArea.clear(); maxArea.clear(); minPrice.clear(); maxPrice.clear(); floor.clear(); year.clear(); refresh(() { neighborhood='همه محله‌ها'; bedrooms='همه خواب‌ها'; parking='همه'; elevator='همه'; storage='همه'; balcony='همه'; dateFilter='همه تاریخ‌ها'; sort='جدیدترین'; }); }, child: const Text('پاک‌کردن فیلترها')),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () async { setState(() { fileNeighborhood=neighborhood; fileBedrooms=bedrooms; fileDateFilter=dateFilter; fileSort=sort; fileMinArea=minArea.text; fileMaxArea=maxArea.text; fileMinPrice=minPrice.text; fileMaxPrice=maxPrice.text; fileFloor=floor.text; fileYear=year.text; fileParking=parking; fileElevator=elevator; fileStorage=storage; fileBalcony=balcony; }); await _saveFileFilters(); if (dialogContext.mounted) Navigator.pop(dialogContext); }, child: const Text('اعمال فیلتر')),
        ],
      ),
    ));
    minArea.dispose(); maxArea.dispose(); minPrice.dispose(); maxPrice.dispose(); floor.dispose(); year.dispose();
  }

  Future<void> showDailyLogs() async {
    // Hide historical auto-entries for customer/file creation as well.
    final visibleLogs = dailyLogs.where((log) {
      final category = (log['category'] ?? '').toString();
      return category != 'مشتری' && category != 'فایل';
    }).toList();
    final todayKey = _jalaliTodayKey();
    final todayFiles = files.where(_createdToday).length;
    final todayClients = clients.where(_createdToday).length;
    final todayTasks = tasks.where((task) => _normalizedTaskDateKey(task['date']) == todayKey).length;
    final completedToday = tasks.where(_completedToday).length;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .78,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                const Expanded(child: Text('دفتر گزارش روزانه', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editDailyLog();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('یادداشت جدید'),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Align(
                alignment: Alignment.centerRight,
                child: Text('امروز: $todayFiles فایل ثبت‌شده | $todayClients مشتری | $todayTasks پیگیری | $completedToday انجام‌شده',
                  style: TextStyle(fontSize: 12, color: Theme.of(sheetContext).colorScheme.onSurfaceVariant)),
              ),
            ),
            Expanded(
              child: visibleLogs.isEmpty
                ? const Center(child: Text('هنوز گزارشی ثبت نشده است.'))
                : ListView.builder(
                    itemCount: visibleLogs.length,
                    itemBuilder: (_, index) {
                      final log = visibleLogs[index];
                      return ListTile(
                        title: Text('${log['date'] ?? ''}  |  ${log['category'] ?? 'یادداشت'}'),
                        subtitle: Text((log['text'] ?? '').toString(), maxLines: 4, overflow: TextOverflow.ellipsis),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _editDailyLog(existing: log);
                        },
                        trailing: IconButton(
                          tooltip: 'حذف گزارش',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            setState(() => dailyLogs.remove(log));
                            await persist();
                            if (sheetContext.mounted) Navigator.pop(sheetContext);
                            if (mounted) showDailyLogs();
                          },
                        ),
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _editDailyLog({Map<String, dynamic>? existing}) async {
    final controller = TextEditingController(text: (existing?['text'] ?? '').toString());
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(existing == null ? 'یادداشت روزانه جدید' : 'ویرایش گزارش روزانه'),
        content: TextField(
          controller: controller,
          minLines: 4,
          maxLines: 9,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'گزارش تماس‌ها، مذاکرات، نتیجه کارها و برنامه فردا...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ذخیره')),
        ],
      ),
    );
    if (saved == true && controller.text.trim().isNotEmpty) {
      final now = DateTime.now();
      final entry = existing ?? <String, dynamic>{
        'recordId': 'daily_${now.microsecondsSinceEpoch}',
        'createdAt': now.toIso8601String(),
      };
      entry['text'] = controller.text.trim();
      entry['date'] = existing == null ? _jalaliTodayKey() : (existing['date'] ?? _jalaliTodayKey());
      entry['updatedAt'] = now.toIso8601String();
      if (existing == null) dailyLogs.insert(0, entry);
      await persist();
      if (mounted) setState(() {});
    }
    controller.dispose();
  }

  void _showDailyReportDetails(String title, String kind, List<Map<String, dynamic>> records) {
    final ordered = List<Map<String, dynamic>>.from(records);
    if (kind == 'پیگیری') {
      ordered.sort((a, b) => ('${a['time'] ?? ''}').compareTo('${b['time'] ?? ''}'));
    } else {
      ordered.sort((a, b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .82,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
              child: Row(children: [
                Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                Text('${ordered.length} مورد', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: ordered.isEmpty
                ? const Center(child: Text('برای امروز موردی ثبت نشده است.'))
                : ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: ordered.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      final item = ordered[index];
                      final heading = kind == 'فایل'
                        ? '${item['area'] ?? '-'} متر | ${item['bedrooms'] ?? '-'} خواب'
                        : kind == 'مشتری'
                          ? (item['name'] ?? 'مشتری').toString()
                          : (item['subject'] ?? item['type'] ?? 'پیگیری').toString();
                      final subtitle = kind == 'فایل'
                        ? 'آخرین بروزرسانی: ${_createdAtDateTimeLabel(item['updatedAt'] ?? item['createdAt'])}'
                        : kind == 'مشتری'
                          ? 'بودجه: ${item['budget'] ?? '-'} | تماس: ${item['phone'] ?? '-'}\nمحدوده: ${item['preferredArea'] ?? '-'} | درجه: ${item['grade'] ?? 'خاکستری'}\nثبت: ${_createdAtDateTimeLabel(item['createdAt'])}'
                          : '${item['type'] ?? 'سایر'} | ${item['person'] ?? ''} ${item['personName'] ?? ''}\nساعت: ${item['time'] ?? '-'} | شرح: ${item['description'] ?? '-'}\nوضعیت: ${item['completed'] == true ? 'انجام‌شده' : 'در انتظار'}';
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                        leading: Icon(
                          kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : (item['completed'] == true ? Icons.check_circle : Icons.event_note),
                          color: item['completed'] == true ? Colors.green : brand,
                        ),
                        title: Text(heading, style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(subtitle, maxLines: 4, overflow: TextOverflow.ellipsis),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (((kind == 'فایل' ? item['ownerPhone'] : item['phone']) ?? '').toString().trim().isNotEmpty)
                            IconButton(tooltip: 'تماس مستقیم', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone((kind == 'فایل' ? item['ownerPhone'] : item['phone']).toString())),
                          const Icon(Icons.chevron_left),
                        ]),
                        onTap: () {
                          final originalIndex = listFor(kind).indexOf(item);
                          Navigator.pop(sheetContext);
                          if (originalIndex >= 0) openRecordPreview(kind, item, originalIndex);
                        },
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget dashboard() {
    final today = _jalaliTodayKey();
    final todaysTasks = tasks.where((t) => _normalizedTaskDateKey(t['date']) == today).toList();
    final completedTasks = tasks.where(_completedToday).toList();
    final dueOrOverdueTasks = tasks.where((t) {
      final key = _normalizedTaskDateKey(t['date']);
      return t['completed'] != true && key.isNotEmpty && key.compareTo(today) <= 0;
    }).toList();
    final todaysFiles = files.where(_createdToday).toList();
    final todaysClients = clients.where(_createdToday).toList();
    final completedInspections = completedTasks.where((t) => (t['type'] ?? '').toString() == 'کارشناسی').toList();
    final completedVisits = completedTasks.where((t) => (t['type'] ?? '').toString() == 'بازدید').toList();
    final completedCalls = completedTasks.where((t) => (t['type'] ?? '').toString() == 'تماس').toList();
    final completedNegotiations = completedTasks.where((t) => (t['type'] ?? '').toString() == 'مذاکره').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: tiffany, borderRadius: BorderRadius.circular(18)), child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('دستیار هوشمند تاج محل', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        SizedBox(height: 8), Text('مدیریت فایل‌های ملکی، مشتریان و پیگیری‌ها'),
        SizedBox(height: 12), Text('طراح و پیاده‌ساز: هاشم اسماعیلی'),
        Text('املاک تاج محل | شعبه پونک، میرزابابایی'),
      ])),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
        Expanded(child: metric('مشتری‌ها', clients.length, Icons.people)),
        Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.event_note)),
      ]),
      const SizedBox(height: 14),
      Card(child: Padding(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('گزارش عملکرد روزانه', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text('امروز: $today | برای دیدن جزئیات روی هر مورد بزن.', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _reportMetric('فایل ثبت‌شده', todaysFiles.length, () => _showDailyReportDetails('فایل‌های ثبت‌شده امروز', 'فایل', todaysFiles)),
          _reportMetric('مشتری ثبت‌شده', todaysClients.length, () => _showDailyReportDetails('مشتری‌های ثبت‌شده امروز', 'مشتری', todaysClients)),
          _reportMetric('کارهای برنامه‌ریزی‌شده', todaysTasks.length, () => _showDailyReportDetails('کارهایی که برای امروز برنامه‌ریزی شده', 'پیگیری', todaysTasks)),
          _reportMetric('کارهای انجام‌شده', completedTasks.length, () => _showDailyReportDetails('کارهایی که امروز انجام دادی', 'پیگیری', completedTasks)),
          _reportMetric('باقی‌مانده و عقب‌افتاده', dueOrOverdueTasks.length, () => _showDailyReportDetails('کارهای باقی‌مانده و عقب‌افتاده', 'پیگیری', dueOrOverdueTasks)),
          _reportMetric('کارشناسی انجام‌شده', completedInspections.length, () => _showDailyReportDetails('کارشناسی‌های انجام‌شده امروز', 'پیگیری', completedInspections)),
          _reportMetric('بازدید انجام‌شده', completedVisits.length, () => _showDailyReportDetails('بازدیدهای انجام‌شده امروز', 'پیگیری', completedVisits)),
          _reportMetric('تماس انجام‌شده', completedCalls.length, () => _showDailyReportDetails('تماس‌های انجام‌شده امروز', 'پیگیری', completedCalls)),
          _reportMetric('مذاکره انجام‌شده', completedNegotiations.length, () => _showDailyReportDetails('مذاکره‌های انجام‌شده امروز', 'پیگیری', completedNegotiations)),
        ]),
      ]))),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton.icon(
          onPressed: showDailyLogs,
          icon: const Icon(Icons.menu_book_outlined),
          label: Text('دفترچه بایگانی فعالیت‌های روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
        ),
      ),
      const SizedBox(height: 18),

    ]);
  }

  Widget ownersPage() {
    final grouped = <String, Map<String, dynamic>>{};
    for (final savedOwner in owners) {
      final name = (savedOwner['name'] ?? '').toString().trim();
      final phone = (savedOwner['phone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
    }
    for (final file in files) {
      final name = (file['owner'] ?? '').toString().trim();
      final phone = (file['ownerPhone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      final owner = grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
      (owner['files'] as List<Map<String, dynamic>>).add(file);
    }
    final entries = grouped.values.toList()
      ..sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));
    if (entries.isEmpty) return const Center(child: Padding(
      padding: EdgeInsets.all(24),
      child: Text('هنوز مالکی ثبت نشده است. هنگام ثبت فایل، نام و شماره مالک را وارد کن تا در این دفتر نمایش داده شود.'),
    ));
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final owner = entries[index];
        final ownerFiles = List<Map<String, dynamic>>.from(owner['files'] as List);
        return Card(
          margin: const EdgeInsets.only(bottom: 9),
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text((owner['name'] ?? 'مالک').toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: Text('تماس: ${owner['phone'] ?? '-'} | تعداد فایل: ${ownerFiles.length}'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if ((owner['phone'] ?? '').toString().trim().isNotEmpty)
                IconButton(tooltip: 'تماس مستقیم با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(owner['phone'].toString())),
              IconButton(
              tooltip: 'ثبت پیگیری برای مالک',
              icon: const Icon(Icons.add_alert, color: brand),
              onPressed: () => edit('پیگیری', old: {
                'subject': 'پیگیری مالک: ${owner['name']}',
                'type': 'تماس',
                'person': 'مالک',
                'personName': owner['name'],
                'phone': owner['phone'],
              }),
            ),
            ]),
          ),
        );
      },
    );
  }

  Widget settingsPage() => ListView(padding: const EdgeInsets.all(16), children: [
    Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Row(children: [Icon(Icons.backup, color: brand), SizedBox(width: 8), Text('نسخه پشتیبان و بازیابی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16))]),
      const SizedBox(height: 8),
      const Text('پس از ذخیره تغییرات، یک نسخه روزانه داخل حافظه خصوصی همین گوشی به‌روزرسانی می‌شود. برای نگهداری در Google Drive، فایل خروجی را ذخیره کن و محل Drive را در پنجره انتخاب فایل برگزین.'),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton.icon(onPressed: exportBackup, icon: const Icon(Icons.save_alt), label: const Text('ساخت و ذخیره پشتیبان')),
        OutlinedButton.icon(onPressed: importBackup, icon: const Icon(Icons.restore), label: const Text('بازیابی نسخه پشتیبان')),
      ]),
    ]))),
    const SizedBox(height: 10),
    Card(child: ValueListenableBuilder<bool>(
      valueListenable: darkMode,
      builder: (_, isDark, __) => SwitchListTile(
        secondary: Icon(isDark ? Icons.dark_mode : Icons.light_mode, color: brand),
        title: const Text('حالت تاریک و روشن'),
        subtitle: Text(isDark ? 'حالت تاریک فعال است' : 'حالت روشن فعال است'),
        value: isDark,
        onChanged: (_) => toggleTheme(),
      ),
    )),
    const SizedBox(height: 10),
    const Card(child: ListTile(
      leading: Icon(Icons.info_outline, color: brand),
      title: Text('دستیار هوشمند تاج محل'),
      subtitle: Text('نسخه خصوصی اندروید | طراح و پیاده‌ساز: هاشم اسماعیلی'),
    )),
  ]);

  Widget _reportMetric(String title, int value, VoidCallback onTap) => Material(
    color: brand.withOpacity(.10),
    borderRadius: BorderRadius.circular(10),
    child: InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$title: $value', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          const SizedBox(width: 5),
          const Icon(Icons.open_in_new, size: 13),
        ]),
      ),
    ),
  );

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty && kind != 'فایل' && kind != 'پیگیری') return Center(child: Text('هنوز موردی ثبت نشده است.'));
    var ordered = List<Map<String, dynamic>>.from(list);
    if (kind == 'فایل') {
      ordered = ordered.where((r) => (r['archived'] == true) == showArchivedFiles).toList();
      final q = fileSearch.trim().toLowerCase();
      ordered = ordered.where((r) {
        final hay = r.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
        if (q.isNotEmpty && !hay.contains(q)) return false;
        if (fileNeighborhood != 'همه محله‌ها') {
          final fullAddress = mergeFileAddress(r['address'], r['addressDetails']);
          final normalizedAddress = _normalizeAreaName(fullAddress);
          final normalizedFilter = _normalizeAreaName(fileNeighborhood);
          final aliases = <String, List<String>>{
            'شهرک هما': ['شهرک هما', 'هما'],
            'چهار دیواری': ['چهار دیواری', 'چهاردیواری'],
            'جنت‌آباد مرکزی': ['جنت‌آباد مرکزی', 'جنتاباد مرکزی'],
            'جنت‌آباد جنوبی': ['جنت‌آباد جنوبی', 'جنتاباد جنوبی'],
            'جنت‌آباد شمالی': ['جنت‌آباد شمالی', 'جنتاباد شمالی'],
            'سازمان برنامه شمالی': ['سازمان برنامه شمالی'],
          };
          final candidates = aliases[fileNeighborhood] ?? [fileNeighborhood];
          if (!candidates.any((name) => normalizedAddress.contains(_normalizeAreaName(name)))) return false;
        }
        if (fileBedrooms != 'همه خواب‌ها' && (r['bedrooms'] ?? '').toString() != fileBedrooms) return false;
        final area = _areaValue(r['area']);
        final price = money(r['price']);
        if (fileMinArea.isNotEmpty && area < _areaValue(fileMinArea)) return false;
        if (fileMaxArea.isNotEmpty && area > _areaValue(fileMaxArea)) return false;
        if (fileMinPrice.isNotEmpty && price < money(fileMinPrice)) return false;
        if (fileMaxPrice.isNotEmpty && price > money(fileMaxPrice)) return false;
        if (fileFloor.isNotEmpty && (r['floor'] ?? '').toString() != fileFloor) return false;
        if (fileYear.isNotEmpty && (r['buildingAge'] ?? '').toString() != fileYear) return false;
        if (fileParking != 'همه' && (r['parking'] ?? '').toString() != fileParking) return false;
        if (fileElevator != 'همه' && (r['elevator'] ?? '').toString() != fileElevator) return false;
        if (fileStorage != 'همه' && (r['storage'] ?? '').toString() != fileStorage) return false;
        if (fileBalcony != 'همه' && (r['balcony'] ?? '').toString() != fileBalcony) return false;
        if (fileDateFilter != 'همه تاریخ‌ها') {
          final created = DateTime.tryParse(r['createdAt']?.toString() ?? '');
          if (created == null) return false;
          final days = tz.TZDateTime.now(tz.local).difference(tz.TZDateTime.from(created, tz.local)).inDays;
          if (fileDateFilter == 'امروز' && _tehranDayKey(created) != _tehranDayKey(DateTime.now())) return false;
          if (fileDateFilter == '۳ روز اخیر' && (days < 0 || days > 2)) return false;
          if (fileDateFilter == 'یک هفته اخیر' && (days < 0 || days > 6)) return false;
        }
        return true;
      }).toList();
      if (fileSort == 'ارزان‌ترین') ordered.sort((a,b) => money(a['price']).compareTo(money(b['price'])));
      else if (fileSort == 'گران‌ترین') ordered.sort((a,b) => money(b['price']).compareTo(money(a['price'])));
      else if (fileSort == 'بیشترین متراژ') ordered.sort((a,b) => _areaValue(b['area']).compareTo(_areaValue(a['area'])));
      else ordered.sort((a,b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    } else if (kind == 'پیگیری') {
      ordered = ordered.where((task) => (task['completed'] == true) == showTaskHistory).toList();
      ordered.sort((a,b) => ('${a['date'] ?? ''} ${a['time'] ?? ''}').compareTo('${b['date'] ?? ''} ${b['time'] ?? ''}'));
    }
    final hasFileHeader = kind == 'فایل';
    final hasTaskHeader = kind == 'پیگیری';
    final headerCount = hasFileHeader || hasTaskHeader ? 1 : 0;
    return ListView.builder(padding: const EdgeInsets.fromLTRB(10, 10, 10, 90), itemCount: ordered.length + headerCount + (headerCount == 1 && ordered.isEmpty ? 1 : 0), itemBuilder: (context, i) {
      if (hasFileHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('فایل‌های فعال'), icon: Icon(Icons.apartment)),
              ButtonSegment<bool>(value: true, label: Text('بایگانی'), icon: Icon(Icons.archive_outlined)),
            ],
            selected: <bool>{showArchivedFiles},
            onSelectionChanged: (value) => setState(() => showArchivedFiles = value.first),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: TextField(controller: fileSearchController, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'جست‌وجوی مالک، شماره، محله یا مشخصات'), onChanged: (v) { setState(() => fileSearch = v); _saveFileFilters(); })),
            const SizedBox(width: 8),
            IconButton.filledTonal(tooltip: 'فیلترهای فایل', onPressed: _showFileFilters, icon: const Icon(Icons.filter_list)),
          ]),
        ]),
      );
      if (hasTaskHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('پیگیری‌های پیش‌رو'), icon: Icon(Icons.pending_actions)),
              ButtonSegment<bool>(value: true, label: Text('سوابق انجام‌شده'), icon: Icon(Icons.check_circle_outline)),
            ],
            selected: <bool>{showTaskHistory},
            onSelectionChanged: (value) => setState(() => showTaskHistory = value.first),
          ),
          const SizedBox(height: 8),
          Align(alignment: Alignment.centerRight, child: OutlinedButton.icon(
            onPressed: showDailyLogs,
            icon: const Icon(Icons.menu_book_outlined),
            label: Text('دفتر گزارش روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
          )),
        ]),
      );
      final recordIndex = i - headerCount;
      if (headerCount == 1 && ordered.isEmpty) return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(hasFileHeader
          ? (showArchivedFiles ? 'فایل بایگانی‌شده‌ای پیدا نشد.' : 'فایلی با این فیلترها پیدا نشد.')
          : showTaskHistory ? 'هنوز پیگیری انجام‌شده‌ای در سوابق نیست.' : 'پیگیری پیش‌رو ثبت نشده است.')),
      );
      final r = ordered[recordIndex];
      final originalIndex = list.indexOf(r);
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? ((r['name'] ?? '').toString().trim().isEmpty ? 'مشتری جدید' : r['name'].toString()) : (r['subject'] ?? 'پیگیری').toString();
      final String details = kind == 'فایل'
        ? fileCardAmenities(r)
        : kind == 'مشتری'
          ? [(r['isDraft'] == true ? 'پیش‌نویس خودکار از مخاطبین گوشی' : 'درجه: ${r['grade'] ?? 'خاکستری'}'), if ((r['budget'] ?? '').toString().trim().isNotEmpty) 'بودجه: ${r['budget']}' , 'تماس: ${r['phone'] ?? '-'}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}'].join('\n')
          : ['نوع: ${r['type'] ?? '-'} | ${r['person'] ?? ''} ${r['personName'] ?? ''}', '${r['date'] ?? ''} ${r['time'] ?? ''}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}', '${r['description'] ?? '-'}'].join('\n');
      final clientGrade = (r['grade'] ?? 'خاکستری').toString();
      final address = mergeFileAddress(r['address'], r['addressDetails']);
      final neighborhoodLabel = fileNeighborhoodLabel(address);
      final cardTint = kind == 'مشتری'
        ? (clientGrade == 'طلایی' ? const Color(0xFFFFF0C2) : clientGrade == 'قرمز' ? const Color(0xFFFBE0E0) : clientGrade == 'زرد' ? const Color(0xFFFFF8D8) : const Color(0xFFE9ECEF))
        : kind == 'فایل'
            ? fileCardColor(address)
            : null;
      // Keep category colors fixed in light/dark mode and choose readable ink by contrast.
      // Purple and green use white text; gold and pale customer grades use deep charcoal.
      final cardTextColor = cardTint == null
          ? Theme.of(context).colorScheme.onSurface
          : (cardTint.computeLuminance() < 0.40
              ? Colors.white
              : const Color(0xFF241D12));
      return Card(
        color: cardTint,
        margin: const EdgeInsets.only(bottom: 6),
        child: InkWell(onTap: () => openRecordPreview(kind, r, originalIndex), child: Padding(padding: EdgeInsets.all(kind == 'فایل' ? 8 : 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (kind == 'پیگیری') Checkbox(
            value: r['completed'] == true,
            onChanged: (v) async {
              if (v == true) {
                await _completeDueTask(r);
              } else {
                setState(() {
                  r['completed'] = false;
                  r.remove('completedAt');
                });
                await persist();
              }
            },
          ),
          if (kind == 'مشتری')
            CircleAvatar(radius: 34, backgroundColor: r['gender'] == 'خانم' ? const Color(0xFFF6DCE8) : const Color(0xFFD9EAF8), child: Icon(r['gender'] == 'خانم' ? Icons.face_3_rounded : Icons.face_6_rounded, size: 38, color: r['gender'] == 'خانم' ? const Color(0xFFB84F83) : const Color(0xFF3976A8))),
          if (kind == 'فایل') const SizedBox(width: 2),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (kind == 'فایل' && neighborhoodLabel.isNotEmpty)
              Align(alignment: Alignment.centerRight, child: Container(
                margin: const EdgeInsets.only(bottom: 3),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xEFFFFFFF), borderRadius: BorderRadius.circular(30)),
                child: Text(neighborhoodLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFF171717), fontSize: 10.5, fontWeight: FontWeight.w600)),
              )),
            Text(title, style: TextStyle(fontWeight: FontWeight.bold, fontSize: kind == 'فایل' ? 13.5 : 15, color: cardTextColor)),
            SizedBox(height: kind == 'فایل' ? 2 : 5),
            Text(details, style: TextStyle(fontSize: kind == 'فایل' ? 11 : 12.5, height: kind == 'فایل' ? 1.28 : 1.5, color: cardTextColor)),
            if (kind == 'فایل') ...[
              const SizedBox(height: 3),
              Text('قیمت کل: ${r['price'] ?? '-'} تومان',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cardTextColor)),
              if ((r['pricePerMeter'] ?? '').toString().trim().isNotEmpty)
                Text('متری ${r['pricePerMeter']} تومان',
                  style: TextStyle(fontSize: 10.5, color: cardTextColor)),
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = fileClients(r);
                  showMatches('مشتری‌های منطبق با این فایل', matches, false);
                },
                icon: const Icon(Icons.people_outline, size: 17),
                label: Text('${fileClients(r).length} مشتری منطبق - نمایش فهرست'),
              )),
            ],
            if (kind == 'مشتری')
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = clientFiles(r);
                  showMatches('فایل‌های منطبق با ${r['name'] ?? 'مشتری'}', matches, true);
                },
                icon: const Icon(Icons.apartment, size: 17),
                label: Text('${clientFiles(r).length} فایل منطبق - نمایش فهرست'),
              )),

            if (kind != 'فایل' && (r['phone'] ?? '').toString().trim().isNotEmpty)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () => _callPhone(r['phone'].toString()), icon: const Icon(Icons.call, size: 17), label: const Text('تماس مستقیم'))),
            Row(children: [
              const Spacer(),
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'edit') edit(kind, old: r, index: originalIndex);
                  if (v == 'tomorrow') moveTaskToTomorrow(r);
                  if (v == 'restore') restoreArchivedFile(r);
                  if (v == 'delete') remove(kind, originalIndex);
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('ویرایش')),
                  if (kind == 'فایل' && r['archived'] == true)
                    const PopupMenuItem(value: 'restore', child: Text('بازگرداندن به فایل‌های فعال')),
                  if (kind == 'پیگیری' && r['completed'] != true)
                    const PopupMenuItem(value: 'tomorrow', child: Text('انتقال به فردا')),
                  const PopupMenuItem(value: 'delete', child: Text('حذف')),
                ],
              )
            ])
          ]))
        ]))),
      );
    });
  }

  String _toman(int value) {
    final raw = value.toString();
    final buffer = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) buffer.write(',');
      buffer.write(raw[i]);
    }
    return buffer.toString();
  }

  Future<void> createImmediateFollowUp(Map<String, dynamic> customer) async {
    final now = tz.TZDateTime.now(tz.local);
    final jalali = Jalali.fromDateTime(now);
    final dateKey = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
    final timeKey = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final name = (customer['name'] ?? 'مشتری').toString().trim();
    final task = <String, dynamic>{
      'recordId': DateTime.now().microsecondsSinceEpoch.toString(),
      'createdAt': DateTime.now().toIso8601String(),
      'subject': 'پیگیری فوری: $name',
      'type': 'تماس',
      'person': 'مشتری',
      'personName': name,
      'phone': (customer['phone'] ?? '').toString(),
      'date': dateKey,
      'time': '',
      'description': 'پیگیری فوری ثبت شد؛ همین حالا با مشتری تماس بگیر.',
      'completed': false,
    };
    setState(() {
      tasks.insert(0, task);
      tab = 4;
      showTaskHistory = false;
    });
    await persist();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('پیگیری فوری به فهرست کارهای امروز اضافه شد.'),
      ));
    }
  }

  Future<void> openRecordPreview(String kind, Map<String, dynamic> record, int index) async {
    final editRequested = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => RecordPreviewPage(kind: kind, record: record, onCall: _callPhone)),
    );
    if (editRequested == true && mounted) {
      edit(kind, old: record, index: index);
    }
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        leading: Icon(showFile ? Icons.apartment : Icons.person_outline, color: brand),
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب | طبقه ' + (m['floor'] ?? '-').toString()) : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() + ' | تماس: ' + (m['ownerPhone'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (showFile && (m['ownerPhone'] ?? '').toString().trim().isNotEmpty)
            IconButton(tooltip: 'تماس با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(m['ownerPhone'].toString())),
          const Icon(Icons.chevron_left),
        ]),
        onTap: () {
          // Keep the matched-results sheet underneath the preview. Android
          // Back then returns to the same matched list instead of exiting it.
          final source = showFile ? files : clients;
          final idx = source.indexOf(m);
          if (idx >= 0) openRecordPreview(showFile ? 'فایل' : 'مشتری', m, idx);
        },
      )).toList())),
    ]))));
  }
}

const customerPreferredVoiceAreas = <String>[
  'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
  'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
  'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
  'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق','فردوس',
  'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری','سردار جنگل',
  'میرزابابایی','شهرک نفت','شهرک هما','هما','باغ فیض','جنت‌آباد','جنت آباد',
  'پونک','همیلا','گیشا','شهران','اباذر','کمالی','بنفشه',
];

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
  bool listening = false;
  bool speechInitialized = false;
  bool draftFinalized = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';
  final TextEditingController voiceTranscriptController = TextEditingController();
  final Set<String> voiceLockedFields = <String>{};
  final Set<String> voiceTransferredFields = <String>{};
  final Map<String, String> voiceFieldValues = <String, String>{};
  String sourceText = '';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','facade','price','pricePerMeter','source','address','parking','elevator','storage','balcony','renovation','features','owner','ownerPhone']
    : widget.kind == 'مشتری'
      ? ['name','gender','phone','budget','preferredArea','request','grade','notes']
      : ['subject','type','person','personName','phone','date','time','priority','description','result'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحد در هر طبقه','buildingAge':'سن بنا','facade':'نوع نمای ساختمان','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','source':'محل فایل‌یابی / منبع استخراج فایل','deposit':'توضیحات قیمت',
    'address':'محدوده / آدرس کامل','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','renovation':'وضعیت بازسازی','features':'توضیحات تکمیلی',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام و نام خانوادگی مشتری','gender':'جنسیت مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','grade':'درجه مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'type':'نوع پیگیری','personName':'نام مشتری یا مالک','date':'تاریخ پیگیری','time':'ساعت پیگیری','priority':'اولویت پیگیری','description':'شرح پیگیری','result':'نتیجه پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    sourceText = (widget.old?['sourceText'] ?? widget.old?['voiceTranscript'] ?? '').toString();
    if (widget.kind == 'پیگیری' && widget.old == null) c['priority']?.text = 'عادی';
    if (widget.kind == 'فایل') {
      c['area']?.addListener(_recalculatePricePerMeter);
      c['price']?.addListener(_recalculatePricePerMeter);
      _recalculatePricePerMeter();
    }
    if (widget.kind == 'فایل' && widget.old != null) {
      c['address']?.text = mergeFileAddress(widget.old?['address'], widget.old?['addressDetails']);
    }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => offerDraftRestore());
    }
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  void _recalculatePricePerMeter() {
    if (widget.kind != 'فایل') return;
    final areaText = (c['area']?.text ?? '').replaceAll('٫', '.');
    final area = double.tryParse(areaText.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
    final totalPrice = money(c['price']?.text);
    final target = c['pricePerMeter'];
    if (target == null) return;
    final calculated = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    if (target.text != calculated) target.text = calculated;
  }

  Future<void> offerDraftRestore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(draftKey);
    if (raw == null || raw.isEmpty || !mounted) return;
    var hasContent = false;
    try {
      final draft = jsonDecode(raw) as Map<String, dynamic>;
      hasContent = keys.any((key) => (draft[key] ?? '').toString().trim().isNotEmpty) ||
          (draft['voiceTranscript'] ?? '').toString().trim().isNotEmpty ||
          (draft['media'] is List && (draft['media'] as List).isNotEmpty);
    } catch (error) {
      debugPrint('Taj Mahal draft validation failed: $error');
      await prefs.remove(draftKey);
      return;
    }
    if (!hasContent) {
      await prefs.remove(draftKey);
      return;
    }
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('پیش‌نویس قبلی پیدا شد'),
        content: const Text('می‌خواهی اطلاعات ثبت‌نشده قبلی را ادامه بدهی یا فرم کاملاً خالی باز شود؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('فرم خالی')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ادامه پیش‌نویس')),
        ],
      ),
    );
    if (!mounted) return;
    if (resume == true) {
      await restoreDraft();
    } else {
      await prefs.remove(draftKey);
    }
  }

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
      voiceTranscriptController.text = (d['voiceTranscript'] ?? '').toString();
      voiceBase = voiceTranscriptController.text;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    if (draftFinalized) return;
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    if (draftFinalized) return;
    final p = await SharedPreferences.getInstance();
    if (draftFinalized) return;
    final d = <String, dynamic>{
      for (final k in keys) k: c[k]?.text ?? '',
      if (widget.kind != 'مشتری') 'voiceTranscript': voiceTranscriptController.text,
      'media': media,
    };
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    voiceTranscriptController.dispose();
    speech.stop();
    super.dispose();
  }

  // Persist the complete accumulated speech before parsing structured fields.
  // Android may omit a final onResult callback on manual stop or auto shutdown.
  void _persistCompleteVoiceText(String value) {
    final combined = value.trim();
    if (combined.isEmpty) return;
    if (widget.kind == 'مشتری') {
      // Keep the complete customer dictation in Notes only. Structured fields
      // such as budget, preferred area and request are populated separately.
      final field = c['notes'];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    } else {
      if (widget.kind == 'فایل') {
        sourceText = combined;
        final parsed = parseFileListing(combined);
        for (final entry in parsed.entries) {
          final field = c[entry.key];
          if (field != null && field.text.trim().isEmpty) field.text = entry.value;
        }
      }
      voiceTranscriptController.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
      final targetKey = widget.kind == 'فایل' ? 'features' : 'description';
      final field = c[targetKey];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    }
    scheduleDraftSave();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      // Some Android speech services do not emit a finalResult when the user
      // manually stops the microphone. Parse the accumulated transcript here
      // as a final pass so location fields are populated reliably.
      final finalTranscript = [voiceBase, recognized]
          .where((part) => part.trim().isNotEmpty)
          .join(' ')
          .trim();
      if (finalTranscript.isNotEmpty) {
        _persistCompleteVoiceText(finalTranscript);
        parseVoice(finalTranscript, finalChunk: true);
      }
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = widget.kind == 'مشتری'
        ? ((c['notes']?.text.trim().isNotEmpty == true) ? c['notes']!.text.trim() : (c['request']?.text.trim() ?? ''))
        : widget.kind == 'پیگیری'
            ? (c['description']?.text.trim() ?? '')
            : (voiceTranscriptController.text.trim().isNotEmpty
                ? voiceTranscriptController.text.trim()
                : (c['features']?.text.trim() ?? ''));
    recognized = '';
    voiceTransferredFields.clear();
    try {
      if (!speechInitialized) {
        final ok = await speech.initialize(
          onStatus: (status) {
            if (status == 'done' || status == 'notListening') {
              Future.delayed(const Duration(milliseconds: 450), () {
                if (!mounted || !listening) return;
                final finalTranscript = [voiceBase, recognized]
                    .where((part) => part.trim().isNotEmpty)
                    .join(' ')
                    .trim();
                if (finalTranscript.isNotEmpty) {
                  _persistCompleteVoiceText(finalTranscript);
                  parseVoice(finalTranscript, finalChunk: true);
                }
                recognized = '';
                if (mounted) setState(() => listening = false);
              });
            }
          },
          onError: (error) {
            final finalTranscript = [voiceBase, recognized]
                .where((part) => part.trim().isNotEmpty)
                .join(' ')
                .trim();
            if (finalTranscript.isNotEmpty) {
              _persistCompleteVoiceText(finalTranscript);
              parseVoice(finalTranscript, finalChunk: true);
            }
            recognized = '';
            if (mounted) {
              setState(() => listening = false);
              final code = error.errorMsg.toLowerCase();
              final message = code.contains('no_match') || code.contains('no-match')
                  ? 'صدای واضحی تشخیص داده نشد؛ متن‌های قبلی حفظ شدند. کمی نزدیک‌تر و شمرده‌تر صحبت کن.'
                  : 'تشخیص صدا با خطا روبه‌رو شد؛ متن‌های قبلی حفظ شدند. دوباره تلاش کن. ($code)';
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
            }
          },
        );
        if (!ok) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
          return;
        }
        speechInitialized = true;
      }
      final locales = await speech.locales();
      String? persianLocaleId;
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa' || id.startsWith('fa_')) {
          persianLocaleId = locale.localeId;
          break;
        }
      }
      final systemLocale = persianLocaleId == null ? await speech.systemLocale() : null;
      final systemId = systemLocale?.localeId.toLowerCase().replaceAll('-', '_') ?? '';
      final localeId = persianLocaleId ??
          ((systemId == 'fa' || systemId.startsWith('fa_')) ? systemLocale!.localeId : null);
      if (localeId == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('زبان فارسی در سرویس تشخیص گفتار گوشی فعال نیست. زبان فارسی را در تنظیمات تایپ صوتی یا Google Speech Services فعال کن.'),
            duration: Duration(seconds: 5),
          ));
        }
        return;
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          final chunk = result.recognizedWords.trim();
          if (result.finalResult) {
            if (chunk.isNotEmpty) {
              voiceBase = [voiceBase, chunk].where((x) => x.trim().isNotEmpty).join(' ');
              // Parse the entire accumulated session, not only the latest
              // speech-engine final segment. This preserves every area spoken
              // across pauses and separate recognition results.
              parseVoice(voiceBase, finalChunk: true);
            }
            recognized = '';
          } else {
            // Transfer complete field phrases while the user is still speaking.
            // Number-only partial hypotheses (for example "7" before "74 متر")
            // do not match because every numeric field requires its unit/label.
            recognized = result.recognizedWords;
            if (chunk.isNotEmpty) parseVoice(chunk);
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          _persistCompleteVoiceText(combined);
          // Voice-filled fields stay protected from subsequent speech but remain
          // editable manually in their respective text fields.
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

  // A field filled by voice is protected from later voice chunks, but stays
  // editable in its TextField. Manually entered values are never overwritten.
  void _setVoiceField(String key, String value, {bool append = false}) {
    final controller = c[key];
    final clean = value.trim();
    if (controller == null || clean.isEmpty) return;
    final current = controller.text.trim();
    // Only location fields may accumulate multiple spoken areas. All other
    // populated fields remain protected from later voice commands.
    String next;
    if (append && (key == 'address' || key == 'preferredArea')) {
      final currentNormalized = _normalizeAreaName(current);
      final incomingNormalized = _normalizeAreaName(clean);
      if (currentNormalized.contains(incomingNormalized)) return;
      if (current.isNotEmpty && incomingNormalized.contains(currentNormalized)) {
        next = clean;
      } else {
        next = current.isEmpty ? clean : '$current، $clean';
      }
    } else {
      if (current.isNotEmpty) return;
      next = clean;
    }
    if (next == current) return;
    controller.text = next;
    voiceLockedFields.add(key);
    voiceTransferredFields.add(key);
    voiceFieldValues[key] = next;
    scheduleDraftSave();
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
    for (final token in text.replaceAll('و', ' ').split(RegExp(r'\s+'))) {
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

  String _amountFromSpeech(String text) {
    // A plain property number (e.g. "۸۵ متر، دو خواب") is not a price.
    // Require explicit monetary context before converting speech to a price.
    final hasMoneyContext = RegExp(
      r'(?:میلیارد|میلیون|هزار|تومان|قیمت|متری|هر\s*متر)',
    ).hasMatch(text);
    if (!hasMoneyContext) return '';
    final parsed = spokenAmountToman(text);
    if (parsed > 0) return parsed.toString();
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final m = RegExp(r'(?:قیمت|متری|هر متر)\s*([0-9]{5,})').firstMatch(t);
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

  String parseVoice(String s, {bool finalChunk = false}) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null) _setVoiceField(key, m.group(1) ?? '');
    }
    if (widget.kind == 'فایل') {
      // تشخیص خودکار منبع فایل از گفتار؛ عبارت‌های رایج و نام پلتفرم‌ها پوشش داده می‌شوند.
      final sourceRules = <String, List<String>>{
        'دیوار': ['دیوار','از دیوار','توی دیوار','داخل دیوار'],
        'کانال تلگرام': ['کانال تلگرام','تلگرام','از تلگرام','کانال'],
        'بله': ['نرم افزار بله','نرم‌افزار بله','اپلیکیشن بله','برنامه بله','از بله','توی بله'],
        'سایت یا نرم‌افزار بله': ['سایت بله','وب سایت بله','وب‌سایت بله'],
        'سایت کاشانو': ['کاشانو','سایت کاشانو','از کاشانو'],
        'املاک پلاس': ['املاک پلاس','املاک‌پلاس','از املاک پلاس'],
        'همکار': ['همکار','از همکار','فایل همکار'],
        'فایل دفتر': ['فایل دفتر','از فایل دفتر','دفتر فایل'],
      };
      for (final entry in sourceRules.entries) {
        if (entry.value.any((phrase) => text.contains(phrase))) {
          _setVoiceField('source', entry.key);
          break;
        }
      }
      const numberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد|اول|اولین|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم)';
      final numberToken = '([0-9]+|$numberWords(?:\\s+و\\s+$numberWords)?)';
      const numberValues = <String, int>{
        'یک':1,'یه':1,'دو':2,'سه':3,'چهار':4,'پنج':5,'شش':6,'شیش':6,'هفت':7,'هشت':8,'نه':9,
        'ده':10,'یازده':11,'دوازده':12,'سیزده':13,'چهارده':14,'پانزده':15,'شانزده':16,
        'هفده':17,'هجده':18,'هیجده':18,'نوزده':19,'بیست':20,'سی':30,'چهل':40,'پنجاه':50,
        'شصت':60,'هفتاد':70,'هشتاد':80,'نود':90,'صد':100,'دویست':200,'سیصد':300,
        'چهارصد':400,'پانصد':500,'ششصد':600,'هفتصد':700,'هشتصد':800,'نهصد':900,
        'اول':1,'اولین':1,'دوم':2,'سوم':3,'چهارم':4,'پنجم':5,'ششم':6,'هفتم':7,'هشتم':8,'نهم':9,'دهم':10,
      };
      int spokenNumber(String value) {
        final numeric = int.tryParse(value);
        if (numeric != null) return numeric;
        return value.split(RegExp(r'\s+و\s+|\s+')).fold<int>(0, (sum, token) => sum + (numberValues[token] ?? 0));
      }
      void matchNumber(String key, String suffix, {String? prefix}) {
        final pattern = prefix == null ? '$numberToken\\s*$suffix' : '$prefix\\s*$numberToken';
        final found = RegExp(pattern).firstMatch(text);
        if (found != null && c[key] != null) {
          _setVoiceField(key, spokenNumber(found.group(1)! ).toString());
        }
      }
      matchNumber('area', 'متر');
      matchNumber('bedrooms', r'خواب(?:ه)?');
      matchNumber('floor', '', prefix: 'طبقه');
      matchNumber('buildingFloors', r'طبقه(?:\s*ساختمان|\s*کل)?');
      matchNumber('unitCount', 'واحد');
      matchNumber('buildingAge', r'سال(?:ه)?');
      final facade = RegExp(r'(سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر)').firstMatch(s);
      if (facade != null) {
        final value = facade.group(1)!.replaceAll(RegExp(r'\s+'), ' ').trim();
        _setVoiceField('facade', value.contains('مرمر') ? 'مرمر' : value);
      }
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            _setVoiceField('pricePerMeter', _toman(n));
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) _setVoiceField('price', _toman(n * area));
          } else {
            _setVoiceField('price', _toman(n));
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        _setVoiceField('owner', owner.group(1)!.trim());
      }
      if (s.contains('فول امکانات') || s.contains('تمام امکانات')) {
        for (final k in ['parking','elevator','storage','balcony']) { _setVoiceField(k, 'دارد'); }
      }
      for (final entry in {'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
        if (s.contains(entry.value + ' ندارد') || s.contains('بدون ' + entry.value)) { _setVoiceField(entry.key, 'ندارد'); }
        else if (s.contains(entry.value + ' دارد') || s.contains('دارای ' + entry.value)) { _setVoiceField(entry.key, 'دارد'); }
      }
      for (final entry in {'renovation':['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],'direction':['جنوبی','شمالی','شرقی','غربی']}.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty) _setVoiceField(entry.key, found.first);
      }
      {
        // Normalize Persian/Arabic letter variants and spacing before matching locations.
        final addressSpeech = s
            .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
            .replaceAll('ۀ', 'ه').replaceAll('ة', 'ه')
            .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ').trim();
        // Parse addresses on partial and final results; Android speech engines
        // may stop without returning a final recognition callback.
        const places = [
          'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
          'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
          'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
          'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق',
          'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری',
          'سردار جنگل','میرزابابایی','شهرک هما','شهرک نفت','باغ فیض',
          'جنت‌آباد','جنت آباد','همیلا','پونک','گیشا','شهران','اباذر',
          'کمالی','بنفشه'
        ];
        void addAddress(String raw) {
          var value = raw.trim();
          value = value.replaceFirst(RegExp(r'^(?:در|محدوده(?: آدرس| درخواستی| مورد نظر| ملک| فایل)?|محله|آدرس(?: کامل)?|واقع در|لوکیشن(?: ملک| فایل| آدرس)?|موقعیت(?: ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*'), '');
          value = value.replaceFirst(RegExp(r'^ملک\s+'), '');
          value = value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '');
          value = value.replaceFirst(RegExp(r'[،؛,:：\s]+$'), '');
          if (value.isEmpty || value.length < 3) return;
          _setVoiceField('address', value, append: true);
        }
        String cleanAddressTail(String raw) {
          var value = raw.trim();
          final stop = RegExp(
            r'(?:[0-9]+\s*متر|[0-9]+\s*خواب|طبقه\s*[0-9]+|[0-9]+\s*واحد|قیمت|بودجه|میلیارد|میلیون|فول امکانات|تمام امکانات|پارکینگ|آسانسور|انباری|بالکن|سن بنا|بازسازی|مالک|شماره تماس|متراژ|متری|تعداد خواب|قیمت کل|قیمت هر متر)'
          ).firstMatch(value);
          if (stop != null) value = value.substring(0, stop.start);
          return value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '')
              .replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
        }

        // First capture explicitly spoken address/location phrases, including
        // streets, alleys and building details not present in the known-area list.
        final explicitAddresses = RegExp(
          r'(?:آدرس(?: کامل| اصلی| ملک| کاری)?|محدوده(?: آدرس(?: کامل| ملک)?| درخواستی| مورد نظر| ملک| فایل)?|محله|واقع در|لوکیشن(?: اصلی| ملک| فایل| آدرس)?|موقعیت(?: اصلی| ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*([^.!؟\n]+)'
        ).allMatches(addressSpeech);
        for (final match in explicitAddresses) {
          addAddress(cleanAddressTail(match.group(1) ?? ''));
        }

        // Also recognize known neighborhoods even when the speaker does not
        // introduce them with the word "address" or "location".
        final placeHits = <MapEntry<int, String>>[];
        for (final place in places) {
          var from = 0;
          while (from < addressSpeech.length) {
            final at = addressSpeech.indexOf(place, from);
            if (at < 0) break;
            if (!placeHits.any((hit) => hit.key == at)) {
              placeHits.add(MapEntry(at, place));
            }
            from = at + place.length;
          }
        }
        placeHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < placeHits.length; i++) {
          final hit = placeHits[i];
          final end = i + 1 < placeHits.length ? placeHits[i + 1].key : addressSpeech.length;
          final tail = cleanAddressTail(
            addressSpeech.substring((hit.key + hit.value.length).clamp(0, end).toInt(), end)
          );
          addAddress(tail.isEmpty ? hit.value : '${hit.value}، $tail');
        }
      }
    } else if (widget.kind == 'مشتری') {
      final phone = RegExp(r'(09[0-9]{9})').firstMatch(text);
      if (phone != null) _setVoiceField('phone', phone.group(1)!);
      // Prefer the shared money-phrase parser for customer budgets. It extracts
      // the amount even when the transcript continues with words such as
      // «خرید» or «تومان» (e.g. «سی و هشت میلیارد خرید»).
      final parsedBudget = extractCustomerBudgetToman(s) ?? spokenAmountToman(text);
      if (parsedBudget != null && parsedBudget > 0) {
        _setVoiceField('budget', formatCustomerBudgetToman(parsedBudget));
      }
      // Extract minimum requested area into the structured Request field,
      // while preserving the original full dictation in Notes below.
      const areaNumberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final minimumAreaMatch = RegExp(
        r'(?:حداقل(?:\\s*متراژ)?\\s*|از\\s*)?([0-9]+|' + areaNumberWords +
        r'(?:\\s+و\\s+' + areaNumberWords + r')?)\\s*متر\\s*(?:به\\s*بالا|و\\s*بیشتر|به\\s*بیشتر)?'
      ).firstMatch(text);
      if (minimumAreaMatch != null &&
          (RegExp(r'حداقل|به\\s*بالا|بیشتر').hasMatch(text))) {
        final rawArea = minimumAreaMatch.group(1)!.trim();
        final minimumArea = int.tryParse(rawArea) ?? _persianNumberWords(rawArea);
        if (minimumArea > 0) {
          _setVoiceField('request', 'حداقل متراژ: $minimumArea متر به بالا');
        }
      }
      if (s.contains('خانم')) _setVoiceField('gender', 'خانم');
      if (s.contains('آقای') || s.contains('اقای') || s.contains('آقا')) _setVoiceField('gender', 'آقا');
      if (finalChunk) {
        // Keep the full spoken customer location phrase, including multiple areas.
        final explicitArea = RegExp(
          r'(?:محدوده(?: درخواستی| درخواست| مورد نظر)?|لوکیشن(?: مشتری)?|موقعیت(?: مشتری)?)\s*(?:مشتری)?\s*[:：]?\s*([^.!؟\n]+)'
        ).firstMatch(s);
        if (explicitArea != null) {
          var requested = explicitArea.group(1)!.trim();
          final stop = RegExp(r'(?:بودجه|قیمت|تا سقف|خرید|فروش|آپارتمان|خانه|تلفن|شماره تماس|[0-9]+\s*متر|[0-9]+\s*خواب)').firstMatch(requested);
          if (stop != null) requested = requested.substring(0, stop.start).trim();
          requested = requested.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '').replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
          if (requested.isNotEmpty) _setVoiceField('preferredArea', requested, append: true);
        }
        const areas = customerPreferredVoiceAreas;
        final areaHits = <MapEntry<int, String>>[];
        for (final area in areas) {
          var from = 0;
          while (from < s.length) {
            final at = s.indexOf(area, from);
            if (at < 0) break;
            if (!areaHits.any((hit) => hit.key == at)) areaHits.add(MapEntry(at, area));
            from = at + area.length;
          }
        }
        areaHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < areaHits.length; i++) {
          final hit = areaHits[i];
          final end = i + 1 < areaHits.length ? areaHits[i + 1].key : s.length;
          var tail = s.substring((hit.key + hit.value.length).clamp(0, end)).trim();
          final stop = RegExp(r'(?:[0-9]+ *متر|[0-9]+ *خواب|قیمت|بودجه|میلیارد|میلیون|تلفن|شماره تماس|خرید|فروش|آپارتمان|خانه|تا سقف)').firstMatch(tail);
          if (stop != null) tail = tail.substring(0, stop.start).trim();
          tail = tail.replaceFirst(RegExp(r'^[،؛,:： ]+'), '').trim();
          tail = tail.replaceFirst(RegExp(r'[،؛,:： ]+$'), '').trim();
          final fullArea = tail.isEmpty ? hit.value : '${hit.value}، $tail';
          _setVoiceField('preferredArea', fullArea, append: true);
        }
      }
      final spokenGrade = customerGradeFromVoice(s);
      if (spokenGrade != null) _setVoiceField('grade', spokenGrade);
      // Wait for the final transcript so a partial first name cannot lock
      // the field before the surname arrives in the next speech chunk.
      if (finalChunk) {
        final name = extractSpokenFullName(s);
        if (name != null) _setVoiceField('name', name);
      }
    } else if (widget.kind == 'پیگیری') {
      match('phone', r'(09[0-9]{9})');
      if (s.contains('مالک')) _setVoiceField('person', 'مالک');
      else if (s.contains('مشتری')) _setVoiceField('person', 'مشتری');
      if (s.contains('بازدید')) _setVoiceField('type', 'بازدید');
      else if (s.contains('کارشناسی')) _setVoiceField('type', 'کارشناسی');
      else if (s.contains('مذاکره')) _setVoiceField('type', 'مذاکره');
      else if (s.contains('تماس')) _setVoiceField('type', 'تماس');
      else if (s.contains('سایر')) _setVoiceField('type', 'سایر');
      final titledPerson = RegExp(r'(?:آقای|آقا|خانم)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final namedPerson = RegExp(r'(?:برای|با|مالک|مشتری)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final personName = titledPerson ?? namedPerson;
      if (personName != null) _setVoiceField('personName', personName.group(1)!.trim());
      // The description field intentionally retains the complete transcript;
      // this optional phrase fills the separate subject field.
      final explicitSubject = RegExp(r'(?:موضوع|عنوان پیگیری)\s*[:：]?\s*([^،؛.!؟\n]{2,70})').firstMatch(s);
      if (explicitSubject != null) {
        _setVoiceField('subject', explicitSubject.group(1)!.trim());
      }
    }
    return s;
  }

  String _removeTransferredVoiceParts(String source) {
    var remaining = source;
    void remove(RegExp pattern) {
      remaining = remaining.replaceAll(pattern, ' ');
    }

    // Only remove source phrases for fields that were actually populated by
    // voice. Existing/manual values are deliberately left in the transcript.
    if (voiceTransferredFields.contains('phone') || voiceTransferredFields.contains('ownerPhone')) {
      remove(RegExp(r'09[0-9]{9}'));
    }
    if (widget.kind == 'فایل') {
      const n = r'(?:[0-9]+|یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final specs = <String, String>{
        'area': n + r'\s*متر',
        'bedrooms': n + r'\s*خواب(?:ه)?',
        'floor': r'طبقه\s*' + n,
        'buildingFloors': n + r'\s*طبقه(?:\s*ساختمان|\s*کل)?',
        'unitCount': n + r'\s*واحد',
        'buildingAge': n + r'\s*سال(?:ه)?',
      };
      for (final entry in specs.entries) {
        if (voiceTransferredFields.contains(entry.key)) remove(RegExp(entry.value));
      }
      if (voiceTransferredFields.contains('price') || voiceTransferredFields.contains('pricePerMeter')) {
        remove(RegExp(r'(?:قیمت|متری|هر متر)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
        remove(RegExp(r'(?:قیمت|متری|هر متر)\s*(?:یک|یه|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده)\s*(?:میلیارد|میلیون|هزار)'));
      }
      if (voiceTransferredFields.contains('facade')) remove(RegExp(r'سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر'));
      if (voiceTransferredFields.contains('owner')) remove(RegExp(r'(?:مالک|به نام آقای|آقای)\s*[آ-یءئ\u200c ]{2,30}'));
      if (['parking','elevator','storage','balcony'].any(voiceTransferredFields.contains)) {
        remove(RegExp(r'فول امکانات|تمام امکانات|پارکینگ(?:\s*(?:دارد|ندارد))?|آسانسور(?:\s*(?:دارد|ندارد))?|انباری(?:\s*(?:دارد|ندارد))?|بالکن(?:\s*(?:دارد|ندارد))?|بدون\s*(?:پارکینگ|آسانسور|انباری|بالکن)|دارای\s*(?:پارکینگ|آسانسور|انباری|بالکن)'));
      }
      if (voiceTransferredFields.contains('renovation')) remove(RegExp(r'بازسازی کامل|فول بازسازی|بازسازی شده|بازسازی'));
      if (voiceTransferredFields.contains('direction')) remove(RegExp(r'جنوبی|شمالی|شرقی|غربی'));
      if (voiceTransferredFields.contains('features')) {
        for (final phrase in _voiceHighlights(source).split('،').map((x) => x.trim()).where((x) => x.isNotEmpty)) {
          remove(RegExp(RegExp.escape(phrase)));
        }
      }
      if (voiceTransferredFields.contains('address')) {
        remove(RegExp(r'(?:آدرس|واقع در|محدوده(?: درخواستی| مورد نظر| ملک| فایل)?|محله)\s*[:：]?\s*[^،؛.!؟\n]{3,65}'));
        remove(RegExp(r'پونک|جنت‌آباد|جنت آباد|سردار جنگل|همیلا|شهرک نفت|شهرک هما|میرزابابایی|گیشا|اشرفی اصفهانی|بلوار فردوس|بنفشه|کمالی'));
      }
    } else if (widget.kind == 'مشتری') {
      if (voiceTransferredFields.contains('budget')) remove(RegExp(r'(?:بودجه|قیمت|تا سقف)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
      if (voiceTransferredFields.contains('name')) remove(RegExp(r'(?:خانم|آقای|اقای|آقا|مشتری|اسمش|نامش)\s*[آ-یءئ\u200c]{2,20}(?:\s+(?!بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه)[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('gender')) remove(RegExp(r'خانم|آقای|اقای|آقا'));
      if (voiceTransferredFields.contains('preferredArea')) remove(RegExp(r'پونک|همیلا|جنت‌آباد|جنت آباد|سردار جنگل|شهرک نفت|شهرک هما|گیشا|کمالی|بنفشه|میرزابابایی|اشرفی اصفهانی|بلوار فردوس|شهران'));
      if (voiceTransferredFields.contains('grade')) remove(RegExp(r'طلایی|نزدیک معامله|قرمز|مشتری داغ|داغ|زرد|مشتری گرم|گرم|خاکستری|مشتری سرد|سرد'));
    } else {
      if (voiceTransferredFields.contains('personName')) remove(RegExp(r'(?:آقای|آقا|خانم|برای|با|مالک|مشتری)\s*[آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('person')) remove(RegExp(r'مالک|مشتری'));
      if (voiceTransferredFields.contains('type')) remove(RegExp(r'بازدید|کارشناسی|مذاکره|تماس|سایر'));
    }
    return remaining
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*[،؛]\s*([،؛]\s*)+'), '، ')
        .replaceAll(RegExp(r'^[\s،؛.!؟]+|[\s،؛.!؟]+$'), '')
        .trim();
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

  Future<void> chooseTaskDate() async {
    final today = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    final limit = today.addDays(366);
    Jalali visibleMonth = today.copy(day: 1);
    final existing = (c['date']?.text ?? '').split('-');
    if (existing.length == 3) {
      final y = int.tryParse(existing[0]) ?? 0;
      final m = int.tryParse(existing[1]) ?? 0;
      final d = int.tryParse(existing[2]) ?? 0;
      try {
        if (y >= 1300 && y < 1700) visibleMonth = Jalali(y, m, 1);
        else if (y >= 1900) visibleMonth = Jalali.fromDateTime(DateTime(y, m, d)).copy(day: 1);
      } catch (_) {}
    }
    final picked = await showDialog<Jalali>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final first = Jalali(visibleMonth.year, visibleMonth.month, 1);
          final offset = first.weekDay - 1;
          final days = first.monthLength;
          return AlertDialog(
            title: Row(children: [
              IconButton(onPressed: visibleMonth.year == today.year && visibleMonth.month == today.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(-1); }), icon: const Icon(Icons.chevron_right)),
              Expanded(child: Text('${visibleMonth.formatter.mN} ${visibleMonth.year}', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold))),
              IconButton(onPressed: visibleMonth.year == limit.year && visibleMonth.month == limit.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(1); }), icon: const Icon(Icons.chevron_left)),
            ]),
            content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Row(children: [
                Expanded(child: Center(child: Text('ش'))), Expanded(child: Center(child: Text('ی'))),
                Expanded(child: Center(child: Text('د'))), Expanded(child: Center(child: Text('س'))),
                Expanded(child: Center(child: Text('چ'))), Expanded(child: Center(child: Text('پ'))),
                Expanded(child: Center(child: Text('ج'))),
              ]),
              const SizedBox(height: 8),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 7, mainAxisSpacing: 4, crossAxisSpacing: 4),
                itemCount: offset + days,
                itemBuilder: (_, index) {
                  if (index < offset) return const SizedBox.shrink();
                  final day = index - offset + 1;
                  final date = Jalali(visibleMonth.year, visibleMonth.month, day);
                  final disabled = date < today || date > limit;
                  return FilledButton.tonal(
                    onPressed: disabled ? null : () => Navigator.pop(dialogContext, date),
                    style: FilledButton.styleFrom(padding: EdgeInsets.zero, minimumSize: Size.zero),
                    child: Text(day.toString()),
                  );
                },
              ),
            ])),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف'))],
          );
        },
      ),
    );
    if (picked != null) {
      c['date']?.text = '${picked.year.toString().padLeft(4,'0')}-${picked.month.toString().padLeft(2,'0')}-${picked.day.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> chooseTaskTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (picked != null) {
      c['time']?.text = '${picked.hour.toString().padLeft(2,'0')}:${picked.minute.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> pasteAndParseFileText() async {
    final controller = TextEditingController();
    final pasted = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('متن کامل فایل را وارد کن'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(controller: controller, autofocus: true, minLines: 8, maxLines: 14,
            decoration: const InputDecoration(hintText: 'متن آگهی را اینجا Paste کن؛ متن اصلی بدون تغییر حفظ می‌شود.', alignLabelWithHint: true)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('استخراج اطلاعات')),
        ],
      ),
    );
    if (pasted == null || pasted.trim().isEmpty || !mounted) return;
    sourceText = pasted;
    voiceTranscriptController.text = pasted;
    final parsed = parseFileListing(pasted);
    for (final entry in parsed.entries) {
      final field = c[entry.key];
      if (field != null && field.text.trim().isEmpty) field.text = entry.value;
    }
    c['features']?.text = pasted;
    _recalculatePricePerMeter();
    scheduleDraftSave();
    if (mounted) setState(() {});
  }

  Future<void> save() async {
    draftFinalized = true;
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
      data['sourceText'] = sourceText.isNotEmpty ? sourceText : voiceTranscriptController.text;
      data['features'] = sourceText.isNotEmpty ? sourceText : (data['features'] ?? '');
      data['address'] = mergeFileAddress(data['address'], widget.old?['addressDetails']);
      data.remove('addressDetails');
    }
    if (widget.kind == 'فایل') {
      final area = double.tryParse((data['area'] ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
      final totalPrice = money(data['price']);
      if (totalPrice > 0) data['price'] = _toman(totalPrice);
      data['pricePerMeter'] = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    } else {
      final n = money(data['pricePerMeter']);
      if (n > 0) data['pricePerMeter'] = _toman(n);
    }
    if (widget.kind == 'مشتری' && (data['grade'] ?? '').toString().isEmpty) data['grade'] = 'خاکستری';
    data.remove('heating');
    data.remove('cooling');
    data['media'] = media;
    data['_recordKind'] = widget.kind;
    final now = DateTime.now();
    data['recordId'] = (widget.old?['recordId'] ?? now.microsecondsSinceEpoch.toString()).toString();
    data['createdAt'] = widget.old?['createdAt'] ?? now.toIso8601String();
    data['updatedAt'] = now.toIso8601String();
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
    }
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
      if (widget.kind == 'فایل') ...[
        OutlinedButton.icon(onPressed: pasteAndParseFileText, icon: const Icon(Icons.content_paste_search), label: const Text('چسباندن متن کامل فایل و استخراج خودکار')),
        if (sourceText.isNotEmpty) Text('متن اصلی فایل حفظ شده و قفل است.', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 12)),
        AnimatedBuilder(
          animation: c['address']!,
          builder: (context, _) {
            final address = c['address']!.text.trim();
            if (address.isEmpty) return const SizedBox.shrink();
            final normalized = address
                .replaceAll('ي', 'ی')
                .replaceAll('ك', 'ک')
                .replaceAll('آ', 'ا')
                .replaceAll(RegExp(r'[\s‌ـ]+'), '');
            final fixedColor = fileCardColor(address);
            final ribbonColor = fixedColor ?? Theme.of(context).colorScheme.surfaceContainerHighest;
            final textColor = fixedColor == null
                ? Theme.of(context).colorScheme.onSurface
                : fixedColor.computeLuminance() < 0.40
                    ? Colors.white
                    : const Color(0xFF241D12);
            return Container(
              height: 62,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Theme.of(context).dividerColor.withOpacity(.45)),
              ),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned(
                    top: 8,
                    right: 12,
                    child: Transform.rotate(
                      angle: -0.075,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 280),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                        decoration: BoxDecoration(
                          color: ribbonColor,
                          borderRadius: const BorderRadius.only(
                            topRight: Radius.circular(12),
                            bottomLeft: Radius.circular(12),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(.16),
                              blurRadius: 5,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Text(
                          address,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(
                            color: textColor,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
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
      if (widget.kind != 'مشتری' && recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),

      const SizedBox(height: 8),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: widget.kind == 'فایل' && k == 'source'
          ? DropdownButtonFormField<String>(
              value: ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('منبع پیدا کردن این فایل را انتخاب کن'),
              items: const ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'type'
          ? DropdownButtonFormField<String>(
              value: ['کارشناسی','بازدید','تماس','مذاکره','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('نوع کار پیگیری را انتخاب کن'),
              items: const ['کارشناسی','بازدید','تماس','مذاکره','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'person'
          ? DropdownButtonFormField<String>(value: ['مشتری','مالک'].contains(c[k]?.text) ? c[k]!.text : 'مشتری', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'مشتری', child: Text('پیگیری مشتری')), DropdownMenuItem(value: 'مالک', child: Text('پیگیری مالک'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); } })
          : widget.kind == 'پیگیری' && k == 'priority'
          ? DropdownButtonFormField<String>(value: ['فوری','بالا','عادی'].contains(c[k]?.text) ? c[k]!.text : 'عادی', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'فوری', child: Text('فوری')), DropdownMenuItem(value: 'بالا', child: Text('بالا')), DropdownMenuItem(value: 'عادی', child: Text('عادی'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } })
          : widget.kind == 'مشتری' && k == 'gender'
          ? DropdownButtonFormField<String>(value: ['خانم','آقا'].contains(c[k]?.text) ? c[k]!.text : null, decoration: InputDecoration(labelText: labels[k]), hint: const Text('تشخیص خودکار با ویس یا انتخاب دستی'), items: const [DropdownMenuItem(value: 'خانم', child: Text('خانم')), DropdownMenuItem(value: 'آقا', child: Text('آقا'))], onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); })
          : widget.kind == 'مشتری' && k == 'grade'
          ? DropdownButtonFormField<String>(
              value: ['طلایی','قرمز','زرد','خاکستری'].contains(c[k]?.text) ? c[k]!.text : 'خاکستری',
              decoration: InputDecoration(labelText: labels[k]),
              items: const [
                DropdownMenuItem(value: 'طلایی', child: Text('طلایی - نزدیک به معامله')),
                DropdownMenuItem(value: 'قرمز', child: Text('قرمز - مشتری داغ')),
                DropdownMenuItem(value: 'زرد', child: Text('زرد - مشتری گرم')),
                DropdownMenuItem(value: 'خاکستری', child: Text('خاکستری - مشتری سرد')),
              ],
              onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } },
            )
          : TextField(
          controller: c[k],
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && (k == 'pricePerMeter' || (k == 'features' && sourceText.isNotEmpty))),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea','result'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true, suffixIcon: widget.kind == 'پیگیری' && k == 'date' ? const Icon(Icons.calendar_month) : widget.kind == 'پیگیری' && k == 'time' ? const Icon(Icons.access_time) : null),
          onChanged: (_) { voiceLockedFields.remove(k); voiceFieldValues.remove(k); if (widget.kind == 'فایل' && (k == 'area' || k == 'price')) _recalculatePricePerMeter(); scheduleDraftSave(); },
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
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(tooltip: 'انتخاب به‌عنوان تصویر اصلی', icon: Icon(e.key == 0 ? Icons.star : Icons.star_border, color: e.key == 0 ? Colors.amber : null), onPressed: () { setState(() { final selected = media.removeAt(e.key); media.insert(0, selected); }); scheduleDraftSave(); }),
                IconButton(tooltip: 'حذف رسانه', icon: const Icon(Icons.close), onPressed: () { setState(() => media.removeAt(e.key)); scheduleDraftSave(); }),
              ]),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}


class RecordPreviewPage extends StatelessWidget {
  final String kind;
  final Map<String, dynamic> record;
  final Future<void> Function(String) onCall;
  const RecordPreviewPage({super.key, required this.kind, required this.record, required this.onCall});

  String _createdDate() {
    final parsed = DateTime.tryParse((record['createdAt'] ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    return '$date - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  String _createdDateTimeFromRaw(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd} - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  List<String> _details() {
    if (kind == 'فایل') return [
      'متراژ: ${record['area'] ?? '-'} متر',
      'تعداد خواب: ${record['bedrooms'] ?? '-'}',
      'طبقه واحد: ${record['floor'] ?? '-'}',
      'تعداد طبقات ساختمان: ${record['buildingFloors'] ?? '-'}',
      'تعداد واحد در ساختمان: ${record['unitCount'] ?? '-'}',
      'سن بنا: ${record['buildingAge'] ?? '-'}',
      'نمای ساختمان: ${record['facade'] ?? '-'}',
      'قیمت کل: ${record['price'] ?? '-'}',
      'قیمت هر متر: ${record['pricePerMeter'] ?? '-'}',
      'محل فایل‌یابی / منبع استخراج: ${record['source'] ?? '-'}',
      'آدرس کامل: ${mergeFileAddress(record['address'], record['addressDetails'])}',
      'پارکینگ: ${record['parking'] ?? '-'} | آسانسور: ${record['elevator'] ?? '-'}',
      'انباری: ${record['storage'] ?? '-'} | بالکن: ${record['balcony'] ?? '-'}',
      'امکانات: ${record['features'] ?? '-'}',
      'مالک: ${record['owner'] ?? '-'}',
      'شماره مالک: ${record['ownerPhone'] ?? '-'}',
      'تاریخ ثبت اولیه: ${_createdDateTimeFromRaw(record['createdAt'])}',
      'آخرین بروزرسانی: ${_createdDateTimeFromRaw(record['updatedAt'] ?? record['createdAt'])}',
    ];
    if (kind == 'مشتری') return [
      'نام: ${record['name'] ?? '-'}',
      'جنسیت: ${record['gender'] ?? '-'}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'بودجه: ${record['budget'] ?? '-'}',
      'محدوده درخواستی: ${record['preferredArea'] ?? '-'}',
      'درخواست: ${record['request'] ?? '-'}',
      'درجه مشتری: ${record['grade'] ?? 'خاکستری'}',
      'توضیحات: ${record['notes'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
    ];
    return [
      'عنوان: ${record['subject'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
      'نوع پیگیری: ${record['type'] ?? '-'}',
      'مربوط به: ${record['person'] ?? '-'} ${record['personName'] ?? ''}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'تاریخ: ${record['date'] ?? '-'}',
      'ساعت: ${record['time'] ?? '-'}',
      'وضعیت: ${record['completed'] == true ? 'انجام‌شده' : 'در انتظار'}',
      'شرح: ${record['description'] ?? '-'}',
    ];
  }

  @override
  Widget build(BuildContext context) {
    final media = List<String>.from(record['media'] ?? const []);
    return Scaffold(
      appBar: AppBar(
        title: Text(kind == 'فایل' ? 'پیش‌نمایش فایل ملک' : kind == 'مشتری' ? 'پیش‌نمایش مشتری' : 'پیش‌نمایش پیگیری'),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.edit),
            label: const Text('ویرایش'),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        if (media.isNotEmpty) ...[
          SizedBox(
            height: 270,
            child: PageView.builder(
              itemCount: media.length,
              itemBuilder: (_, index) => _PreviewMedia(path: media[index]),
            ),
          ),
          const SizedBox(height: 8),
          Center(child: Text('رسانه ${media.length} مورد | برای دیدن مورد بعدی ورق بزن')),
          const SizedBox(height: 14),
        ] else if (kind == 'فایل') ...[
          Container(height: 170, decoration: BoxDecoration(color: tiffany.withOpacity(.25), borderRadius: BorderRadius.circular(14)), child: const Icon(Icons.apartment, size: 64, color: brand)),
          const SizedBox(height: 14),
        ],
        Card(child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(kind == 'فایل' ? '${record['area'] ?? '-'} متر | ${record['bedrooms'] ?? '-'} خواب' : kind == 'مشتری' ? (record['name'] ?? 'مشتری').toString() : (record['subject'] ?? 'پیگیری').toString(), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const Divider(height: 22),
            ..._details().map((line) => Padding(padding: const EdgeInsets.only(bottom: 9), child: Text(line, style: const TextStyle(fontSize: 14, height: 1.4)))),
            if (kind == 'فایل' && (record['ownerPhone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['ownerPhone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم با مالک'))),
            if (kind != 'فایل' && (record['phone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['phone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم'))),
          ]),
        )),
      ]),
    );
  }
}

class _FullscreenVideoPage extends StatefulWidget {
  final String path;
  const _FullscreenVideoPage({required this.path});

  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  late final VideoPlayerController controller;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    controller = VideoPlayerController.file(File(widget.path));
    controller.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      controller.play();
    }).catchError((_) {
      if (mounted) setState(() => failed = true);
    });
    controller.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_refresh);
    controller.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  String _time(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final ready = controller.value.isInitialized;
    final duration = ready ? controller.value.duration : Duration.zero;
    final position = ready ? controller.value.position : Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: failed
            ? const Center(child: Text('پخش این ویدئو ممکن نشد.', style: TextStyle(color: Colors.white)))
            : !ready
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      Center(
                        child: AspectRatio(
                          aspectRatio: controller.value.aspectRatio > 0 ? controller.value.aspectRatio : 16 / 9,
                          child: VideoPlayer(controller),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: IconButton.filledTonal(
                          tooltip: 'بستن تمام صفحه',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 8,
                        child: Row(
                          children: [
                            IconButton.filled(
                              onPressed: () => controller.value.isPlaying ? controller.pause() : controller.play(),
                              icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow),
                            ),
                            const SizedBox(width: 8),
                            Text(_time(position), style: const TextStyle(color: Colors.white)),
                            Expanded(
                              child: Slider(
                                value: currentMs,
                                max: maxMs,
                                onChanged: (value) => controller.seekTo(Duration(milliseconds: value.round())),
                              ),
                            ),
                            Text(_time(duration), style: const TextStyle(color: Colors.white)),
                          ],
                        ),
                      ),
                    ],
                  ),
      ),
    );
  }
}

class _PreviewMedia extends StatefulWidget {
  final String path;
  const _PreviewMedia({required this.path});
  @override
  State<_PreviewMedia> createState() => _PreviewMediaState();
}

class _PreviewMediaState extends State<_PreviewMedia> {
  VideoPlayerController? controller;
  bool failed = false;

  bool get _isImage => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(widget.path);
  bool get _isVideo => RegExp(r'\.(mp4|mov|m4v|3gp|mkv)$', caseSensitive: false).hasMatch(widget.path);

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      controller = VideoPlayerController.file(File(widget.path));
      controller!.initialize().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {
        if (mounted) setState(() => failed = true);
      });
    }
  }

  @override
  void dispose() {
    controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isImage) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: InteractiveViewer(
          child: Image.file(
            File(widget.path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image, size: 56)),
          ),
        ),
      );
    }
    if (_isVideo) {
      if (failed) return const Center(child: Text('پخش این ویدئو ممکن نشد.'));
      if (controller == null || !controller!.value.isInitialized) {
        return const Center(child: CircularProgressIndicator());
      }
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          alignment: Alignment.center,
          children: [
            AspectRatio(
              aspectRatio: controller!.value.aspectRatio,
              child: VideoPlayer(controller!),
            ),
            IconButton.filled(
              onPressed: () {
                if (controller!.value.isPlaying) {
                  controller!.pause();
                } else {
                  controller!.play();
                }
                setState(() {});
              },
              iconSize: 42,
              icon: Icon(controller!.value.isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton.filledTonal(
                tooltip: 'نمایش تمام صفحه',
                onPressed: () async {
                  await controller!.pause();
                  if (!mounted) return;
                  await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => _FullscreenVideoPage(path: widget.path),
                  ));
                  if (mounted) setState(() {});
                },
                icon: const Icon(Icons.fullscreen, size: 28),
              ),
            ),
          ],
        ),
      );
    }
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.insert_drive_file, size: 54),
          Text('پیوست صوتی یا فایل دیگر'),
        ],
      ),
    );
  }
}
), '');
  value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  final extracted = extractSpokenFullName(title);
  if (extracted != null && extracted.isNotEmpty) return extracted;
  return value;
}

String? customerGradeFromVoice(String input) {
  final text = input.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  if (!RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)').hasMatch(text)) return null;
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:طلایی|نزدیک\s*معامله)').hasMatch(text)) return 'طلایی';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:قرمز|داغ)').hasMatch(text)) return 'قرمز';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:زرد|گرم)').hasMatch(text)) return 'زرد';
  if (RegExp(r'(?:مشتری|رنگ\s*مشتری|درجه\s*مشتری)\s*(?:به\s*)?(?:خاکستری|سرد)').hasMatch(text)) return 'خاکستری';
  return null;
}

String? phoneContactCategory(String name) {
  final normalized = name
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[\u200c\s]+'), ' ')
      .trim();
  if (normalized.contains('مالک')) return 'مالک';
  if (normalized.contains('خرید')) return 'مشتری';
  return null;
}

const Map<String, int> _spokenPersianNumbers = <String, int>{
  'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5,
  'شش': 6, 'شیش': 6, 'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10,
  'یازده': 11, 'دوازده': 12, 'سیزده': 13, 'چهارده': 14,
  'پانزده': 15, 'شانزده': 16, 'هفده': 17, 'هجده': 18,
  'هیجده': 18, 'نوزده': 19, 'بیست': 20, 'سی': 30, 'چهل': 40,
  'پنجاه': 50, 'شصت': 60, 'هفتاد': 70, 'هشتاد': 80, 'نود': 90,
  'صد': 100, 'دویست': 200, 'سیصد': 300, 'چهارصد': 400,
  'پانصد': 500, 'ششصد': 600, 'هفتصد': 700, 'هشتصد': 800,
  'نهصد': 900,
};

int _spokenNumberValue(String token) {
  final digits = token.replaceAll('ي', 'ی').replaceAll('ك', 'ک');
  final normalizedDigits = digits
      .replaceAll('۰','0').replaceAll('۱','1').replaceAll('۲','2')
      .replaceAll('۳','3').replaceAll('۴','4').replaceAll('۵','5')
      .replaceAll('۶','6').replaceAll('۷','7').replaceAll('۸','8')
      .replaceAll('۹','9').replaceAll('٠','0').replaceAll('١','1')
      .replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7')
      .replaceAll('٨','8').replaceAll('٩','9');
  return int.tryParse(normalizedDigits) ?? _spokenPersianNumbers[digits] ?? 0;
}

/// Converts spoken Persian money into Toman. A remainder after "میلیارد"
/// without an explicit unit is interpreted as millions (e.g. 47 billion + 500
/// means 47.5 billion), matching common real-estate speech.
int spokenAmountToman(String input) {
  final normalized = input
      .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
      .replaceAll('٬', ' ').replaceAll(',', ' ')
      .replaceAll('،', ' ').replaceAll('و', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final tokens = normalized.split(' ').where((x) => x.isNotEmpty).toList();
  var total = 0;
  var current = 0;
  var lastScale = 0;
  var foundScale = false;
  for (final token in tokens) {
    final number = _spokenNumberValue(token);
    if (number > 0) {
      current += number;
      continue;
    }
    if (token == 'میلیارد' || token == 'میلیون' || token == 'هزار') {
      final scale = token == 'میلیارد'
          ? 1000000000
          : token == 'میلیون' ? 1000000 : 1000;
      total += (current == 0 ? 1 : current) * scale;
      current = 0;
      lastScale = scale;
      foundScale = true;
    }
  }
  if (current > 0) {
    total += current * (lastScale == 1000000000 ? 1000000 : 1);
  }
  if (foundScale) return total;
  return _spokenNumberValue(normalized);
}

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';
final ValueNotifier<bool> darkMode = ValueNotifier<bool>(false);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Tehran'));
  await _initializeClientNotifications();
  final prefs = await SharedPreferences.getInstance();
  darkMode.value = prefs.getBool('taj_dark_mode') ?? false;
  runApp(const TajMahalApp());
}

class TajMahalApp extends StatelessWidget {
  const TajMahalApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: darkMode,
    builder: (context, isDark, _) => MaterialApp(
      title: 'تاج محل پونک',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa'),
      supportedLocales: const [Locale('fa'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: brand, brightness: Brightness.light),
        scaffoldBackgroundColor: const Color(0xFFD2E0D7),
        textTheme: ThemeData.light().textTheme.apply(bodyColor: const Color(0xFF18332D), displayColor: const Color(0xFF18332D)),
        primaryTextTheme: ThemeData.light().primaryTextTheme.apply(bodyColor: const Color(0xFF163B36), displayColor: const Color(0xFF163B36)),
        iconTheme: const IconThemeData(color: Color(0xFF24483F)),
        appBarTheme: const AppBarTheme(backgroundColor: tiffany, foregroundColor: Color(0xFF163B36), centerTitle: true),
        cardTheme: CardThemeData(color: Colors.white, surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFFB7C9BE)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: Colors.white, hintStyle: const TextStyle(color: Color(0xFF687B73)), labelStyle: const TextStyle(color: Color(0xFF36564C)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
      ),
      darkTheme: ThemeData(
        useMaterial3: true, brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF75B9A6), brightness: Brightness.dark).copyWith(
          surface: const Color(0xFF293832), onSurface: const Color(0xFFF1F5F2),
          onSurfaceVariant: const Color(0xFFC1D0C8), surfaceContainerHighest: const Color(0xFF43564F),
        ),
        scaffoldBackgroundColor: const Color(0xFF344640),
        textTheme: ThemeData.dark().textTheme.apply(bodyColor: const Color(0xFFF1F5F2), displayColor: const Color(0xFFF1F5F2)),
        primaryTextTheme: ThemeData.dark().primaryTextTheme.apply(bodyColor: Colors.white, displayColor: Colors.white),
        iconTheme: const IconThemeData(color: Color(0xFFD7E8E0)),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF40574E), foregroundColor: Colors.white, centerTitle: true),
        cardTheme: CardThemeData(color: const Color(0xFF43564F), surfaceTintColor: Colors.transparent, elevation: 2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Color(0xFF60776C)))),
        inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: const Color(0xFF293832), hintStyle: const TextStyle(color: Color(0xFFB6C7BE)), labelStyle: const TextStyle(color: Color(0xFFD4E3DC)), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
        dividerColor: const Color(0xFF60776C),
      ),
      home: const MainPage(),
    ),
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

// Customer-first matching: accept files within 5 billion toman below
// or above the customer's budget. Location, area and features are not filters.
const int clientBudgetMatchRangeToman = 3000000000;

String _normalizeAreaName(String value) => value
    .replaceAll('ي', 'ی')
    .replaceAll('ك', 'ک')
    .replaceAll('آ', 'ا')
    .replaceAll(RegExp(r'[\s‌ـ\-]+'), '');

String fileNeighborhoodLabel(dynamic rawAddress) {
  final address = (rawAddress ?? '').toString().trim();
  final normalized = _normalizeAreaName(address);
  const known = <String>[
    'سازمان برنامه شمالی', 'جنت‌آباد شمالی', 'جنت‌آباد جنوبی',
    'جنت‌آباد مرکزی', 'چهار دیواری', 'سردار جنگل', 'شهرک نفت',
    'شهرک هما', 'باغ فیض', 'سازمان برنامه', 'اباذر', 'شهر زیبا',
    'شهران', 'فردوس', 'همیلا', 'پونک', 'میرزابابایی', 'گیشا',
  ];
  for (final name in known) {
    if (normalized.contains(_normalizeAreaName(name))) return name;
  }
  final firstPart = address.split(RegExp(r'[،,؛]')).first.trim();
  return firstPart.isEmpty ? address : firstPart;
}

Color? fileCardColor(String rawAddress) {
  final address = _normalizeAreaName(rawAddress);
  if (address.contains('نفت') || address.contains('چهاردیواری')) {
    return const Color(0xFFE67E22);
  }
  if (['شهرکهما', 'همیلا', 'پونک'].any(address.contains)) {
    return const Color(0xFFE5BD55);
  }
  if (address.contains('جنتاباد') &&
      ['شمالی', 'جنوبی', 'مرکزی'].any(address.contains)) {
    return const Color(0xFF287A50);
  }
  return null;
}

String fileCardAmenities(Map<String, dynamic> record) {
  const labels = <String, String>{
    'parking': 'پارکینگ',
    'elevator': 'آسانسور',
    'storage': 'انباری',
    'balcony': 'بالکن',
  };
  final available = labels.entries
      .where((entry) => (record[entry.key] ?? '').toString().trim() == 'دارد')
      .map((entry) => entry.value)
      .toList();
  return available.isEmpty ? 'امکانات ثبت نشده' : available.join(' | ');
}

String mergeFileAddress(dynamic address, dynamic legacyDetails) {
  final main = (address ?? '').toString().trim();
  final details = (legacyDetails ?? '').toString().trim();
  if (details.isEmpty) return main;
  if (main.isEmpty) return details;
  if (_normalizeAreaName(main).contains(_normalizeAreaName(details))) return main;
  return '$main، $details';
}

int clientBudgetDifference(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return 0x7fffffffffffffff;
  return (totalPrice - budget).abs();
}

bool matchesClientBudgetRecords(Map<String, dynamic> client, Map<String, dynamic> file) {
  final budget = money(client['budget']);
  final totalPrice = money(file['price']);
  if (budget <= 0 || totalPrice <= 0) return false;
  return (totalPrice - budget).abs() <= clientBudgetMatchRangeToman;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  static const MethodChannel _contactChannel = MethodChannel('taj_mahal/contacts');
  static const EventChannel _contactEvents = EventChannel('taj_mahal/contacts/events');
  StreamSubscription<dynamic>? _contactSubscription;
  bool _contactWatcherStarted = false;
  bool _dailyBackupInProgress = false;
  bool _matchingCacheReady = false;
  final Map<String, List<String>> _matchingFileIdsByClient = <String, List<String>>{};
  final Map<String, List<String>> _matchingClientIdsByFile = <String, List<String>>{};
  final Map<String, Map<String, dynamic>> _matchingFilesById = <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _matchingClientsById = <String, Map<String, dynamic>>{};

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Do not re-query the entire Android address book on every app resume.
      // Contact import runs once after the initial data load.
      _archiveExpiredFiles();
    }
  }

  Future<void> _startContactWatcher() async {
    if (_contactWatcherStarted) return;
    _contactWatcherStarted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      // This timestamp is set once on first activation. Android queries only
      // contacts changed after it; it never imports the existing address book.
      var activation = prefs.getInt('taj_contacts_activation_ms');
      if (activation == null) {
        activation = DateTime.now().millisecondsSinceEpoch;
        await prefs.setInt('taj_contacts_activation_ms', activation);
      }
      _contactSubscription ??= _contactEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is List) _importContactRows(event);
        },
        onError: (Object error) => debugPrint('Contact watcher error: $error'),
      );
      final rows = await _contactChannel.invokeListMethod<dynamic>(
        'startWatchingContacts',
        <String, dynamic>{'since': activation},
      ) ?? <dynamic>[];
      await _importContactRows(rows);
    } catch (e) {
      debugPrint('Contact watcher start failed: $e');
      _contactWatcherStarted = false;
    }
  }

  Future<void> _importContactRows(List<dynamic> rows) async {
    if (rows.isEmpty || !mounted) return;
    var changed = false;
    final knownPhones = <String>{};
    for (final record in <Map<String, dynamic>>[...clients, ...owners]) {
      final value = (record['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '');
      if (value.length >= 7) knownPhones.add(value);
    }
    for (final rawContact in rows) {
      if (rawContact is! Map) continue;
      final phone = (rawContact['phone'] ?? '').toString().trim();
      final normalized = phone.replaceAll(RegExp(r'[^0-9+]'), '');
      if (normalized.length < 7 || !knownPhones.add(normalized)) continue;
      final name = (rawContact['name'] ?? '').toString().trim();
      final category = phoneContactCategory(name);
      if (category == null) continue; // Ignore rental and unrelated contacts.
      final now = DateTime.now().toIso8601String();
      final contactRecord = <String, dynamic>{
        'name': name,
        'phone': phone,
        'sourceContactId': (rawContact['contactId'] ?? '').toString(),
        'recordId': 'contact_$normalized',
        'createdAt': now,
        'updatedAt': now,
        'media': <String>[],
      };
      _logDailyActivity('مخاطب جدید از گوشی وارد شد', '$name | تماس: $phone | دسته: $category', category: 'مخاطبین');
      if (category == 'مالک') {
        owners.insert(0, contactRecord);
      } else {
        contactRecord['grade'] = 'خاکستری';
        contactRecord['isDraft'] = true;
        contactRecord['draftSource'] = 'phone_contact';
        clients.insert(0, contactRecord);
        await _scheduleClientReminder(contactRecord);
      }
      changed = true;
    }
    if (changed) {
      await persist();
      if (mounted) setState(() {});
    }
  }

  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> owners = [];
  List<Map<String, dynamic>> dailyLogs = [];
  List<Map<String, dynamic>> tasks = [];
  String fileSearch = '';
  String fileNeighborhood = 'همه محله‌ها';
  String fileBedrooms = 'همه خواب‌ها';
  String fileDateFilter = 'همه تاریخ‌ها';
  String fileSort = 'جدیدترین';
  String fileMinArea = '';
  String fileMaxArea = '';
  String fileMinPrice = '';
  String fileMaxPrice = '';
  String fileFloor = '';
  String fileYear = '';
  String fileParking = 'همه';
  String fileElevator = 'همه';
  String fileStorage = 'همه';
  String fileBalcony = 'همه';
  bool showTaskHistory = false;
  bool showArchivedFiles = false;
  final TextEditingController fileSearchController = TextEditingController();

  Future<void> _callPhone(String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (!await launchUrl(uri)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن شماره‌گیر ممکن نشد.')));
      }
    } catch (error) {
      debugPrint('Taj Mahal call action failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('شماره‌گیر گوشی در دسترس نیست.')));
    }
  }

  Future<void> toggleTheme() async {
    darkMode.value = !darkMode.value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('taj_dark_mode', darkMode.value);
  }

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); load(); }

  @override
  void dispose() {
    _contactSubscription?.cancel();
    fileSearchController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(dataKey);
    final rawFilters = p.getString('taj_file_filters_v1');
    if (rawFilters != null) {
      try {
        final saved = jsonDecode(rawFilters) as Map<String, dynamic>;
        fileSearch = (saved['search'] ?? '').toString();
        fileSearchController.text = fileSearch;
        fileNeighborhood = (saved['neighborhood'] ?? 'همه محله‌ها').toString();
        fileBedrooms = (saved['bedrooms'] ?? 'همه خواب‌ها').toString();
        fileDateFilter = (saved['dateFilter'] ?? 'همه تاریخ‌ها').toString();
        fileSort = (saved['sort'] ?? 'جدیدترین').toString();
        fileMinArea = (saved['minArea'] ?? '').toString();
        fileMaxArea = (saved['maxArea'] ?? '').toString();
        fileMinPrice = (saved['minPrice'] ?? '').toString();
        fileMaxPrice = (saved['maxPrice'] ?? '').toString();
        fileFloor = (saved['floor'] ?? '').toString();
        fileYear = (saved['year'] ?? '').toString();
        fileParking = (saved['parking'] ?? 'همه').toString();
        fileElevator = (saved['elevator'] ?? 'همه').toString();
        fileStorage = (saved['storage'] ?? 'همه').toString();
        fileBalcony = (saved['balcony'] ?? 'همه').toString();
      } catch (error) {
        debugPrint('Taj Mahal file filters restore failed: $error');
      }
    }
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        owners = (d['owners'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        dailyLogs = (d['dailyLogs'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (error) {
        debugPrint('Taj Mahal data loading failed: $error');
      }
    }
    await _archiveExpiredFiles();
    if (mounted) setState(() => busy = false);
    await _startContactWatcher();
  }

  Future<void> _archiveExpiredFiles() async {
    final now = DateTime.now();
    var changed = false;
    for (final file in files) {
      if (file['archived'] == true) continue;
      final createdAt = DateTime.tryParse((file['createdAt'] ?? '').toString());
      if (createdAt == null) continue;
      if (now.difference(createdAt).inDays >= 60) {
        file['archived'] = true;
        file['archivedAt'] = now.toIso8601String();
        _logDailyActivity('فایل به‌صورت خودکار بایگانی شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
        changed = true;
      }
    }
    if (!changed) return;
    _matchingCacheReady = false;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> restoreArchivedFile(Map<String, dynamic> file) async {
    file['archived'] = false;
    file.remove('archivedAt');
    _logDailyActivity('فایل از بایگانی بازگردانده شد', '${file['area'] ?? '-'} متر | ${file['address'] ?? ''}', category: 'بایگانی');
    _refreshMatchingForFile(file);
    await persist();
    if (mounted) setState(() {});
  }

  void _logDailyActivity(String title, String detail, {String category = 'فعالیت'}) {
    final now = DateTime.now();
    dailyLogs.insert(0, <String, dynamic>{
      'recordId': 'activity_${now.microsecondsSinceEpoch}',
      'date': _jalaliTodayKey(),
      'createdAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
      'text': detail.trim().isEmpty ? title : '$title\n$detail',
      'category': category,
      'isAutomatic': true,
    });
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    final encoded = jsonEncode({'files': files, 'clients': clients, 'owners': owners, 'dailyLogs': dailyLogs, 'tasks': tasks});
    final written = await p.setString(dataKey, encoded);
    if (!written) throw StateError('حافظه گوشی ذخیره اطلاعات را تأیید نکرد.');
    final readBack = p.getString(dataKey);
    if (readBack != encoded) {
      throw StateError('بررسی دوباره اطلاعات ذخیره‌شده با اطلاعات اصلی یکسان نیست.');
    }
    // Keep the interactive save path short. The full daily snapshot is written
    // asynchronously so large media collections cannot block the filing screen.
    unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
      debugPrint('Automatic local backup failed: $error');
    }));
  }

  // Write the existing v1 JSON backup format incrementally. Media bytes are
  // base64-encoded in chunks so a large photo/video collection is never loaded
  // into one giant in-memory Map<String, String>.
  Future<void> _writeBackupFile(File target) async {
    // Snapshot record metadata so the exported database and media paths belong
    // to one consistent point in time while files are streamed to disk.
    final fileSnapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final clientSnapshot = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final ownerSnapshot = owners.map((item) => Map<String, dynamic>.from(item)).toList();
    final dailyLogSnapshot = dailyLogs.map((item) => Map<String, dynamic>.from(item)).toList();
    final taskSnapshot = tasks.map((item) => Map<String, dynamic>.from(item)).toList();
    final mediaPaths = <String>{};
    for (final record in <Map<String, dynamic>>[...fileSnapshot, ...clientSnapshot, ...ownerSnapshot, ...taskSnapshot]) {
      for (final rawPath in List<String>.from(record['media'] ?? const [])) {
        final path = rawPath.trim();
        if (path.isNotEmpty) mediaPaths.add(path);
      }
    }

    final temp = File('${target.path}.partial_${DateTime.now().microsecondsSinceEpoch}');
    final sink = temp.openWrite();
    try {
      sink.write('{"format":"taj-mahal-poonak-backup","version":1,');
      sink.write('"createdAt":');
      sink.write(jsonEncode(DateTime.now().toIso8601String()));
      sink.write(',"data":');
      sink.write(jsonEncode({'files': fileSnapshot, 'clients': clientSnapshot, 'owners': ownerSnapshot, 'dailyLogs': dailyLogSnapshot, 'tasks': taskSnapshot}));
      sink.write(',"media":{');

      var first = true;
      for (final path in mediaPaths) {
        final mediaFile = File(path);
        if (!await mediaFile.exists()) {
          throw FileSystemException('رسانه ثبت‌شده پیدا نشد؛ پشتیبان کامل ساخته نشد.', path);
        }
        if (!first) sink.write(',');
        first = false;
        sink.write(jsonEncode(path));
        sink.write(':"');
        final encoder = base64.encoder.startChunkedConversion(
          StringConversionSink.fromStringSink(sink),
        );
        await for (final chunk in mediaFile.openRead()) {
          encoder.add(chunk);
        }
        encoder.close();
        sink.write('"');
      }
      sink.write('}}');
      await sink.flush();
      await sink.close();

      final check = await temp.open();
      try {
        final length = await check.length();
        if (length < 80) throw const FormatException('فایل پشتیبان خروجی ناقص است.');
        final header = await check.read(48);
        await check.setPosition(length - 2);
        final tail = await check.read(2);
        final headerText = utf8.decode(header, allowMalformed: true);
        final tailText = utf8.decode(tail, allowMalformed: true);
        if (!headerText.contains('taj-mahal-poonak-backup') || tailText != '}}') {
          throw const FormatException('بررسی سلامت فایل پشتیبان خروجی ناموفق بود.');
        }
      } finally {
        await check.close();
      }

      // Preserve the previous backup until the complete replacement is ready.
      File? previous;
      if (await target.exists()) {
        previous = File('${target.path}.previous_${DateTime.now().microsecondsSinceEpoch}');
        await target.rename(previous.path);
      }
      try {
        await temp.rename(target.path);
        if (previous != null && await previous.exists()) await previous.delete();
      } catch (_) {
        if (previous != null && await previous.exists() && !await target.exists()) {
          await previous.rename(target.path);
        }
        rethrow;
      }
    } catch (_) {
      await sink.close();
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  Future<void> _writeDailyLocalBackup() async {
    if (_dailyBackupInProgress) return;
    _dailyBackupInProgress = true;
    try {
      final root = await getApplicationDocumentsDirectory();
      final dir = Directory('${root.path}/taj_mahal_backups');
      if (!await dir.exists()) await dir.create(recursive: true);
      final now = tz.TZDateTime.now(tz.local);
      final day = Jalali.fromDateTime(now);
      final name = 'backup_${day.year}_${day.month.toString().padLeft(2, '0')}_${day.day.toString().padLeft(2, '0')}.json';
      await _writeBackupFile(File('${dir.path}/$name'));
    } finally {
      _dailyBackupInProgress = false;
    }
  }

  Future<void> exportBackup() async {
    File? stagedBackup;
    try {
      final now = DateTime.now();
      final fileName = 'taj_mahal_backup_${now.year}_${now.month}_${now.day}.json';
      // Build and verify the complete backup inside app-private temporary storage
      // before opening Android's document picker. This keeps incomplete exports
      // away from the destination selected by the user.
      final tempDir = await getTemporaryDirectory();
      stagedBackup = File('${tempDir.path}/$fileName');
      await _writeBackupFile(stagedBackup);

      final uri = await _backupStorageChannel.invokeMethod<String>(
        'createBackupDocument',
        <String, dynamic>{'fileName': fileName},
      );
      if (uri == null || uri.isEmpty) return;

      final copiedBytes = await _backupStorageChannel.invokeMethod<int>(
        'copyBackupToUri',
        <String, dynamic>{'sourcePath': stagedBackup.path, 'uri': uri},
      );
      final expectedBytes = await stagedBackup.length();
      if (copiedBytes == null || copiedBytes != expectedBytes) {
        throw StateError('تطبیق حجم فایل پشتیبان با مقصد ناموفق بود.');
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('نسخه پشتیبان کامل ذخیره شد.'),
        duration: Duration(seconds: 5),
      ));
    } catch (error, stack) {
      debugPrint('Backup export failed: $error\\n$stack');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ساخت نسخه پشتیبان ناموفق بود: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (stagedBackup != null) {
        try {
          if (await stagedBackup.exists()) await stagedBackup.delete();
        } catch (cleanupError) {
          debugPrint('Backup staging cleanup failed: $cleanupError');
        }
      }
    }
  }

  Future<void> importBackup() async {
    String? restoredMediaDir;
    var progressDialogShown = false;
    try {
      final picked = await FilePicker.platform.pickFiles(
        // Android document providers can report large JSON backups as octet-stream
        // and dim or hide them when a strict JSON MIME filter is applied. Let the
        // user select the backup, then validate its contents in the restore isolate.
        type: FileType.any,
        withData: false,
      );
      if (picked == null || picked.files.isEmpty) return;
      final backupPath = picked.files.single.path;
      if (backupPath == null || backupPath.isEmpty) {
        throw StateError('مسیر فایل پشتیبان در دسترس نیست؛ فایل را ابتدا در حافظه گوشی ذخیره کن.');
      }

      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
              SizedBox(width: 16),
              Expanded(child: Text('در حال بررسی و بازیابی نسخه پشتیبان...\nلطفاً برنامه را نبند.')),
            ],
          ),
        ),
      );
      progressDialogShown = true;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final root = await getApplicationDocumentsDirectory();
      // Parsing the large JSON and extracting base64 media happens in a worker
      // isolate. The current live records remain untouched until all files have
      // been restored and the new database payload has been verified.
      final restored = await compute(restoreBackupSnapshot, <String, dynamic>{
        'backupPath': backupPath,
        'rootPath': root.path,
      });
      restoredMediaDir = restored['mediaDirPath'] as String;
      final nextFiles = List<Map<String, dynamic>>.from(restored['files'] as List);
      final nextClients = List<Map<String, dynamic>>.from(restored['clients'] as List);
      final nextOwners = List<Map<String, dynamic>>.from(restored['owners'] as List);
      final nextDailyLogs = List<Map<String, dynamic>>.from(restored['dailyLogs'] as List);
      final nextTasks = List<Map<String, dynamic>>.from(restored['tasks'] as List);
      final encoded = jsonEncode({
        'files': nextFiles,
        'clients': nextClients,
        'owners': nextOwners,
        'dailyLogs': nextDailyLogs,
        'tasks': nextTasks,
      });

      final prefs = await SharedPreferences.getInstance();
      final previousStoredData = prefs.getString(dataKey);
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        // Roll back the persisted database if verification fails.
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        throw StateError('بررسی اطلاعات بازیابی‌شده ناموفق بود؛ اطلاعات قبلی حفظ شد.');
      }

      if (mounted) {
        setState(() {
          files = nextFiles;
          clients = nextClients;
          owners = nextOwners;
          dailyLogs = nextDailyLogs;
          tasks = nextTasks;
          _matchingCacheReady = false;
          _matchingFileIdsByClient.clear();
          _matchingClientIdsByFile.clear();
          _matchingFilesById.clear();
          _matchingClientsById.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی انجام شد؛ ${nextFiles.length} فایل، ${nextClients.length} مشتری و ${restored['mediaCount']} رسانه.'),
          duration: const Duration(seconds: 6),
        ));
      }
    } catch (error, stack) {
      debugPrint('Backup restore failed: $error\n$stack');
      if (restoredMediaDir != null) {
        try {
          final directory = Directory(restoredMediaDir);
          if (await directory.exists()) await directory.delete(recursive: true);
        } catch (cleanupError) {
          debugPrint('Restore staging cleanup failed: $cleanupError');
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('بازیابی ناموفق بود؛ اطلاعات قبلی دست‌نخورده ماند. علت: $error'),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (progressDialogShown && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }

  Future<void> _saveFileFilters() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('taj_file_filters_v1', jsonEncode({
      'search': fileSearch, 'neighborhood': fileNeighborhood, 'bedrooms': fileBedrooms,
      'dateFilter': fileDateFilter, 'sort': fileSort, 'minArea': fileMinArea,
      'maxArea': fileMaxArea, 'minPrice': fileMinPrice, 'maxPrice': fileMaxPrice,
      'floor': fileFloor, 'year': fileYear, 'parking': fileParking,
      'elevator': fileElevator, 'storage': fileStorage, 'balcony': fileBalcony,
    }));
  }

  List<Map<String, dynamic>> listFor(String kind) {
    switch (kind) {
      case 'فایل': return files;
      case 'مشتری': return clients;
      case 'پیگیری': return tasks;
      default: throw ArgumentError.value(kind, 'kind', 'نوع پرونده نامعتبر است');
    }
  }

  Future<void> edit(String kind, {Map<String, dynamic>? old, int? index}) async {
    // Never let an unknown or mismatched form silently fall through into tasks.
    if (!const ['فایل', 'مشتری', 'پیگیری'].contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'نوع فرم نامعتبر است');
    }
    final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => RecordForm(kind: kind, old: old)));
    if (result == null) return;
    final savedKind = result['_recordKind'];
    if (savedKind != null && savedKind != kind) {
      throw StateError('نوع فرم ذخیره‌شده با بخش مقصد یکسان نیست: $savedKind / $kind');
    }
    final list = listFor(kind);
    final previousRecords = List<Map<String, dynamic>>.from(list);
    final previousDailyLogs = List<Map<String, dynamic>>.from(dailyLogs);
    if (kind == 'فایل') {
      // Commit file records to the dedicated files collection and verify the
      // SharedPreferences write before showing the new card in the UI.
      final previousFiles = files;
      final nextFiles = List<Map<String, dynamic>>.from(files);
      if (index == null) {
        nextFiles.insert(0, Map<String, dynamic>.from(result));
      } else {
        final safeIndex = nextFiles.indexWhere((item) => identical(item, old));
        final targetIndex = safeIndex >= 0 ? safeIndex : index;
        if (targetIndex < 0 || targetIndex >= nextFiles.length) {
          throw RangeError('فایل برای ویرایش در دفتر فایل‌ها پیدا نشد.');
        }
        nextFiles[targetIndex] = Map<String, dynamic>.from(result);
      }
      files = nextFiles;
      _refreshMatchingForFile(result);
      try {
        await persist();
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(dataKey);
        final decoded = saved == null ? <String, dynamic>{} : jsonDecode(saved) as Map<String, dynamic>;
        final savedFiles = (decoded['files'] as List? ?? []);
        final expectedRecordId = (result['recordId'] ?? '').toString();
        final confirmed = expectedRecordId.isNotEmpty && savedFiles.any((item) {
          if (item is! Map) return false;
          return (item['recordId'] ?? '').toString() == expectedRecordId;
        });
        if (!confirmed) throw StateError('تأیید ذخیره فایل در حافظه گوشی انجام نشد.');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('فایل با موفقیت در دفتر فایل‌ها ذخیره شد.'),
            duration: Duration(seconds: 3),
          ));
        }
      } catch (error) {
        files = previousFiles;
        debugPrint('Taj Mahal file save failed: $error');
        if (mounted) {
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('ذخیره فایل انجام نشد: $error'),
            duration: const Duration(seconds: 6),
          ));
        }
        return;
      }
    } else {
      setState(() { if (index == null) { list.insert(0, result); } else { list[index] = result; } });
    }
    if (kind == 'مشتری' && old != null) {
      result.remove('isDraft'); result.remove('draftSource'); result.remove('sourceContactId');
      const rank = {'خاکستری': 0, 'زرد': 1, 'قرمز': 2, 'طلایی': 3};
      final before = rank[(old['grade'] ?? 'خاکستری').toString()] ?? 0;
      final after = rank[(result['grade'] ?? 'خاکستری').toString()] ?? 0;
      if (after > before) {
        final now = DateTime.now();
        final date = _jalaliTodayKey();
        tasks.insert(0, {
          'subject': 'پیگیری مشتری ارتقایافته: ${result['name'] ?? ''}',
          'type': 'تماس', 'person': 'مشتری', 'phone': result['phone'] ?? '',
          'date': date, 'time': '', 'completed': false,
          'description': 'درجه مشتری از ${old['grade'] ?? 'خاکستری'} به ${result['grade']} تغییر کرد؛ تماس و پیگیری انجام شود.',
          'createdAt': now.toIso8601String(),
        });
      }
    }
    if (kind == 'مشتری') _refreshMatchingForClient(result);
    // ثبت مشتری و فایل فقط در آمار خانه انجام می‌شود؛ دفترچه روزانه
    // مخصوص رویدادهای عملیاتی و نتیجه پیگیری‌هاست.
    if (kind == 'پیگیری') {
      final activityTitle = 'پیگیری ${old == null ? 'ثبت شد' : 'ویرایش شد'}';
      final activityDetail = '${result['subject'] ?? 'پیگیری'} | ${result['type'] ?? ''} | ${result['date'] ?? ''} ${result['time'] ?? ''}';
      _logDailyActivity(activityTitle, activityDetail, category: 'پیگیری');
    }
    try {
      // Persist the record before scheduling optional notifications. A failure
      // in Android notification APIs must never prevent a customer from saving.
      await persist();
      final prefs = await SharedPreferences.getInstance();
      final rawSaved = prefs.getString(dataKey);
      if (rawSaved == null) throw StateError('اطلاعات در حافظه گوشی پیدا نشد.');
      final decoded = jsonDecode(rawSaved) as Map<String, dynamic>;
      final collectionName = kind == 'مشتری' ? 'clients' : kind == 'پیگیری' ? 'tasks' : 'files';
      final savedRecords = (decoded[collectionName] as List? ?? const []);
      final expectedId = (result['recordId'] ?? '').toString();
      final confirmed = expectedId.isNotEmpty && savedRecords.any((item) =>
        item is Map && (item['recordId'] ?? '').toString() == expectedId);
      if (!confirmed) throw StateError('تأیید ذخیره اطلاعات در حافظه گوشی انجام نشد.');
    } catch (error) {
      if (kind != 'فایل') {
        list
          ..clear()
          ..addAll(previousRecords);
        dailyLogs
          ..clear()
          ..addAll(previousDailyLogs);
      }
      debugPrint('Taj Mahal $kind save failed: $error');
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ذخیره $kind انجام نشد: $error'),
          duration: const Duration(seconds: 6),
        ));
      }
      return;
    }
    if (kind == 'مشتری' && index == null) {
      try {
        await _scheduleClientReminder(result);
      } catch (error) {
        // Keep the saved customer even if Android refuses to schedule a reminder.
        debugPrint('Customer reminder scheduling failed after save: $error');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('مشتری ذخیره شد؛ اما تنظیم اعلان یادآوری ناموفق بود.'),
          ));
        }
      }
    }
  }

  Future<void> moveTaskToTomorrow(Map<String, dynamic> task) async {
    final tomorrow = Jalali.fromDateTime(tz.TZDateTime.now(tz.local)).addDays(1);
    task['date'] = '${tomorrow.year.toString().padLeft(4,'0')}-${tomorrow.month.toString().padLeft(2,'0')}-${tomorrow.day.toString().padLeft(2,'0')}';
    task['completed'] = false;
    _logDailyActivity('پیگیری به فردا منتقل شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('پیگیری به فهرست فردا منتقل شد.'),
      ));
    }
  }

  Future<void> remove(String kind, int index) async {
    final list = listFor(kind);
    if (index < 0 || index >= list.length) return;
    final removed = list[index];
    if (kind == 'مشتری') await _cancelClientReminder(removed);
    if (_matchingCacheReady && kind == 'فایل') {
      final key = _matchKey(removed);
      _matchingFilesById.remove(key);
      _matchingClientIdsByFile.remove(key);
      for (final ids in _matchingFileIdsByClient.values) {
        ids.remove(key);
      }
    } else if (_matchingCacheReady && kind == 'مشتری') {
      final key = _matchKey(removed);
      _matchingClientsById.remove(key);
      _matchingFileIdsByClient.remove(key);
      for (final ids in _matchingClientIdsByFile.values) {
        ids.remove(key);
      }
    }
    setState(() => list.removeAt(index));
    final removedTitle = kind == 'فایل'
        ? '${removed['area'] ?? '-'} متر | ${removed['address'] ?? ''}'
        : kind == 'مشتری' ? '${removed['name'] ?? 'مشتری'} | ${removed['phone'] ?? '-'}'
        : '${removed['subject'] ?? 'پیگیری'}';
    _logDailyActivity('${kind} حذف شد', removedTitle, category: 'حذف');
    await persist();
  }

  // تنها معیار تطبیق: اختلاف قیمت کل فایل با بودجه مشتری حداکثر ۳ میلیارد.
  bool _matchesClientBudget(Map<String, dynamic> client, Map<String, dynamic> file) =>
      matchesClientBudgetRecords(client, file);

  String _matchKey(Map<String, dynamic> record) {
    final id = (record['recordId'] ?? '').toString().trim();
    return id.isNotEmpty ? id : 'legacy_${identityHashCode(record)}';
  }

  void _ensureMatchingCache() {
    if (_matchingCacheReady) return;
    _matchingFileIdsByClient.clear();
    _matchingClientIdsByFile.clear();
    _matchingFilesById.clear();
    _matchingClientsById.clear();
    for (final file in files.where((item) => item['archived'] != true)) {
      _matchingFilesById[_matchKey(file)] = file;
    }
    for (final client in clients.where((item) => item['isDraft'] != true)) {
      final clientKey = _matchKey(client);
      _matchingClientsById[clientKey] = client;
      final matchedFileIds = <String>[];
      for (final entry in _matchingFilesById.entries) {
        if (_matchesClientBudget(client, entry.value)) {
          matchedFileIds.add(entry.key);
          _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
        }
      }
      _matchingFileIdsByClient[clientKey] = matchedFileIds;
    }
    _matchingCacheReady = true;
  }

  void _refreshMatchingForClient(Map<String, dynamic> client) {
    if (!_matchingCacheReady) return;
    final clientKey = _matchKey(client);
    for (final ids in _matchingClientIdsByFile.values) {
      ids.remove(clientKey);
    }
    _matchingFileIdsByClient.remove(clientKey);
    _matchingClientsById.remove(clientKey);
    if (client['isDraft'] == true) return;
    _matchingClientsById[clientKey] = client;
    final matchedFileIds = <String>[];
    for (final entry in _matchingFilesById.entries) {
      if (_matchesClientBudget(client, entry.value)) {
        matchedFileIds.add(entry.key);
        _matchingClientIdsByFile.putIfAbsent(entry.key, () => <String>[]).add(clientKey);
      }
    }
    _matchingFileIdsByClient[clientKey] = matchedFileIds;
  }

  void _refreshMatchingForFile(Map<String, dynamic> file) {
    if (!_matchingCacheReady) return;
    final fileKey = _matchKey(file);
    for (final ids in _matchingFileIdsByClient.values) {
      ids.remove(fileKey);
    }
    _matchingClientIdsByFile.remove(fileKey);
    _matchingFilesById.remove(fileKey);
    if (file['archived'] == true) return;
    _matchingFilesById[fileKey] = file;
    for (final entry in _matchingClientsById.entries) {
      if (_matchesClientBudget(entry.value, file)) {
        _matchingFileIdsByClient.putIfAbsent(entry.key, () => <String>[]).add(fileKey);
        _matchingClientIdsByFile.putIfAbsent(fileKey, () => <String>[]).add(entry.key);
      }
    }
  }

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> client) {
    _ensureMatchingCache();
    final ids = _matchingFileIdsByClient[_matchKey(client)] ?? const <String>[];
    final matches = ids.map((id) => _matchingFilesById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) {
      final difference = clientBudgetDifference(client, a).compareTo(clientBudgetDifference(client, b));
      if (difference != 0) return difference;
      return money(a['price']).compareTo(money(b['price']));
    });
    return matches;
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> file) {
    _ensureMatchingCache();
    final ids = _matchingClientIdsByFile[_matchKey(file)] ?? const <String>[];
    final matches = ids.map((id) => _matchingClientsById[id]).whereType<Map<String, dynamic>>().toList();
    matches.sort((a, b) =>
      clientBudgetDifference(a, file).compareTo(clientBudgetDifference(b, file))
    );
    return matches;
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'مالکین', 'پیگیری‌ها', 'تنظیمات'];
    final dueTasks = _dueFollowUpTasks();
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold)), actions: [ValueListenableBuilder<bool>(valueListenable: darkMode, builder: (_, isDark, __) => IconButton(tooltip: isDark ? 'حالت روشن' : 'حالت تاریک', icon: Icon(isDark ? Icons.light_mode : Icons.dark_mode), onPressed: toggleTheme)), IconButton(tooltip: 'یادآور جدید', icon: const Icon(Icons.note_add), onPressed: () => edit('پیگیری')), IconButton(tooltip: 'جست‌وجوی مرکزی', icon: const Icon(Icons.search), onPressed: openGlobalSearch)]),
      body: busy ? const Center(child: CircularProgressIndicator()) : Column(children: [
        if (dueTasks.isNotEmpty) _dueFollowUpBanner(dueTasks),
        Expanded(child: IndexedStack(index: tab, children: [
          dashboard(),
          records('فایل', files),
          records('مشتری', clients),
          ownersPage(),
          records('پیگیری', tasks),
          settingsPage(),
        ])),
      ]),
      floatingActionButton: tab == 0 || tab == 3 || tab == 5 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: [
        const NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        const NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        const NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        const NavigationDestination(icon: Icon(Icons.person_outline), label: 'مالکین'),
        NavigationDestination(
          icon: Badge(
            isLabelVisible: dueTasks.isNotEmpty,
            label: Text(dueTasks.length.toString()),
            child: const Icon(Icons.event_note),
          ),
          label: 'پیگیری‌ها',
        ),
        const NavigationDestination(icon: Icon(Icons.settings), label: 'تنظیمات'),
      ]),
    );
  }

  void openGlobalSearch() {
    showDialog(context: context, builder: (dialogContext) {
      String query = '';
      return StatefulBuilder(builder: (context, refresh) {
        final q = query.trim().toLowerCase();
        final results = <Map<String, dynamic>>[];
        void addAll(String kind, List<Map<String, dynamic>> source) {
          for (final item in source) {
            final haystack = item.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
            if (q.isNotEmpty && haystack.contains(q)) results.add({'kind': kind, 'item': item});
          }
        }
        addAll('فایل', files); addAll('مشتری', clients); addAll('پیگیری', tasks);
        return AlertDialog(title: const Text('جست‌وجوی مرکزی'),
          content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(autofocus: true, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'نام، شماره، آدرس، متراژ یا قیمت...'), onChanged: (v) => refresh(() => query = v)),
            const SizedBox(height: 8),
            SizedBox(height: 300, child: q.isEmpty ? const Center(child: Text('برای جست‌وجو نام یا شماره را وارد کن.')) : results.isEmpty ? const Center(child: Text('نتیجه‌ای پیدا نشد.')) : ListView.builder(itemCount: results.length, itemBuilder: (_, i) {
              final item = results[i]['item'] as Map<String, dynamic>;
              final kind = results[i]['kind'] as String;
              final title = kind == 'فایل' ? '${item['area'] ?? '-'} متر | ${item['address'] ?? ''}' : kind == 'مشتری' ? '${item['name'] ?? 'مشتری'} | ${item['phone'] ?? ''}' : '${item['subject'] ?? 'پیگیری'} | ${item['phone'] ?? ''}';
              return ListTile(dense: true, leading: Icon(kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : Icons.event_note), title: Text(title), subtitle: Text(kind), onTap: () { Navigator.pop(dialogContext); setState(() => tab = kind == 'فایل' ? 1 : kind == 'مشتری' ? 2 : 4); edit(kind, old: item, index: listFor(kind).indexOf(item)); });
            })),
          ])), actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('بستن'))]);
      });
    });
  }

  String _tehranDayKey(DateTime value) {
    final d = tz.TZDateTime.from(value, tz.local);
    return '${d.year.toString().padLeft(4,'0')}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}';
  }

  String _createdAtJalaliLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd}';
  }

  String _createdAtDateTimeLabel(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return 'ثبت قدیمی - ساعت نامشخص';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    final hour = tehran.hour.toString().padLeft(2, '0');
    final minute = tehran.minute.toString().padLeft(2, '0');
    return '$date - ساعت $hour:$minute';
  }

  String _jalaliTodayKey() {
    final j = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
  }

  String _normalizedTaskDateKey(dynamic raw) {
    final parts = (raw ?? '').toString().split('-');
    if (parts.length != 3) return '';
    final values = parts.map((part) => int.tryParse(part) ?? 0).toList();
    if (values[0] >= 1900) {
      final j = Jalali.fromDateTime(DateTime(values[0], values[1], values[2]));
      return '${j.year.toString().padLeft(4,'0')}-${j.month.toString().padLeft(2,'0')}-${j.day.toString().padLeft(2,'0')}';
    }
    if (values[0] >= 1300 && values[0] < 1700) {
      return '${values[0].toString().padLeft(4,'0')}-${values[1].toString().padLeft(2,'0')}-${values[2].toString().padLeft(2,'0')}';
    }
    return '';
  }

  bool _createdToday(Map<String, dynamic> item) {
    final raw = item['createdAt']?.toString() ?? '';
    final parsed = DateTime.tryParse(raw);
    return parsed != null && _tehranDayKey(parsed) == _tehranDayKey(DateTime.now());
  }

  bool _completedToday(Map<String, dynamic> task) {
    final completedAt = DateTime.tryParse((task['completedAt'] ?? '').toString());
    if (completedAt != null) return _tehranDayKey(completedAt) == _tehranDayKey(DateTime.now());
    return task['completed'] == true && _normalizedTaskDateKey(task['date']) == _jalaliTodayKey();
  }

  List<Map<String, dynamic>> _dueFollowUpTasks() {
    final today = _jalaliTodayKey();
    final now = tz.TZDateTime.now(tz.local);
    final currentMinutes = now.hour * 60 + now.minute;
    return tasks.where((task) {
      if (task['completed'] == true || task['acknowledged'] == true) return false;
      final date = _normalizedTaskDateKey(task['date']);
      if (date.isEmpty || date.compareTo(today) > 0) return false;
      if (date.compareTo(today) < 0) return true;
      var rawTime = (task['time'] ?? '').toString().trim();
      const fa = '۰۱۲۳۴۵۶۷۸۹';
      const ar = '٠١٢٣٤٥٦٧٨٩';
      for (var i = 0; i < 10; i++) {
        rawTime = rawTime.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
      }
      final parts = rawTime.split(':');
      if (parts.length != 2) return true;
      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) return true;
      return hour * 60 + minute <= currentMinutes;
    }).toList();
  }

  Future<void> _completeDueTask(Map<String, dynamic> task) async {
    final resultController = TextEditingController(text: (task['result'] ?? '').toString());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('نتیجه پیگیری'),
        content: TextField(
          controller: resultController,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          decoration: const InputDecoration(
            labelText: 'نتیجه تماس یا پیگیری',
            hintText: 'مثلاً تماس انجام شد؛ مشتری فایل را پسندید و برای بازدید فردا هماهنگ شد.',
            alignLabelWithHint: true,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ثبت نتیجه و تکمیل')),
        ],
      ),
    );
    if (confirmed != true) {
      resultController.dispose();
      return;
    }
    final result = resultController.text.trim();
    resultController.dispose();
    if (result.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('برای تکمیل پیگیری، نتیجه تماس را بنویس.'),
        ));
      }
      return;
    }
    final now = DateTime.now();
    task['result'] = result;
    task['completed'] = true;
    task['completedAt'] = now.toIso8601String();
    final detail = [
      (task['subject'] ?? task['type'] ?? 'پیگیری').toString(),
      if ((task['personName'] ?? '').toString().isNotEmpty) task['personName'].toString(),
      if ((task['phone'] ?? '').toString().isNotEmpty) task['phone'].toString(),
      if (result.isNotEmpty) 'نتیجه: $result' else 'نتیجه: بدون توضیح ثبت شد',
    ].join(' | ');
    _logDailyActivity('پیگیری انجام شد', detail, category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Future<void> _acknowledgeDueTask(Map<String, dynamic> task) async {
    task['acknowledged'] = true;
    task['acknowledgedAt'] = DateTime.now().toIso8601String();
    _logDailyActivity('اعلان پیگیری تأیید شد', '${task['subject'] ?? task['type'] ?? 'کار'}', category: 'پیگیری');
    await persist();
    if (mounted) setState(() {});
  }

  Widget _dueFollowUpBanner(List<Map<String, dynamic>> dueTasks) {
    return Material(
      color: const Color(0xFFFFF1C9),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.notifications_active, color: Color(0xFF8A5A00)),
              const SizedBox(width: 8),
              Expanded(child: Text('پیگیری‌های سررسیدشده: ${dueTasks.length}', style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF704900)))),
              TextButton(onPressed: () => setState(() => tab = 4), child: const Text('همه پیگیری‌ها')),
            ]),
            SizedBox(
              height: 92,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: dueTasks.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final task = dueTasks[index];
                  final person = '${task['person'] ?? ''} ${task['personName'] ?? ''}'.trim();
                  final title = (task['subject'] ?? task['type'] ?? 'پیگیری').toString();
                  final dateTime = '${task['date'] ?? '-'} | ${task['time'] ?? '-'}';
                  return Container(
                    width: 270,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFE0C77D))),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF40321A))),
                      Text('$person  •  $dateTime', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Color(0xFF594A31))),
                      const Spacer(),
                      Row(children: [
                        Expanded(child: Text('اولویت: ${(task['priority'] ?? 'عادی').toString()}', style: const TextStyle(fontSize: 11, color: Color(0xFF594A31)))),
                        IconButton(tooltip: 'انجام شد', visualDensity: VisualDensity.compact, onPressed: () => _completeDueTask(task), icon: const Icon(Icons.check_circle, color: Color(0xFF287A50), size: 20)),
                        IconButton(tooltip: 'تأیید و بستن اعلان', visualDensity: VisualDensity.compact, onPressed: () => _acknowledgeDueTask(task), icon: const Icon(Icons.visibility_off, color: Color(0xFF8A5A00), size: 20)),
                      ]),
                    ]),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _areaValue(dynamic value) =>
      double.tryParse((value ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;

  Future<void> _showFileFilters() async {
    final minArea = TextEditingController(text: fileMinArea);
    final maxArea = TextEditingController(text: fileMaxArea);
    final minPrice = TextEditingController(text: fileMinPrice);
    final maxPrice = TextEditingController(text: fileMaxPrice);
    final floor = TextEditingController(text: fileFloor);
    final year = TextEditingController(text: fileYear);
    var neighborhood = fileNeighborhood;
    var bedrooms = fileBedrooms;
    var dateFilter = fileDateFilter;
    var sort = fileSort;
    var parking = fileParking;
    var elevator = fileElevator;
    var storage = fileStorage;
    var balcony = fileBalcony;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (context, refresh) => AlertDialog(
        title: const Text('فیلتر فایل‌ها'),
        content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(value: neighborhood, decoration: const InputDecoration(labelText: 'محله'), items: const ['همه محله‌ها','پونک','سردار جنگل','همیلا','شهرک هما','جنت‌آباد مرکزی','جنت‌آباد جنوبی','جنت‌آباد شمالی','چهار دیواری','اباذر','شهرک نفت','باغ فیض','سازمان برنامه شمالی','سازمان برنامه','فردوس','شهران','شهر زیبا'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => neighborhood = v ?? 'همه محله‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: bedrooms, decoration: const InputDecoration(labelText: 'تعداد خواب'), items: const ['همه خواب‌ها','۱','۲','۳','۴'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => bedrooms = v ?? 'همه خواب‌ها')),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل متراژ'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxArea, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر متراژ')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: minPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداقل قیمت'))), const SizedBox(width: 8), Expanded(child: TextField(controller: maxPrice, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'حداکثر قیمت')))]),
          const SizedBox(height: 8),
          Row(children: [Expanded(child: TextField(controller: floor, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'طبقه'))), const SizedBox(width: 8), Expanded(child: TextField(controller: year, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سن بنا')))]),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: parking, decoration: const InputDecoration(labelText: 'پارکینگ'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => parking = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: elevator, decoration: const InputDecoration(labelText: 'آسانسور'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => elevator = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: storage, decoration: const InputDecoration(labelText: 'انباری'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => storage = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: balcony, decoration: const InputDecoration(labelText: 'بالکن'), items: const ['همه','دارد','ندارد'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => balcony = v ?? 'همه')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: dateFilter, decoration: const InputDecoration(labelText: 'تاریخ ثبت'), items: const ['همه تاریخ‌ها','امروز','۳ روز اخیر','یک هفته اخیر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => dateFilter = v ?? 'همه تاریخ‌ها')),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(value: sort, decoration: const InputDecoration(labelText: 'مرتب‌سازی'), items: const ['جدیدترین','ارزان‌ترین','گران‌ترین','بیشترین متراژ'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => refresh(() => sort = v ?? 'جدیدترین')),
        ]))),
        actions: [
          TextButton(onPressed: () { minArea.clear(); maxArea.clear(); minPrice.clear(); maxPrice.clear(); floor.clear(); year.clear(); refresh(() { neighborhood='همه محله‌ها'; bedrooms='همه خواب‌ها'; parking='همه'; elevator='همه'; storage='همه'; balcony='همه'; dateFilter='همه تاریخ‌ها'; sort='جدیدترین'; }); }, child: const Text('پاک‌کردن فیلترها')),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () async { setState(() { fileNeighborhood=neighborhood; fileBedrooms=bedrooms; fileDateFilter=dateFilter; fileSort=sort; fileMinArea=minArea.text; fileMaxArea=maxArea.text; fileMinPrice=minPrice.text; fileMaxPrice=maxPrice.text; fileFloor=floor.text; fileYear=year.text; fileParking=parking; fileElevator=elevator; fileStorage=storage; fileBalcony=balcony; }); await _saveFileFilters(); if (dialogContext.mounted) Navigator.pop(dialogContext); }, child: const Text('اعمال فیلتر')),
        ],
      ),
    ));
    minArea.dispose(); maxArea.dispose(); minPrice.dispose(); maxPrice.dispose(); floor.dispose(); year.dispose();
  }

  Future<void> showDailyLogs() async {
    // Hide historical auto-entries for customer/file creation as well.
    final visibleLogs = dailyLogs.where((log) {
      final category = (log['category'] ?? '').toString();
      return category != 'مشتری' && category != 'فایل';
    }).toList();
    final todayKey = _jalaliTodayKey();
    final todayFiles = files.where(_createdToday).length;
    final todayClients = clients.where(_createdToday).length;
    final todayTasks = tasks.where((task) => _normalizedTaskDateKey(task['date']) == todayKey).length;
    final completedToday = tasks.where(_completedToday).length;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .78,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(children: [
                const Expanded(child: Text('دفتر گزارش روزانه', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editDailyLog();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('یادداشت جدید'),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Align(
                alignment: Alignment.centerRight,
                child: Text('امروز: $todayFiles فایل ثبت‌شده | $todayClients مشتری | $todayTasks پیگیری | $completedToday انجام‌شده',
                  style: TextStyle(fontSize: 12, color: Theme.of(sheetContext).colorScheme.onSurfaceVariant)),
              ),
            ),
            Expanded(
              child: visibleLogs.isEmpty
                ? const Center(child: Text('هنوز گزارشی ثبت نشده است.'))
                : ListView.builder(
                    itemCount: visibleLogs.length,
                    itemBuilder: (_, index) {
                      final log = visibleLogs[index];
                      return ListTile(
                        title: Text('${log['date'] ?? ''}  |  ${log['category'] ?? 'یادداشت'}'),
                        subtitle: Text((log['text'] ?? '').toString(), maxLines: 4, overflow: TextOverflow.ellipsis),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _editDailyLog(existing: log);
                        },
                        trailing: IconButton(
                          tooltip: 'حذف گزارش',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            setState(() => dailyLogs.remove(log));
                            await persist();
                            if (sheetContext.mounted) Navigator.pop(sheetContext);
                            if (mounted) showDailyLogs();
                          },
                        ),
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _editDailyLog({Map<String, dynamic>? existing}) async {
    final controller = TextEditingController(text: (existing?['text'] ?? '').toString());
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(existing == null ? 'یادداشت روزانه جدید' : 'ویرایش گزارش روزانه'),
        content: TextField(
          controller: controller,
          minLines: 4,
          maxLines: 9,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'گزارش تماس‌ها، مذاکرات، نتیجه کارها و برنامه فردا...'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ذخیره')),
        ],
      ),
    );
    if (saved == true && controller.text.trim().isNotEmpty) {
      final now = DateTime.now();
      final entry = existing ?? <String, dynamic>{
        'recordId': 'daily_${now.microsecondsSinceEpoch}',
        'createdAt': now.toIso8601String(),
      };
      entry['text'] = controller.text.trim();
      entry['date'] = existing == null ? _jalaliTodayKey() : (existing['date'] ?? _jalaliTodayKey());
      entry['updatedAt'] = now.toIso8601String();
      if (existing == null) dailyLogs.insert(0, entry);
      await persist();
      if (mounted) setState(() {});
    }
    controller.dispose();
  }

  void _showDailyReportDetails(String title, String kind, List<Map<String, dynamic>> records) {
    final ordered = List<Map<String, dynamic>>.from(records);
    if (kind == 'پیگیری') {
      ordered.sort((a, b) => ('${a['time'] ?? ''}').compareTo('${b['time'] ?? ''}'));
    } else {
      ordered.sort((a, b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * .82,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
              child: Row(children: [
                Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
                Text('${ordered.length} مورد', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: ordered.isEmpty
                ? const Center(child: Text('برای امروز موردی ثبت نشده است.'))
                : ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: ordered.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      final item = ordered[index];
                      final heading = kind == 'فایل'
                        ? '${item['area'] ?? '-'} متر | ${item['bedrooms'] ?? '-'} خواب'
                        : kind == 'مشتری'
                          ? (item['name'] ?? 'مشتری').toString()
                          : (item['subject'] ?? item['type'] ?? 'پیگیری').toString();
                      final subtitle = kind == 'فایل'
                        ? 'آخرین بروزرسانی: ${_createdAtDateTimeLabel(item['updatedAt'] ?? item['createdAt'])}'
                        : kind == 'مشتری'
                          ? 'بودجه: ${item['budget'] ?? '-'} | تماس: ${item['phone'] ?? '-'}\nمحدوده: ${item['preferredArea'] ?? '-'} | درجه: ${item['grade'] ?? 'خاکستری'}\nثبت: ${_createdAtDateTimeLabel(item['createdAt'])}'
                          : '${item['type'] ?? 'سایر'} | ${item['person'] ?? ''} ${item['personName'] ?? ''}\nساعت: ${item['time'] ?? '-'} | شرح: ${item['description'] ?? '-'}\nوضعیت: ${item['completed'] == true ? 'انجام‌شده' : 'در انتظار'}';
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                        leading: Icon(
                          kind == 'فایل' ? Icons.apartment : kind == 'مشتری' ? Icons.person : (item['completed'] == true ? Icons.check_circle : Icons.event_note),
                          color: item['completed'] == true ? Colors.green : brand,
                        ),
                        title: Text(heading, style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(subtitle, maxLines: 4, overflow: TextOverflow.ellipsis),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (((kind == 'فایل' ? item['ownerPhone'] : item['phone']) ?? '').toString().trim().isNotEmpty)
                            IconButton(tooltip: 'تماس مستقیم', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone((kind == 'فایل' ? item['ownerPhone'] : item['phone']).toString())),
                          const Icon(Icons.chevron_left),
                        ]),
                        onTap: () {
                          final originalIndex = listFor(kind).indexOf(item);
                          Navigator.pop(sheetContext);
                          if (originalIndex >= 0) openRecordPreview(kind, item, originalIndex);
                        },
                      );
                    },
                  ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget dashboard() {
    final today = _jalaliTodayKey();
    final todaysTasks = tasks.where((t) => _normalizedTaskDateKey(t['date']) == today).toList();
    final completedTasks = tasks.where(_completedToday).toList();
    final dueOrOverdueTasks = tasks.where((t) {
      final key = _normalizedTaskDateKey(t['date']);
      return t['completed'] != true && key.isNotEmpty && key.compareTo(today) <= 0;
    }).toList();
    final todaysFiles = files.where(_createdToday).toList();
    final todaysClients = clients.where(_createdToday).toList();
    final completedInspections = completedTasks.where((t) => (t['type'] ?? '').toString() == 'کارشناسی').toList();
    final completedVisits = completedTasks.where((t) => (t['type'] ?? '').toString() == 'بازدید').toList();
    final completedCalls = completedTasks.where((t) => (t['type'] ?? '').toString() == 'تماس').toList();
    final completedNegotiations = completedTasks.where((t) => (t['type'] ?? '').toString() == 'مذاکره').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(color: tiffany, borderRadius: BorderRadius.circular(18)), child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('دستیار هوشمند تاج محل', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        SizedBox(height: 8), Text('مدیریت فایل‌های ملکی، مشتریان و پیگیری‌ها'),
        SizedBox(height: 12), Text('طراح و پیاده‌ساز: هاشم اسماعیلی'),
        Text('املاک تاج محل | شعبه پونک، میرزابابایی'),
      ])),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
        Expanded(child: metric('مشتری‌ها', clients.length, Icons.people)),
        Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.event_note)),
      ]),
      const SizedBox(height: 14),
      Card(child: Padding(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('گزارش عملکرد روزانه', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text('امروز: $today | برای دیدن جزئیات روی هر مورد بزن.', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _reportMetric('فایل ثبت‌شده', todaysFiles.length, () => _showDailyReportDetails('فایل‌های ثبت‌شده امروز', 'فایل', todaysFiles)),
          _reportMetric('مشتری ثبت‌شده', todaysClients.length, () => _showDailyReportDetails('مشتری‌های ثبت‌شده امروز', 'مشتری', todaysClients)),
          _reportMetric('کارهای برنامه‌ریزی‌شده', todaysTasks.length, () => _showDailyReportDetails('کارهایی که برای امروز برنامه‌ریزی شده', 'پیگیری', todaysTasks)),
          _reportMetric('کارهای انجام‌شده', completedTasks.length, () => _showDailyReportDetails('کارهایی که امروز انجام دادی', 'پیگیری', completedTasks)),
          _reportMetric('باقی‌مانده و عقب‌افتاده', dueOrOverdueTasks.length, () => _showDailyReportDetails('کارهای باقی‌مانده و عقب‌افتاده', 'پیگیری', dueOrOverdueTasks)),
          _reportMetric('کارشناسی انجام‌شده', completedInspections.length, () => _showDailyReportDetails('کارشناسی‌های انجام‌شده امروز', 'پیگیری', completedInspections)),
          _reportMetric('بازدید انجام‌شده', completedVisits.length, () => _showDailyReportDetails('بازدیدهای انجام‌شده امروز', 'پیگیری', completedVisits)),
          _reportMetric('تماس انجام‌شده', completedCalls.length, () => _showDailyReportDetails('تماس‌های انجام‌شده امروز', 'پیگیری', completedCalls)),
          _reportMetric('مذاکره انجام‌شده', completedNegotiations.length, () => _showDailyReportDetails('مذاکره‌های انجام‌شده امروز', 'پیگیری', completedNegotiations)),
        ]),
      ]))),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton.icon(
          onPressed: showDailyLogs,
          icon: const Icon(Icons.menu_book_outlined),
          label: Text('دفترچه بایگانی فعالیت‌های روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
        ),
      ),
      const SizedBox(height: 18),

    ]);
  }

  Widget ownersPage() {
    final grouped = <String, Map<String, dynamic>>{};
    for (final savedOwner in owners) {
      final name = (savedOwner['name'] ?? '').toString().trim();
      final phone = (savedOwner['phone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
    }
    for (final file in files) {
      final name = (file['owner'] ?? '').toString().trim();
      final phone = (file['ownerPhone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      final owner = grouped.putIfAbsent(key, () => {
        'name': name.isEmpty ? 'مالک بدون نام' : name,
        'phone': phone,
        'files': <Map<String, dynamic>>[],
      });
      (owner['files'] as List<Map<String, dynamic>>).add(file);
    }
    final entries = grouped.values.toList()
      ..sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));
    if (entries.isEmpty) return const Center(child: Padding(
      padding: EdgeInsets.all(24),
      child: Text('هنوز مالکی ثبت نشده است. هنگام ثبت فایل، نام و شماره مالک را وارد کن تا در این دفتر نمایش داده شود.'),
    ));
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final owner = entries[index];
        final ownerFiles = List<Map<String, dynamic>>.from(owner['files'] as List);
        return Card(
          margin: const EdgeInsets.only(bottom: 9),
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text((owner['name'] ?? 'مالک').toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: Text('تماس: ${owner['phone'] ?? '-'} | تعداد فایل: ${ownerFiles.length}'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if ((owner['phone'] ?? '').toString().trim().isNotEmpty)
                IconButton(tooltip: 'تماس مستقیم با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(owner['phone'].toString())),
              IconButton(
              tooltip: 'ثبت پیگیری برای مالک',
              icon: const Icon(Icons.add_alert, color: brand),
              onPressed: () => edit('پیگیری', old: {
                'subject': 'پیگیری مالک: ${owner['name']}',
                'type': 'تماس',
                'person': 'مالک',
                'personName': owner['name'],
                'phone': owner['phone'],
              }),
            ),
            ]),
          ),
        );
      },
    );
  }

  Widget settingsPage() => ListView(padding: const EdgeInsets.all(16), children: [
    Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Row(children: [Icon(Icons.backup, color: brand), SizedBox(width: 8), Text('نسخه پشتیبان و بازیابی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16))]),
      const SizedBox(height: 8),
      const Text('پس از ذخیره تغییرات، یک نسخه روزانه داخل حافظه خصوصی همین گوشی به‌روزرسانی می‌شود. برای نگهداری در Google Drive، فایل خروجی را ذخیره کن و محل Drive را در پنجره انتخاب فایل برگزین.'),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton.icon(onPressed: exportBackup, icon: const Icon(Icons.save_alt), label: const Text('ساخت و ذخیره پشتیبان')),
        OutlinedButton.icon(onPressed: importBackup, icon: const Icon(Icons.restore), label: const Text('بازیابی نسخه پشتیبان')),
      ]),
    ]))),
    const SizedBox(height: 10),
    Card(child: ValueListenableBuilder<bool>(
      valueListenable: darkMode,
      builder: (_, isDark, __) => SwitchListTile(
        secondary: Icon(isDark ? Icons.dark_mode : Icons.light_mode, color: brand),
        title: const Text('حالت تاریک و روشن'),
        subtitle: Text(isDark ? 'حالت تاریک فعال است' : 'حالت روشن فعال است'),
        value: isDark,
        onChanged: (_) => toggleTheme(),
      ),
    )),
    const SizedBox(height: 10),
    const Card(child: ListTile(
      leading: Icon(Icons.info_outline, color: brand),
      title: Text('دستیار هوشمند تاج محل'),
      subtitle: Text('نسخه خصوصی اندروید | طراح و پیاده‌ساز: هاشم اسماعیلی'),
    )),
  ]);

  Widget _reportMetric(String title, int value, VoidCallback onTap) => Material(
    color: brand.withOpacity(.10),
    borderRadius: BorderRadius.circular(10),
    child: InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$title: $value', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          const SizedBox(width: 5),
          const Icon(Icons.open_in_new, size: 13),
        ]),
      ),
    ),
  );

  Widget metric(String title, int n, IconData icon) => Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(children: [
    Icon(icon, color: brand), const SizedBox(height: 6), Text(n.toString(), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)), Text(title),
  ])));

  Widget records(String kind, List<Map<String, dynamic>> list) {
    if (list.isEmpty && kind != 'فایل' && kind != 'پیگیری') return Center(child: Text('هنوز موردی ثبت نشده است.'));
    var ordered = List<Map<String, dynamic>>.from(list);
    if (kind == 'فایل') {
      ordered = ordered.where((r) => (r['archived'] == true) == showArchivedFiles).toList();
      final q = fileSearch.trim().toLowerCase();
      ordered = ordered.where((r) {
        final hay = r.values.map((v) => v?.toString() ?? '').join(' ').toLowerCase();
        if (q.isNotEmpty && !hay.contains(q)) return false;
        if (fileNeighborhood != 'همه محله‌ها') {
          final fullAddress = mergeFileAddress(r['address'], r['addressDetails']);
          final normalizedAddress = _normalizeAreaName(fullAddress);
          final normalizedFilter = _normalizeAreaName(fileNeighborhood);
          final aliases = <String, List<String>>{
            'شهرک هما': ['شهرک هما', 'هما'],
            'چهار دیواری': ['چهار دیواری', 'چهاردیواری'],
            'جنت‌آباد مرکزی': ['جنت‌آباد مرکزی', 'جنتاباد مرکزی'],
            'جنت‌آباد جنوبی': ['جنت‌آباد جنوبی', 'جنتاباد جنوبی'],
            'جنت‌آباد شمالی': ['جنت‌آباد شمالی', 'جنتاباد شمالی'],
            'سازمان برنامه شمالی': ['سازمان برنامه شمالی'],
          };
          final candidates = aliases[fileNeighborhood] ?? [fileNeighborhood];
          if (!candidates.any((name) => normalizedAddress.contains(_normalizeAreaName(name)))) return false;
        }
        if (fileBedrooms != 'همه خواب‌ها' && (r['bedrooms'] ?? '').toString() != fileBedrooms) return false;
        final area = _areaValue(r['area']);
        final price = money(r['price']);
        if (fileMinArea.isNotEmpty && area < _areaValue(fileMinArea)) return false;
        if (fileMaxArea.isNotEmpty && area > _areaValue(fileMaxArea)) return false;
        if (fileMinPrice.isNotEmpty && price < money(fileMinPrice)) return false;
        if (fileMaxPrice.isNotEmpty && price > money(fileMaxPrice)) return false;
        if (fileFloor.isNotEmpty && (r['floor'] ?? '').toString() != fileFloor) return false;
        if (fileYear.isNotEmpty && (r['buildingAge'] ?? '').toString() != fileYear) return false;
        if (fileParking != 'همه' && (r['parking'] ?? '').toString() != fileParking) return false;
        if (fileElevator != 'همه' && (r['elevator'] ?? '').toString() != fileElevator) return false;
        if (fileStorage != 'همه' && (r['storage'] ?? '').toString() != fileStorage) return false;
        if (fileBalcony != 'همه' && (r['balcony'] ?? '').toString() != fileBalcony) return false;
        if (fileDateFilter != 'همه تاریخ‌ها') {
          final created = DateTime.tryParse(r['createdAt']?.toString() ?? '');
          if (created == null) return false;
          final days = tz.TZDateTime.now(tz.local).difference(tz.TZDateTime.from(created, tz.local)).inDays;
          if (fileDateFilter == 'امروز' && _tehranDayKey(created) != _tehranDayKey(DateTime.now())) return false;
          if (fileDateFilter == '۳ روز اخیر' && (days < 0 || days > 2)) return false;
          if (fileDateFilter == 'یک هفته اخیر' && (days < 0 || days > 6)) return false;
        }
        return true;
      }).toList();
      if (fileSort == 'ارزان‌ترین') ordered.sort((a,b) => money(a['price']).compareTo(money(b['price'])));
      else if (fileSort == 'گران‌ترین') ordered.sort((a,b) => money(b['price']).compareTo(money(a['price'])));
      else if (fileSort == 'بیشترین متراژ') ordered.sort((a,b) => _areaValue(b['area']).compareTo(_areaValue(a['area'])));
      else ordered.sort((a,b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    } else if (kind == 'پیگیری') {
      ordered = ordered.where((task) => (task['completed'] == true) == showTaskHistory).toList();
      ordered.sort((a,b) => ('${a['date'] ?? ''} ${a['time'] ?? ''}').compareTo('${b['date'] ?? ''} ${b['time'] ?? ''}'));
    }
    final hasFileHeader = kind == 'فایل';
    final hasTaskHeader = kind == 'پیگیری';
    final headerCount = hasFileHeader || hasTaskHeader ? 1 : 0;
    return ListView.builder(padding: const EdgeInsets.fromLTRB(10, 10, 10, 90), itemCount: ordered.length + headerCount + (headerCount == 1 && ordered.isEmpty ? 1 : 0), itemBuilder: (context, i) {
      if (hasFileHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('فایل‌های فعال'), icon: Icon(Icons.apartment)),
              ButtonSegment<bool>(value: true, label: Text('بایگانی'), icon: Icon(Icons.archive_outlined)),
            ],
            selected: <bool>{showArchivedFiles},
            onSelectionChanged: (value) => setState(() => showArchivedFiles = value.first),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: TextField(controller: fileSearchController, decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'جست‌وجوی مالک، شماره، محله یا مشخصات'), onChanged: (v) { setState(() => fileSearch = v); _saveFileFilters(); })),
            const SizedBox(width: 8),
            IconButton.filledTonal(tooltip: 'فیلترهای فایل', onPressed: _showFileFilters, icon: const Icon(Icons.filter_list)),
          ]),
        ]),
      );
      if (hasTaskHeader && i == 0) return Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
        child: Column(children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('پیگیری‌های پیش‌رو'), icon: Icon(Icons.pending_actions)),
              ButtonSegment<bool>(value: true, label: Text('سوابق انجام‌شده'), icon: Icon(Icons.check_circle_outline)),
            ],
            selected: <bool>{showTaskHistory},
            onSelectionChanged: (value) => setState(() => showTaskHistory = value.first),
          ),
          const SizedBox(height: 8),
          Align(alignment: Alignment.centerRight, child: OutlinedButton.icon(
            onPressed: showDailyLogs,
            icon: const Icon(Icons.menu_book_outlined),
            label: Text('دفتر گزارش روزانه (${dailyLogs.where((log) => !['مشتری', 'فایل'].contains(log['category'])).length})'),
          )),
        ]),
      );
      final recordIndex = i - headerCount;
      if (headerCount == 1 && ordered.isEmpty) return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(hasFileHeader
          ? (showArchivedFiles ? 'فایل بایگانی‌شده‌ای پیدا نشد.' : 'فایلی با این فیلترها پیدا نشد.')
          : showTaskHistory ? 'هنوز پیگیری انجام‌شده‌ای در سوابق نیست.' : 'پیگیری پیش‌رو ثبت نشده است.')),
      );
      final r = ordered[recordIndex];
      final originalIndex = list.indexOf(r);
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? ((r['name'] ?? '').toString().trim().isEmpty ? 'مشتری جدید' : r['name'].toString()) : (r['subject'] ?? 'پیگیری').toString();
      final String details = kind == 'فایل'
        ? fileCardAmenities(r)
        : kind == 'مشتری'
          ? [(r['isDraft'] == true ? 'پیش‌نویس خودکار از مخاطبین گوشی' : 'درجه: ${r['grade'] ?? 'خاکستری'}'), if (r['isDraft'] != true) 'بودجه: ${r['budget'] ?? '-'}', 'تماس: ${r['phone'] ?? '-'}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}'].join('\n')
          : ['نوع: ${r['type'] ?? '-'} | ${r['person'] ?? ''} ${r['personName'] ?? ''}', '${r['date'] ?? ''} ${r['time'] ?? ''}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}', '${r['description'] ?? '-'}'].join('\n');
      final clientGrade = (r['grade'] ?? 'خاکستری').toString();
      final address = mergeFileAddress(r['address'], r['addressDetails']);
      final neighborhoodLabel = fileNeighborhoodLabel(address);
      final cardTint = kind == 'مشتری'
        ? (clientGrade == 'طلایی' ? const Color(0xFFFFF0C2) : clientGrade == 'قرمز' ? const Color(0xFFFBE0E0) : clientGrade == 'زرد' ? const Color(0xFFFFF8D8) : const Color(0xFFE9ECEF))
        : kind == 'فایل'
            ? fileCardColor(address)
            : null;
      // Keep category colors fixed in light/dark mode and choose readable ink by contrast.
      // Purple and green use white text; gold and pale customer grades use deep charcoal.
      final cardTextColor = cardTint == null
          ? Theme.of(context).colorScheme.onSurface
          : (cardTint.computeLuminance() < 0.40
              ? Colors.white
              : const Color(0xFF241D12));
      return Card(
        color: cardTint,
        margin: const EdgeInsets.only(bottom: 6),
        child: InkWell(onTap: () => openRecordPreview(kind, r, originalIndex), child: Padding(padding: EdgeInsets.all(kind == 'فایل' ? 8 : 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (kind == 'پیگیری') Checkbox(
            value: r['completed'] == true,
            onChanged: (v) async {
              if (v == true) {
                await _completeDueTask(r);
              } else {
                setState(() {
                  r['completed'] = false;
                  r.remove('completedAt');
                });
                await persist();
              }
            },
          ),
          if (kind == 'مشتری')
            CircleAvatar(radius: 34, backgroundColor: r['gender'] == 'خانم' ? const Color(0xFFF6DCE8) : const Color(0xFFD9EAF8), child: Icon(r['gender'] == 'خانم' ? Icons.face_3_rounded : Icons.face_6_rounded, size: 38, color: r['gender'] == 'خانم' ? const Color(0xFFB84F83) : const Color(0xFF3976A8))),
          if (kind == 'فایل') const SizedBox(width: 2),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (kind == 'فایل' && neighborhoodLabel.isNotEmpty)
              Align(alignment: Alignment.centerRight, child: Container(
                margin: const EdgeInsets.only(bottom: 3),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xEFFFFFFF), borderRadius: BorderRadius.circular(30)),
                child: Text(neighborhoodLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFF171717), fontSize: 10.5, fontWeight: FontWeight.w600)),
              )),
            Text(title, style: TextStyle(fontWeight: FontWeight.bold, fontSize: kind == 'فایل' ? 13.5 : 15, color: cardTextColor)),
            SizedBox(height: kind == 'فایل' ? 2 : 5),
            Text(details, style: TextStyle(fontSize: kind == 'فایل' ? 11 : 12.5, height: kind == 'فایل' ? 1.28 : 1.5, color: cardTextColor)),
            if (kind == 'فایل') ...[
              const SizedBox(height: 3),
              Text('قیمت کل: ${r['price'] ?? '-'} تومان',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cardTextColor)),
              if ((r['pricePerMeter'] ?? '').toString().trim().isNotEmpty)
                Text('متری ${r['pricePerMeter']} تومان',
                  style: TextStyle(fontSize: 10.5, color: cardTextColor)),
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = fileClients(r);
                  showMatches('مشتری‌های منطبق با این فایل', matches, false);
                },
                icon: const Icon(Icons.people_outline, size: 17),
                label: Text('${fileClients(r).length} مشتری منطبق - نمایش فهرست'),
              )),
            ],
            if (kind == 'مشتری')
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () {
                  final matches = clientFiles(r);
                  showMatches('فایل‌های منطبق با ${r['name'] ?? 'مشتری'}', matches, true);
                },
                icon: const Icon(Icons.apartment, size: 17),
                label: Text('${clientFiles(r).length} فایل منطبق - نمایش فهرست'),
              )),

            if (kind != 'فایل' && (r['phone'] ?? '').toString().trim().isNotEmpty)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () => _callPhone(r['phone'].toString()), icon: const Icon(Icons.call, size: 17), label: const Text('تماس مستقیم'))),
            Row(children: [
              const Spacer(),
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'edit') edit(kind, old: r, index: originalIndex);
                  if (v == 'tomorrow') moveTaskToTomorrow(r);
                  if (v == 'restore') restoreArchivedFile(r);
                  if (v == 'delete') remove(kind, originalIndex);
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('ویرایش')),
                  if (kind == 'فایل' && r['archived'] == true)
                    const PopupMenuItem(value: 'restore', child: Text('بازگرداندن به فایل‌های فعال')),
                  if (kind == 'پیگیری' && r['completed'] != true)
                    const PopupMenuItem(value: 'tomorrow', child: Text('انتقال به فردا')),
                  const PopupMenuItem(value: 'delete', child: Text('حذف')),
                ],
              )
            ])
          ]))
        ]))),
      );
    });
  }

  String _toman(int value) {
    final raw = value.toString();
    final buffer = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      if (i > 0 && (raw.length - i) % 3 == 0) buffer.write(',');
      buffer.write(raw[i]);
    }
    return buffer.toString();
  }

  Future<void> createImmediateFollowUp(Map<String, dynamic> customer) async {
    final now = tz.TZDateTime.now(tz.local);
    final jalali = Jalali.fromDateTime(now);
    final dateKey = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
    final timeKey = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final name = (customer['name'] ?? 'مشتری').toString().trim();
    final task = <String, dynamic>{
      'recordId': DateTime.now().microsecondsSinceEpoch.toString(),
      'createdAt': DateTime.now().toIso8601String(),
      'subject': 'پیگیری فوری: $name',
      'type': 'تماس',
      'person': 'مشتری',
      'personName': name,
      'phone': (customer['phone'] ?? '').toString(),
      'date': dateKey,
      'time': '',
      'description': 'پیگیری فوری ثبت شد؛ همین حالا با مشتری تماس بگیر.',
      'completed': false,
    };
    setState(() {
      tasks.insert(0, task);
      tab = 4;
      showTaskHistory = false;
    });
    await persist();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('پیگیری فوری به فهرست کارهای امروز اضافه شد.'),
      ));
    }
  }

  Future<void> openRecordPreview(String kind, Map<String, dynamic> record, int index) async {
    final editRequested = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => RecordPreviewPage(kind: kind, record: record, onCall: _callPhone)),
    );
    if (editRequested == true && mounted) {
      edit(kind, old: record, index: index);
    }
  }

  void showMatches(String title, List<Map<String, dynamic>> matches, bool showFile) {
    showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => SafeArea(child: SizedBox(height: MediaQuery.of(context).size.height * .65, child: Column(children: [
      Padding(padding: const EdgeInsets.all(16), child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
      Expanded(child: matches.isEmpty ? const Center(child: Text('مورد متناسبی پیدا نشد.')) : ListView(children: matches.map((m) => ListTile(
        leading: Icon(showFile ? Icons.apartment : Icons.person_outline, color: brand),
        title: Text(showFile ? ((m['area'] ?? '-') .toString() + ' متر | ' + (m['bedrooms'] ?? '-') .toString() + ' خواب | طبقه ' + (m['floor'] ?? '-').toString()) : (m['name'] ?? 'مشتری').toString()),
        subtitle: Text((showFile ? 'قیمت: ' + (m['price'] ?? '-') .toString() + ' | مالک: ' + (m['owner'] ?? '-') .toString() + ' | تماس: ' + (m['ownerPhone'] ?? '-') .toString() : 'بودجه: ' + (m['budget'] ?? '-') .toString() + ' | تماس: ' + (m['phone'] ?? '-') .toString())),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (showFile && (m['ownerPhone'] ?? '').toString().trim().isNotEmpty)
            IconButton(tooltip: 'تماس با مالک', icon: const Icon(Icons.call, color: brand), onPressed: () => _callPhone(m['ownerPhone'].toString())),
          const Icon(Icons.chevron_left),
        ]),
        onTap: () {
          // Keep the matched-results sheet underneath the preview. Android
          // Back then returns to the same matched list instead of exiting it.
          final source = showFile ? files : clients;
          final idx = source.indexOf(m);
          if (idx >= 0) openRecordPreview(showFile ? 'فایل' : 'مشتری', m, idx);
        },
      )).toList())),
    ]))));
  }
}

const customerPreferredVoiceAreas = <String>[
  'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
  'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
  'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
  'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق','فردوس',
  'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری','سردار جنگل',
  'میرزابابایی','شهرک نفت','شهرک هما','هما','باغ فیض','جنت‌آباد','جنت آباد',
  'پونک','همیلا','گیشا','شهران','اباذر','کمالی','بنفشه',
];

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
  bool listening = false;
  bool speechInitialized = false;
  bool draftFinalized = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';
  final TextEditingController voiceTranscriptController = TextEditingController();
  final Set<String> voiceLockedFields = <String>{};
  final Set<String> voiceTransferredFields = <String>{};
  final Map<String, String> voiceFieldValues = <String, String>{};
  String sourceText = '';

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','facade','price','pricePerMeter','source','address','parking','elevator','storage','balcony','renovation','features','owner','ownerPhone']
    : widget.kind == 'مشتری'
      ? ['name','gender','phone','budget','preferredArea','request','grade','notes']
      : ['subject','type','person','personName','phone','date','time','priority','description','result'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحد در هر طبقه','buildingAge':'سن بنا','facade':'نوع نمای ساختمان','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','source':'محل فایل‌یابی / منبع استخراج فایل','deposit':'توضیحات قیمت',
    'address':'محدوده / آدرس کامل','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','renovation':'وضعیت بازسازی','features':'توضیحات تکمیلی',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام و نام خانوادگی مشتری','gender':'جنسیت مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','grade':'درجه مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'type':'نوع پیگیری','personName':'نام مشتری یا مالک','date':'تاریخ پیگیری','time':'ساعت پیگیری','priority':'اولویت پیگیری','description':'شرح پیگیری','result':'نتیجه پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) { c[k] = TextEditingController(text: widget.old?[k]?.toString() ?? ''); }
    sourceText = (widget.old?['sourceText'] ?? widget.old?['voiceTranscript'] ?? '').toString();
    if (widget.kind == 'پیگیری' && widget.old == null) c['priority']?.text = 'عادی';
    if (widget.kind == 'فایل') {
      c['area']?.addListener(_recalculatePricePerMeter);
      c['price']?.addListener(_recalculatePricePerMeter);
      _recalculatePricePerMeter();
    }
    if (widget.kind == 'فایل' && widget.old != null) {
      c['address']?.text = mergeFileAddress(widget.old?['address'], widget.old?['addressDetails']);
    }
    media.addAll(List<String>.from(widget.old?['media'] ?? []));
    if (widget.old == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => offerDraftRestore());
    }
  }

  String get draftKey => 'taj_draft_${widget.kind}_${widget.old?['createdAt'] ?? 'new'}';

  void _recalculatePricePerMeter() {
    if (widget.kind != 'فایل') return;
    final areaText = (c['area']?.text ?? '').replaceAll('٫', '.');
    final area = double.tryParse(areaText.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
    final totalPrice = money(c['price']?.text);
    final target = c['pricePerMeter'];
    if (target == null) return;
    final calculated = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    if (target.text != calculated) target.text = calculated;
  }

  Future<void> offerDraftRestore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(draftKey);
    if (raw == null || raw.isEmpty || !mounted) return;
    var hasContent = false;
    try {
      final draft = jsonDecode(raw) as Map<String, dynamic>;
      hasContent = keys.any((key) => (draft[key] ?? '').toString().trim().isNotEmpty) ||
          (draft['voiceTranscript'] ?? '').toString().trim().isNotEmpty ||
          (draft['media'] is List && (draft['media'] as List).isNotEmpty);
    } catch (error) {
      debugPrint('Taj Mahal draft validation failed: $error');
      await prefs.remove(draftKey);
      return;
    }
    if (!hasContent) {
      await prefs.remove(draftKey);
      return;
    }
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('پیش‌نویس قبلی پیدا شد'),
        content: const Text('می‌خواهی اطلاعات ثبت‌نشده قبلی را ادامه بدهی یا فرم کاملاً خالی باز شود؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('فرم خالی')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('ادامه پیش‌نویس')),
        ],
      ),
    );
    if (!mounted) return;
    if (resume == true) {
      await restoreDraft();
    } else {
      await prefs.remove(draftKey);
    }
  }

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
      voiceTranscriptController.text = (d['voiceTranscript'] ?? '').toString();
      voiceBase = voiceTranscriptController.text;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  void scheduleDraftSave() {
    if (draftFinalized) return;
    draftTimer?.cancel();
    draftTimer = Timer(const Duration(milliseconds: 450), _saveDraft);
  }

  Future<void> _saveDraft() async {
    if (draftFinalized) return;
    final p = await SharedPreferences.getInstance();
    if (draftFinalized) return;
    final d = <String, dynamic>{
      for (final k in keys) k: c[k]?.text ?? '',
      if (widget.kind != 'مشتری') 'voiceTranscript': voiceTranscriptController.text,
      'media': media,
    };
    await p.setString(draftKey, jsonEncode(d));
  }

  @override
  void dispose() {
    for (final x in c.values) { x.dispose(); }
    voiceTranscriptController.dispose();
    speech.stop();
    super.dispose();
  }

  // Persist the complete accumulated speech before parsing structured fields.
  // Android may omit a final onResult callback on manual stop or auto shutdown.
  void _persistCompleteVoiceText(String value) {
    final combined = value.trim();
    if (combined.isEmpty) return;
    if (widget.kind == 'مشتری') {
      // Keep the complete customer dictation in Notes only. Structured fields
      // such as budget, preferred area and request are populated separately.
      final field = c['notes'];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    } else {
      if (widget.kind == 'فایل') {
        sourceText = combined;
        final parsed = parseFileListing(combined);
        for (final entry in parsed.entries) {
          final field = c[entry.key];
          if (field != null && field.text.trim().isEmpty) field.text = entry.value;
        }
      }
      voiceTranscriptController.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
      final targetKey = widget.kind == 'فایل' ? 'features' : 'description';
      final field = c[targetKey];
      if (field != null) {
        field.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: combined.length),
        );
      }
    }
    scheduleDraftSave();
  }

  Future<void> voiceInput() async {
    if (listening) {
      await speech.stop();
      // Some Android speech services do not emit a finalResult when the user
      // manually stops the microphone. Parse the accumulated transcript here
      // as a final pass so location fields are populated reliably.
      final finalTranscript = [voiceBase, recognized]
          .where((part) => part.trim().isNotEmpty)
          .join(' ')
          .trim();
      if (finalTranscript.isNotEmpty) {
        _persistCompleteVoiceText(finalTranscript);
        parseVoice(finalTranscript, finalChunk: true);
      }
      if (mounted) setState(() => listening = false);
      return;
    }
    voiceTarget = widget.kind == 'فایل' ? 'features' : widget.kind == 'مشتری' ? 'request' : 'description';
    voiceBase = widget.kind == 'مشتری'
        ? ((c['notes']?.text.trim().isNotEmpty == true) ? c['notes']!.text.trim() : (c['request']?.text.trim() ?? ''))
        : widget.kind == 'پیگیری'
            ? (c['description']?.text.trim() ?? '')
            : (voiceTranscriptController.text.trim().isNotEmpty
                ? voiceTranscriptController.text.trim()
                : (c['features']?.text.trim() ?? ''));
    recognized = '';
    voiceTransferredFields.clear();
    try {
      if (!speechInitialized) {
        final ok = await speech.initialize(
          onStatus: (status) {
            if (status == 'done' || status == 'notListening') {
              Future.delayed(const Duration(milliseconds: 450), () {
                if (!mounted || !listening) return;
                final finalTranscript = [voiceBase, recognized]
                    .where((part) => part.trim().isNotEmpty)
                    .join(' ')
                    .trim();
                if (finalTranscript.isNotEmpty) {
                  _persistCompleteVoiceText(finalTranscript);
                  parseVoice(finalTranscript, finalChunk: true);
                }
                recognized = '';
                if (mounted) setState(() => listening = false);
              });
            }
          },
          onError: (error) {
            final finalTranscript = [voiceBase, recognized]
                .where((part) => part.trim().isNotEmpty)
                .join(' ')
                .trim();
            if (finalTranscript.isNotEmpty) {
              _persistCompleteVoiceText(finalTranscript);
              parseVoice(finalTranscript, finalChunk: true);
            }
            recognized = '';
            if (mounted) {
              setState(() => listening = false);
              final code = error.errorMsg.toLowerCase();
              final message = code.contains('no_match') || code.contains('no-match')
                  ? 'صدای واضحی تشخیص داده نشد؛ متن‌های قبلی حفظ شدند. کمی نزدیک‌تر و شمرده‌تر صحبت کن.'
                  : 'تشخیص صدا با خطا روبه‌رو شد؛ متن‌های قبلی حفظ شدند. دوباره تلاش کن. ($code)';
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
            }
          },
        );
        if (!ok) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تشخیص گفتار فعال نیست یا مجوز میکروفون داده نشده است.')));
          return;
        }
        speechInitialized = true;
      }
      final locales = await speech.locales();
      String? persianLocaleId;
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase().replaceAll('-', '_');
        if (id == 'fa' || id.startsWith('fa_')) {
          persianLocaleId = locale.localeId;
          break;
        }
      }
      final systemLocale = persianLocaleId == null ? await speech.systemLocale() : null;
      final systemId = systemLocale?.localeId.toLowerCase().replaceAll('-', '_') ?? '';
      final localeId = persianLocaleId ??
          ((systemId == 'fa' || systemId.startsWith('fa_')) ? systemLocale!.localeId : null);
      if (localeId == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('زبان فارسی در سرویس تشخیص گفتار گوشی فعال نیست. زبان فارسی را در تنظیمات تایپ صوتی یا Google Speech Services فعال کن.'),
            duration: Duration(seconds: 5),
          ));
        }
        return;
      }
      setState(() => listening = true);
      await speech.listen(
        localeId: localeId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          final chunk = result.recognizedWords.trim();
          if (result.finalResult) {
            if (chunk.isNotEmpty) {
              voiceBase = [voiceBase, chunk].where((x) => x.trim().isNotEmpty).join(' ');
              // Parse the entire accumulated session, not only the latest
              // speech-engine final segment. This preserves every area spoken
              // across pauses and separate recognition results.
              parseVoice(voiceBase, finalChunk: true);
            }
            recognized = '';
          } else {
            // Transfer complete field phrases while the user is still speaking.
            // Number-only partial hypotheses (for example "7" before "74 متر")
            // do not match because every numeric field requires its unit/label.
            recognized = result.recognizedWords;
            if (chunk.isNotEmpty) parseVoice(chunk);
          }
          final combined = [voiceBase, recognized].where((x) => x.trim().isNotEmpty).join(' ');
          _persistCompleteVoiceText(combined);
          // Voice-filled fields stay protected from subsequent speech but remain
          // editable manually in their respective text fields.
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

  // A field filled by voice is protected from later voice chunks, but stays
  // editable in its TextField. Manually entered values are never overwritten.
  void _setVoiceField(String key, String value, {bool append = false}) {
    final controller = c[key];
    final clean = value.trim();
    if (controller == null || clean.isEmpty) return;
    final current = controller.text.trim();
    // Only location fields may accumulate multiple spoken areas. All other
    // populated fields remain protected from later voice commands.
    String next;
    if (append && (key == 'address' || key == 'preferredArea')) {
      final currentNormalized = _normalizeAreaName(current);
      final incomingNormalized = _normalizeAreaName(clean);
      if (currentNormalized.contains(incomingNormalized)) return;
      if (current.isNotEmpty && incomingNormalized.contains(currentNormalized)) {
        next = clean;
      } else {
        next = current.isEmpty ? clean : '$current، $clean';
      }
    } else {
      if (current.isNotEmpty) return;
      next = clean;
    }
    if (next == current) return;
    controller.text = next;
    voiceLockedFields.add(key);
    voiceTransferredFields.add(key);
    voiceFieldValues[key] = next;
    scheduleDraftSave();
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
    for (final token in text.replaceAll('و', ' ').split(RegExp(r'\s+'))) {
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

  String _amountFromSpeech(String text) {
    // A plain property number (e.g. "۸۵ متر، دو خواب") is not a price.
    // Require explicit monetary context before converting speech to a price.
    final hasMoneyContext = RegExp(
      r'(?:میلیارد|میلیون|هزار|تومان|قیمت|متری|هر\s*متر)',
    ).hasMatch(text);
    if (!hasMoneyContext) return '';
    final parsed = spokenAmountToman(text);
    if (parsed > 0) return parsed.toString();
    final t = _digits(text).replaceAll(',', '').replaceAll('٬', '');
    final m = RegExp(r'(?:قیمت|متری|هر متر)\s*([0-9]{5,})').firstMatch(t);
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

  String parseVoice(String s, {bool finalChunk = false}) {
    final text = _digits(s);
    void match(String key, String pattern) {
      final m = RegExp(pattern).firstMatch(text);
      if (m != null) _setVoiceField(key, m.group(1) ?? '');
    }
    if (widget.kind == 'فایل') {
      // تشخیص خودکار منبع فایل از گفتار؛ عبارت‌های رایج و نام پلتفرم‌ها پوشش داده می‌شوند.
      final sourceRules = <String, List<String>>{
        'دیوار': ['دیوار','از دیوار','توی دیوار','داخل دیوار'],
        'کانال تلگرام': ['کانال تلگرام','تلگرام','از تلگرام','کانال'],
        'بله': ['نرم افزار بله','نرم‌افزار بله','اپلیکیشن بله','برنامه بله','از بله','توی بله'],
        'سایت یا نرم‌افزار بله': ['سایت بله','وب سایت بله','وب‌سایت بله'],
        'سایت کاشانو': ['کاشانو','سایت کاشانو','از کاشانو'],
        'املاک پلاس': ['املاک پلاس','املاک‌پلاس','از املاک پلاس'],
        'همکار': ['همکار','از همکار','فایل همکار'],
        'فایل دفتر': ['فایل دفتر','از فایل دفتر','دفتر فایل'],
      };
      for (final entry in sourceRules.entries) {
        if (entry.value.any((phrase) => text.contains(phrase))) {
          _setVoiceField('source', entry.key);
          break;
        }
      }
      const numberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد|اول|اولین|دوم|سوم|چهارم|پنجم|ششم|هفتم|هشتم|نهم|دهم)';
      final numberToken = '([0-9]+|$numberWords(?:\\s+و\\s+$numberWords)?)';
      const numberValues = <String, int>{
        'یک':1,'یه':1,'دو':2,'سه':3,'چهار':4,'پنج':5,'شش':6,'شیش':6,'هفت':7,'هشت':8,'نه':9,
        'ده':10,'یازده':11,'دوازده':12,'سیزده':13,'چهارده':14,'پانزده':15,'شانزده':16,
        'هفده':17,'هجده':18,'هیجده':18,'نوزده':19,'بیست':20,'سی':30,'چهل':40,'پنجاه':50,
        'شصت':60,'هفتاد':70,'هشتاد':80,'نود':90,'صد':100,'دویست':200,'سیصد':300,
        'چهارصد':400,'پانصد':500,'ششصد':600,'هفتصد':700,'هشتصد':800,'نهصد':900,
        'اول':1,'اولین':1,'دوم':2,'سوم':3,'چهارم':4,'پنجم':5,'ششم':6,'هفتم':7,'هشتم':8,'نهم':9,'دهم':10,
      };
      int spokenNumber(String value) {
        final numeric = int.tryParse(value);
        if (numeric != null) return numeric;
        return value.split(RegExp(r'\s+و\s+|\s+')).fold<int>(0, (sum, token) => sum + (numberValues[token] ?? 0));
      }
      void matchNumber(String key, String suffix, {String? prefix}) {
        final pattern = prefix == null ? '$numberToken\\s*$suffix' : '$prefix\\s*$numberToken';
        final found = RegExp(pattern).firstMatch(text);
        if (found != null && c[key] != null) {
          _setVoiceField(key, spokenNumber(found.group(1)! ).toString());
        }
      }
      matchNumber('area', 'متر');
      matchNumber('bedrooms', r'خواب(?:ه)?');
      matchNumber('floor', '', prefix: 'طبقه');
      matchNumber('buildingFloors', r'طبقه(?:\s*ساختمان|\s*کل)?');
      matchNumber('unitCount', 'واحد');
      matchNumber('buildingAge', r'سال(?:ه)?');
      final facade = RegExp(r'(سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر)').firstMatch(s);
      if (facade != null) {
        final value = facade.group(1)!.replaceAll(RegExp(r'\s+'), ' ').trim();
        _setVoiceField('facade', value.contains('مرمر') ? 'مرمر' : value);
      }
      match('ownerPhone', r'(09[0-9]{9})');
      final price = _amountFromSpeech(text);
      final perMeter = RegExp(r'متری|هر متر').hasMatch(text);
      if (price.isNotEmpty) {
        final n = int.tryParse(price) ?? 0;
        if (n > 0) {
          if (perMeter) {
            _setVoiceField('pricePerMeter', _toman(n));
            final area = int.tryParse(c['area']?.text ?? '') ?? 0;
            if (area > 0) _setVoiceField('price', _toman(n * area));
          } else {
            _setVoiceField('price', _toman(n));
          }
        }
      }
      final owner = RegExp(r'(?:مالک|به نام آقای|آقای)\s*([آ-یءئ\u200c ]{2,30})').firstMatch(s);
      if (owner != null) {
        _setVoiceField('owner', owner.group(1)!.trim());
      }
      if (s.contains('فول امکانات') || s.contains('تمام امکانات')) {
        for (final k in ['parking','elevator','storage','balcony']) { _setVoiceField(k, 'دارد'); }
      }
      for (final entry in {'parking':'پارکینگ','elevator':'آسانسور','storage':'انباری','balcony':'بالکن'}.entries) {
        if (s.contains(entry.value + ' ندارد') || s.contains('بدون ' + entry.value)) { _setVoiceField(entry.key, 'ندارد'); }
        else if (s.contains(entry.value + ' دارد') || s.contains('دارای ' + entry.value)) { _setVoiceField(entry.key, 'دارد'); }
      }
      for (final entry in {'renovation':['بازسازی کامل','فول بازسازی','بازسازی شده','بازسازی'],'direction':['جنوبی','شمالی','شرقی','غربی']}.entries) {
        final found = entry.value.where((v) => s.contains(v)).toList();
        if (found.isNotEmpty) _setVoiceField(entry.key, found.first);
      }
      {
        // Normalize Persian/Arabic letter variants and spacing before matching locations.
        final addressSpeech = s
            .replaceAll('ي', 'ی').replaceAll('ك', 'ک')
            .replaceAll('ۀ', 'ه').replaceAll('ة', 'ه')
            .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ').trim();
        // Parse addresses on partial and final results; Android speech engines
        // may stop without returning a final recognition callback.
        const places = [
          'سازمان برنامه شمالی','سازمان برنامه جنوبی','جنت‌آباد شمالی','جنت آباد شمالی',
          'جنت‌آباد جنوبی','جنت آباد جنوبی','جنت‌آباد مرکزی','جنت آباد مرکزی',
          'شهرک غرب','سعادت‌آباد','سعادت آباد','مرزداران','ستارخان','صادقیه',
          'تهرانسر','اکباتان','شهر زیبا','بلوار فردوس','فردوس غرب','فردوس شرق',
          'اشرفی اصفهانی','سازمان برنامه','چهار دیواری','چهاردیواری',
          'سردار جنگل','میرزابابایی','شهرک هما','شهرک نفت','باغ فیض',
          'جنت‌آباد','جنت آباد','همیلا','پونک','گیشا','شهران','اباذر',
          'کمالی','بنفشه'
        ];
        void addAddress(String raw) {
          var value = raw.trim();
          value = value.replaceFirst(RegExp(r'^(?:در|محدوده(?: آدرس| درخواستی| مورد نظر| ملک| فایل)?|محله|آدرس(?: کامل)?|واقع در|لوکیشن(?: ملک| فایل| آدرس)?|موقعیت(?: ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*'), '');
          value = value.replaceFirst(RegExp(r'^ملک\s+'), '');
          value = value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '');
          value = value.replaceFirst(RegExp(r'[،؛,:：\s]+$'), '');
          if (value.isEmpty || value.length < 3) return;
          _setVoiceField('address', value, append: true);
        }
        String cleanAddressTail(String raw) {
          var value = raw.trim();
          final stop = RegExp(
            r'(?:[0-9]+\s*متر|[0-9]+\s*خواب|طبقه\s*[0-9]+|[0-9]+\s*واحد|قیمت|بودجه|میلیارد|میلیون|فول امکانات|تمام امکانات|پارکینگ|آسانسور|انباری|بالکن|سن بنا|بازسازی|مالک|شماره تماس|متراژ|متری|تعداد خواب|قیمت کل|قیمت هر متر)'
          ).firstMatch(value);
          if (stop != null) value = value.substring(0, stop.start);
          return value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '')
              .replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
        }

        // First capture explicitly spoken address/location phrases, including
        // streets, alleys and building details not present in the known-area list.
        final explicitAddresses = RegExp(
          r'(?:آدرس(?: کامل| اصلی| ملک| کاری)?|محدوده(?: آدرس(?: کامل| ملک)?| درخواستی| مورد نظر| ملک| فایل)?|محله|واقع در|لوکیشن(?: اصلی| ملک| فایل| آدرس)?|موقعیت(?: اصلی| ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*([^.!؟\n]+)'
        ).allMatches(addressSpeech);
        for (final match in explicitAddresses) {
          addAddress(cleanAddressTail(match.group(1) ?? ''));
        }

        // Also recognize known neighborhoods even when the speaker does not
        // introduce them with the word "address" or "location".
        final placeHits = <MapEntry<int, String>>[];
        for (final place in places) {
          var from = 0;
          while (from < addressSpeech.length) {
            final at = addressSpeech.indexOf(place, from);
            if (at < 0) break;
            if (!placeHits.any((hit) => hit.key == at)) {
              placeHits.add(MapEntry(at, place));
            }
            from = at + place.length;
          }
        }
        placeHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < placeHits.length; i++) {
          final hit = placeHits[i];
          final end = i + 1 < placeHits.length ? placeHits[i + 1].key : addressSpeech.length;
          final tail = cleanAddressTail(
            addressSpeech.substring((hit.key + hit.value.length).clamp(0, end).toInt(), end)
          );
          addAddress(tail.isEmpty ? hit.value : '${hit.value}، $tail');
        }
      }
    } else if (widget.kind == 'مشتری') {
      final phone = RegExp(r'(09[0-9]{9})').firstMatch(text);
      if (phone != null) _setVoiceField('phone', phone.group(1)!);
      // Prefer the shared money-phrase parser for customer budgets. It extracts
      // the amount even when the transcript continues with words such as
      // «خرید» or «تومان» (e.g. «سی و هشت میلیارد خرید»).
      final parsedBudget = parseMoneyPhraseToman(s) ?? spokenAmountToman(text);
      if (parsedBudget != null && parsedBudget > 0) {
        _setVoiceField('budget', _toman(parsedBudget));
      }
      // Extract minimum requested area into the structured Request field,
      // while preserving the original full dictation in Notes below.
      const areaNumberWords = r'(?:یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final minimumAreaMatch = RegExp(
        r'(?:حداقل(?:\\s*متراژ)?\\s*|از\\s*)?([0-9]+|' + areaNumberWords +
        r'(?:\\s+و\\s+' + areaNumberWords + r')?)\\s*متر\\s*(?:به\\s*بالا|و\\s*بیشتر|به\\s*بیشتر)?'
      ).firstMatch(text);
      if (minimumAreaMatch != null &&
          (RegExp(r'حداقل|به\\s*بالا|بیشتر').hasMatch(text))) {
        final rawArea = minimumAreaMatch.group(1)!.trim();
        final minimumArea = int.tryParse(rawArea) ?? _persianNumberWords(rawArea);
        if (minimumArea > 0) {
          _setVoiceField('request', 'حداقل متراژ: $minimumArea متر به بالا');
        }
      }
      if (s.contains('خانم')) _setVoiceField('gender', 'خانم');
      if (s.contains('آقای') || s.contains('اقای') || s.contains('آقا')) _setVoiceField('gender', 'آقا');
      if (finalChunk) {
        // Keep the full spoken customer location phrase, including multiple areas.
        final explicitArea = RegExp(
          r'(?:محدوده(?: درخواستی| درخواست| مورد نظر)?|لوکیشن(?: مشتری)?|موقعیت(?: مشتری)?)\s*(?:مشتری)?\s*[:：]?\s*([^.!؟\n]+)'
        ).firstMatch(s);
        if (explicitArea != null) {
          var requested = explicitArea.group(1)!.trim();
          final stop = RegExp(r'(?:بودجه|قیمت|تا سقف|خرید|فروش|آپارتمان|خانه|تلفن|شماره تماس|[0-9]+\s*متر|[0-9]+\s*خواب)').firstMatch(requested);
          if (stop != null) requested = requested.substring(0, stop.start).trim();
          requested = requested.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '').replaceFirst(RegExp(r'[،؛,:：\s]+$'), '').trim();
          if (requested.isNotEmpty) _setVoiceField('preferredArea', requested, append: true);
        }
        const areas = customerPreferredVoiceAreas;
        final areaHits = <MapEntry<int, String>>[];
        for (final area in areas) {
          var from = 0;
          while (from < s.length) {
            final at = s.indexOf(area, from);
            if (at < 0) break;
            if (!areaHits.any((hit) => hit.key == at)) areaHits.add(MapEntry(at, area));
            from = at + area.length;
          }
        }
        areaHits.sort((a, b) => a.key.compareTo(b.key));
        for (var i = 0; i < areaHits.length; i++) {
          final hit = areaHits[i];
          final end = i + 1 < areaHits.length ? areaHits[i + 1].key : s.length;
          var tail = s.substring((hit.key + hit.value.length).clamp(0, end)).trim();
          final stop = RegExp(r'(?:[0-9]+ *متر|[0-9]+ *خواب|قیمت|بودجه|میلیارد|میلیون|تلفن|شماره تماس|خرید|فروش|آپارتمان|خانه|تا سقف)').firstMatch(tail);
          if (stop != null) tail = tail.substring(0, stop.start).trim();
          tail = tail.replaceFirst(RegExp(r'^[،؛,:： ]+'), '').trim();
          tail = tail.replaceFirst(RegExp(r'[،؛,:： ]+$'), '').trim();
          final fullArea = tail.isEmpty ? hit.value : '${hit.value}، $tail';
          _setVoiceField('preferredArea', fullArea, append: true);
        }
      }
      final spokenGrade = customerGradeFromVoice(s);
      if (spokenGrade != null) _setVoiceField('grade', spokenGrade);
      // Wait for the final transcript so a partial first name cannot lock
      // the field before the surname arrives in the next speech chunk.
      if (finalChunk) {
        final name = extractSpokenFullName(s);
        if (name != null) _setVoiceField('name', name);
      }
    } else if (widget.kind == 'پیگیری') {
      match('phone', r'(09[0-9]{9})');
      if (s.contains('مالک')) _setVoiceField('person', 'مالک');
      else if (s.contains('مشتری')) _setVoiceField('person', 'مشتری');
      if (s.contains('بازدید')) _setVoiceField('type', 'بازدید');
      else if (s.contains('کارشناسی')) _setVoiceField('type', 'کارشناسی');
      else if (s.contains('مذاکره')) _setVoiceField('type', 'مذاکره');
      else if (s.contains('تماس')) _setVoiceField('type', 'تماس');
      else if (s.contains('سایر')) _setVoiceField('type', 'سایر');
      final titledPerson = RegExp(r'(?:آقای|آقا|خانم)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final namedPerson = RegExp(r'(?:برای|با|مالک|مشتری)\s*([آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?)').firstMatch(s);
      final personName = titledPerson ?? namedPerson;
      if (personName != null) _setVoiceField('personName', personName.group(1)!.trim());
      // The description field intentionally retains the complete transcript;
      // this optional phrase fills the separate subject field.
      final explicitSubject = RegExp(r'(?:موضوع|عنوان پیگیری)\s*[:：]?\s*([^،؛.!؟\n]{2,70})').firstMatch(s);
      if (explicitSubject != null) {
        _setVoiceField('subject', explicitSubject.group(1)!.trim());
      }
    }
    return s;
  }

  String _removeTransferredVoiceParts(String source) {
    var remaining = source;
    void remove(RegExp pattern) {
      remaining = remaining.replaceAll(pattern, ' ');
    }

    // Only remove source phrases for fields that were actually populated by
    // voice. Existing/manual values are deliberately left in the transcript.
    if (voiceTransferredFields.contains('phone') || voiceTransferredFields.contains('ownerPhone')) {
      remove(RegExp(r'09[0-9]{9}'));
    }
    if (widget.kind == 'فایل') {
      const n = r'(?:[0-9]+|یک|یه|دو|سه|چهار|پنج|شش|شیش|هفت|هشت|نه|ده|یازده|دوازده|سیزده|چهارده|پانزده|شانزده|هفده|هجده|هیجده|نوزده|بیست|سی|چهل|پنجاه|شصت|هفتاد|هشتاد|نود|صد|دویست|سیصد|چهارصد|پانصد|ششصد|هفتصد|هشتصد|نهصد)';
      final specs = <String, String>{
        'area': n + r'\s*متر',
        'bedrooms': n + r'\s*خواب(?:ه)?',
        'floor': r'طبقه\s*' + n,
        'buildingFloors': n + r'\s*طبقه(?:\s*ساختمان|\s*کل)?',
        'unitCount': n + r'\s*واحد',
        'buildingAge': n + r'\s*سال(?:ه)?',
      };
      for (final entry in specs.entries) {
        if (voiceTransferredFields.contains(entry.key)) remove(RegExp(entry.value));
      }
      if (voiceTransferredFields.contains('price') || voiceTransferredFields.contains('pricePerMeter')) {
        remove(RegExp(r'(?:قیمت|متری|هر متر)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
        remove(RegExp(r'(?:قیمت|متری|هر متر)\s*(?:یک|یه|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده)\s*(?:میلیارد|میلیون|هزار)'));
      }
      if (voiceTransferredFields.contains('facade')) remove(RegExp(r'سنگ\s*مرمر|مرمر|مرمریت|تراورتن|گرانیت|آجر'));
      if (voiceTransferredFields.contains('owner')) remove(RegExp(r'(?:مالک|به نام آقای|آقای)\s*[آ-یءئ\u200c ]{2,30}'));
      if (['parking','elevator','storage','balcony'].any(voiceTransferredFields.contains)) {
        remove(RegExp(r'فول امکانات|تمام امکانات|پارکینگ(?:\s*(?:دارد|ندارد))?|آسانسور(?:\s*(?:دارد|ندارد))?|انباری(?:\s*(?:دارد|ندارد))?|بالکن(?:\s*(?:دارد|ندارد))?|بدون\s*(?:پارکینگ|آسانسور|انباری|بالکن)|دارای\s*(?:پارکینگ|آسانسور|انباری|بالکن)'));
      }
      if (voiceTransferredFields.contains('renovation')) remove(RegExp(r'بازسازی کامل|فول بازسازی|بازسازی شده|بازسازی'));
      if (voiceTransferredFields.contains('direction')) remove(RegExp(r'جنوبی|شمالی|شرقی|غربی'));
      if (voiceTransferredFields.contains('features')) {
        for (final phrase in _voiceHighlights(source).split('،').map((x) => x.trim()).where((x) => x.isNotEmpty)) {
          remove(RegExp(RegExp.escape(phrase)));
        }
      }
      if (voiceTransferredFields.contains('address')) {
        remove(RegExp(r'(?:آدرس|واقع در|محدوده(?: درخواستی| مورد نظر| ملک| فایل)?|محله)\s*[:：]?\s*[^،؛.!؟\n]{3,65}'));
        remove(RegExp(r'پونک|جنت‌آباد|جنت آباد|سردار جنگل|همیلا|شهرک نفت|شهرک هما|میرزابابایی|گیشا|اشرفی اصفهانی|بلوار فردوس|بنفشه|کمالی'));
      }
    } else if (widget.kind == 'مشتری') {
      if (voiceTransferredFields.contains('budget')) remove(RegExp(r'(?:بودجه|قیمت|تا سقف)?\s*[0-9][0-9,٬]*(?:\s*(?:میلیارد|میلیون|هزار))?\s*(?:تومان)?'));
      if (voiceTransferredFields.contains('name')) remove(RegExp(r'(?:خانم|آقای|اقای|آقا|مشتری|اسمش|نامش)\s*[آ-یءئ\u200c]{2,20}(?:\s+(?!بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه)[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('gender')) remove(RegExp(r'خانم|آقای|اقای|آقا'));
      if (voiceTransferredFields.contains('preferredArea')) remove(RegExp(r'پونک|همیلا|جنت‌آباد|جنت آباد|سردار جنگل|شهرک نفت|شهرک هما|گیشا|کمالی|بنفشه|میرزابابایی|اشرفی اصفهانی|بلوار فردوس|شهران'));
      if (voiceTransferredFields.contains('grade')) remove(RegExp(r'طلایی|نزدیک معامله|قرمز|مشتری داغ|داغ|زرد|مشتری گرم|گرم|خاکستری|مشتری سرد|سرد'));
    } else {
      if (voiceTransferredFields.contains('personName')) remove(RegExp(r'(?:آقای|آقا|خانم|برای|با|مالک|مشتری)\s*[آ-یءئ\u200c]{2,20}(?:\s+[آ-یءئ\u200c]{2,20})?'));
      if (voiceTransferredFields.contains('person')) remove(RegExp(r'مالک|مشتری'));
      if (voiceTransferredFields.contains('type')) remove(RegExp(r'بازدید|کارشناسی|مذاکره|تماس|سایر'));
    }
    return remaining
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*[،؛]\s*([،؛]\s*)+'), '، ')
        .replaceAll(RegExp(r'^[\s،؛.!؟]+|[\s،؛.!؟]+$'), '')
        .trim();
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

  Future<void> chooseTaskDate() async {
    final today = Jalali.fromDateTime(tz.TZDateTime.now(tz.local));
    final limit = today.addDays(366);
    Jalali visibleMonth = today.copy(day: 1);
    final existing = (c['date']?.text ?? '').split('-');
    if (existing.length == 3) {
      final y = int.tryParse(existing[0]) ?? 0;
      final m = int.tryParse(existing[1]) ?? 0;
      final d = int.tryParse(existing[2]) ?? 0;
      try {
        if (y >= 1300 && y < 1700) visibleMonth = Jalali(y, m, 1);
        else if (y >= 1900) visibleMonth = Jalali.fromDateTime(DateTime(y, m, d)).copy(day: 1);
      } catch (_) {}
    }
    final picked = await showDialog<Jalali>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final first = Jalali(visibleMonth.year, visibleMonth.month, 1);
          final offset = first.weekDay - 1;
          final days = first.monthLength;
          return AlertDialog(
            title: Row(children: [
              IconButton(onPressed: visibleMonth.year == today.year && visibleMonth.month == today.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(-1); }), icon: const Icon(Icons.chevron_right)),
              Expanded(child: Text('${visibleMonth.formatter.mN} ${visibleMonth.year}', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold))),
              IconButton(onPressed: visibleMonth.year == limit.year && visibleMonth.month == limit.month ? null : () => refresh(() { visibleMonth = Jalali(visibleMonth.year, visibleMonth.month, 1).addMonths(1); }), icon: const Icon(Icons.chevron_left)),
            ]),
            content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Row(children: [
                Expanded(child: Center(child: Text('ش'))), Expanded(child: Center(child: Text('ی'))),
                Expanded(child: Center(child: Text('د'))), Expanded(child: Center(child: Text('س'))),
                Expanded(child: Center(child: Text('چ'))), Expanded(child: Center(child: Text('پ'))),
                Expanded(child: Center(child: Text('ج'))),
              ]),
              const SizedBox(height: 8),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 7, mainAxisSpacing: 4, crossAxisSpacing: 4),
                itemCount: offset + days,
                itemBuilder: (_, index) {
                  if (index < offset) return const SizedBox.shrink();
                  final day = index - offset + 1;
                  final date = Jalali(visibleMonth.year, visibleMonth.month, day);
                  final disabled = date < today || date > limit;
                  return FilledButton.tonal(
                    onPressed: disabled ? null : () => Navigator.pop(dialogContext, date),
                    style: FilledButton.styleFrom(padding: EdgeInsets.zero, minimumSize: Size.zero),
                    child: Text(day.toString()),
                  );
                },
              ),
            ])),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف'))],
          );
        },
      ),
    );
    if (picked != null) {
      c['date']?.text = '${picked.year.toString().padLeft(4,'0')}-${picked.month.toString().padLeft(2,'0')}-${picked.day.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> chooseTaskTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (picked != null) {
      c['time']?.text = '${picked.hour.toString().padLeft(2,'0')}:${picked.minute.toString().padLeft(2,'0')}';
      scheduleDraftSave(); setState(() {});
    }
  }

  Future<void> pasteAndParseFileText() async {
    final controller = TextEditingController();
    final pasted = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('متن کامل فایل را وارد کن'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(controller: controller, autofocus: true, minLines: 8, maxLines: 14,
            decoration: const InputDecoration(hintText: 'متن آگهی را اینجا Paste کن؛ متن اصلی بدون تغییر حفظ می‌شود.', alignLabelWithHint: true)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('استخراج اطلاعات')),
        ],
      ),
    );
    if (pasted == null || pasted.trim().isEmpty || !mounted) return;
    sourceText = pasted;
    voiceTranscriptController.text = pasted;
    final parsed = parseFileListing(pasted);
    for (final entry in parsed.entries) {
      final field = c[entry.key];
      if (field != null && field.text.trim().isEmpty) field.text = entry.value;
    }
    c['features']?.text = pasted;
    _recalculatePricePerMeter();
    scheduleDraftSave();
    if (mounted) setState(() {});
  }

  Future<void> save() async {
    draftFinalized = true;
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
      data['sourceText'] = sourceText.isNotEmpty ? sourceText : voiceTranscriptController.text;
      data['features'] = sourceText.isNotEmpty ? sourceText : (data['features'] ?? '');
      data['address'] = mergeFileAddress(data['address'], widget.old?['addressDetails']);
      data.remove('addressDetails');
    }
    if (widget.kind == 'فایل') {
      final area = double.tryParse((data['area'] ?? '').toString().replaceAll('٫', '.').replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
      final totalPrice = money(data['price']);
      if (totalPrice > 0) data['price'] = _toman(totalPrice);
      data['pricePerMeter'] = area > 0 && totalPrice > 0 ? _toman((totalPrice / area).round()) : '';
    } else {
      final n = money(data['pricePerMeter']);
      if (n > 0) data['pricePerMeter'] = _toman(n);
    }
    if (widget.kind == 'مشتری' && (data['grade'] ?? '').toString().isEmpty) data['grade'] = 'خاکستری';
    data.remove('heating');
    data.remove('cooling');
    data['media'] = media;
    data['_recordKind'] = widget.kind;
    final now = DateTime.now();
    data['recordId'] = (widget.old?['recordId'] ?? now.microsecondsSinceEpoch.toString()).toString();
    data['createdAt'] = widget.old?['createdAt'] ?? now.toIso8601String();
    data['updatedAt'] = now.toIso8601String();
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
    }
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
      if (widget.kind == 'فایل') ...[
        OutlinedButton.icon(onPressed: pasteAndParseFileText, icon: const Icon(Icons.content_paste_search), label: const Text('چسباندن متن کامل فایل و استخراج خودکار')),
        if (sourceText.isNotEmpty) Text('متن اصلی فایل حفظ شده و قفل است.', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 12)),
        AnimatedBuilder(
          animation: c['address']!,
          builder: (context, _) {
            final address = c['address']!.text.trim();
            if (address.isEmpty) return const SizedBox.shrink();
            final normalized = address
                .replaceAll('ي', 'ی')
                .replaceAll('ك', 'ک')
                .replaceAll('آ', 'ا')
                .replaceAll(RegExp(r'[\s‌ـ]+'), '');
            final fixedColor = fileCardColor(address);
            final ribbonColor = fixedColor ?? Theme.of(context).colorScheme.surfaceContainerHighest;
            final textColor = fixedColor == null
                ? Theme.of(context).colorScheme.onSurface
                : fixedColor.computeLuminance() < 0.40
                    ? Colors.white
                    : const Color(0xFF241D12);
            return Container(
              height: 62,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Theme.of(context).cardColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Theme.of(context).dividerColor.withOpacity(.45)),
              ),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned(
                    top: 8,
                    right: 12,
                    child: Transform.rotate(
                      angle: -0.075,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 280),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                        decoration: BoxDecoration(
                          color: ribbonColor,
                          borderRadius: const BorderRadius.only(
                            topRight: Radius.circular(12),
                            bottomLeft: Radius.circular(12),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(.16),
                              blurRadius: 5,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Text(
                          address,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(
                            color: textColor,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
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
      if (widget.kind != 'مشتری' && recognized.isNotEmpty) Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('متن در حال تشخیص: ' + recognized),
      ),

      const SizedBox(height: 8),
      ...keys.map((k) => Padding(
        padding: const EdgeInsets.only(bottom: 11),
        child: widget.kind == 'فایل' && k == 'source'
          ? DropdownButtonFormField<String>(
              value: ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('منبع پیدا کردن این فایل را انتخاب کن'),
              items: const ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','همکار','فایل دفتر','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'type'
          ? DropdownButtonFormField<String>(
              value: ['کارشناسی','بازدید','تماس','مذاکره','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('نوع کار پیگیری را انتخاب کن'),
              items: const ['کارشناسی','بازدید','تماس','مذاکره','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'person'
          ? DropdownButtonFormField<String>(value: ['مشتری','مالک'].contains(c[k]?.text) ? c[k]!.text : 'مشتری', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'مشتری', child: Text('پیگیری مشتری')), DropdownMenuItem(value: 'مالک', child: Text('پیگیری مالک'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); } })
          : widget.kind == 'پیگیری' && k == 'priority'
          ? DropdownButtonFormField<String>(value: ['فوری','بالا','عادی'].contains(c[k]?.text) ? c[k]!.text : 'عادی', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'فوری', child: Text('فوری')), DropdownMenuItem(value: 'بالا', child: Text('بالا')), DropdownMenuItem(value: 'عادی', child: Text('عادی'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } })
          : widget.kind == 'مشتری' && k == 'gender'
          ? DropdownButtonFormField<String>(value: ['خانم','آقا'].contains(c[k]?.text) ? c[k]!.text : null, decoration: InputDecoration(labelText: labels[k]), hint: const Text('تشخیص خودکار با ویس یا انتخاب دستی'), items: const [DropdownMenuItem(value: 'خانم', child: Text('خانم')), DropdownMenuItem(value: 'آقا', child: Text('آقا'))], onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); })
          : widget.kind == 'مشتری' && k == 'grade'
          ? DropdownButtonFormField<String>(
              value: ['طلایی','قرمز','زرد','خاکستری'].contains(c[k]?.text) ? c[k]!.text : 'خاکستری',
              decoration: InputDecoration(labelText: labels[k]),
              items: const [
                DropdownMenuItem(value: 'طلایی', child: Text('طلایی - نزدیک به معامله')),
                DropdownMenuItem(value: 'قرمز', child: Text('قرمز - مشتری داغ')),
                DropdownMenuItem(value: 'زرد', child: Text('زرد - مشتری گرم')),
                DropdownMenuItem(value: 'خاکستری', child: Text('خاکستری - مشتری سرد')),
              ],
              onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); setState(() {}); } },
            )
          : TextField(
          controller: c[k],
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && (k == 'pricePerMeter' || (k == 'features' && sourceText.isNotEmpty))),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea','result'].contains(k) ? 3 : 1,
          decoration: InputDecoration(labelText: labels[k], alignLabelWithHint: true, suffixIcon: widget.kind == 'پیگیری' && k == 'date' ? const Icon(Icons.calendar_month) : widget.kind == 'پیگیری' && k == 'time' ? const Icon(Icons.access_time) : null),
          onChanged: (_) { voiceLockedFields.remove(k); voiceFieldValues.remove(k); if (widget.kind == 'فایل' && (k == 'area' || k == 'price')) _recalculatePricePerMeter(); scheduleDraftSave(); },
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
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(tooltip: 'انتخاب به‌عنوان تصویر اصلی', icon: Icon(e.key == 0 ? Icons.star : Icons.star_border, color: e.key == 0 ? Colors.amber : null), onPressed: () { setState(() { final selected = media.removeAt(e.key); media.insert(0, selected); }); scheduleDraftSave(); }),
                IconButton(tooltip: 'حذف رسانه', icon: const Icon(Icons.close), onPressed: () { setState(() => media.removeAt(e.key)); scheduleDraftSave(); }),
              ]),
            ]));
          }).toList()),
        ],
      ],
      const SizedBox(height: 12),
      FilledButton.icon(onPressed: save, icon: const Icon(Icons.save), label: const Text('ذخیره پرونده')),
    ]),
  ));
}


class RecordPreviewPage extends StatelessWidget {
  final String kind;
  final Map<String, dynamic> record;
  final Future<void> Function(String) onCall;
  const RecordPreviewPage({super.key, required this.kind, required this.record, required this.onCall});

  String _createdDate() {
    final parsed = DateTime.tryParse((record['createdAt'] ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    final date = '${f.yyyy}/${f.mm}/${f.dd}';
    return '$date - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  String _createdDateTimeFromRaw(dynamic raw) {
    final parsed = DateTime.tryParse((raw ?? '').toString());
    if (parsed == null) return '-';
    final tehran = tz.TZDateTime.from(parsed, tz.local);
    final f = Jalali.fromDateTime(tehran).formatter;
    return '${f.yyyy}/${f.mm}/${f.dd} - ساعت ${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  }

  List<String> _details() {
    if (kind == 'فایل') return [
      'متراژ: ${record['area'] ?? '-'} متر',
      'تعداد خواب: ${record['bedrooms'] ?? '-'}',
      'طبقه واحد: ${record['floor'] ?? '-'}',
      'تعداد طبقات ساختمان: ${record['buildingFloors'] ?? '-'}',
      'تعداد واحد در ساختمان: ${record['unitCount'] ?? '-'}',
      'سن بنا: ${record['buildingAge'] ?? '-'}',
      'نمای ساختمان: ${record['facade'] ?? '-'}',
      'قیمت کل: ${record['price'] ?? '-'}',
      'قیمت هر متر: ${record['pricePerMeter'] ?? '-'}',
      'محل فایل‌یابی / منبع استخراج: ${record['source'] ?? '-'}',
      'آدرس کامل: ${mergeFileAddress(record['address'], record['addressDetails'])}',
      'پارکینگ: ${record['parking'] ?? '-'} | آسانسور: ${record['elevator'] ?? '-'}',
      'انباری: ${record['storage'] ?? '-'} | بالکن: ${record['balcony'] ?? '-'}',
      'امکانات: ${record['features'] ?? '-'}',
      'مالک: ${record['owner'] ?? '-'}',
      'شماره مالک: ${record['ownerPhone'] ?? '-'}',
      'تاریخ ثبت اولیه: ${_createdDateTimeFromRaw(record['createdAt'])}',
      'آخرین بروزرسانی: ${_createdDateTimeFromRaw(record['updatedAt'] ?? record['createdAt'])}',
    ];
    if (kind == 'مشتری') return [
      'نام: ${record['name'] ?? '-'}',
      'جنسیت: ${record['gender'] ?? '-'}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'بودجه: ${record['budget'] ?? '-'}',
      'محدوده درخواستی: ${record['preferredArea'] ?? '-'}',
      'درخواست: ${record['request'] ?? '-'}',
      'درجه مشتری: ${record['grade'] ?? 'خاکستری'}',
      'توضیحات: ${record['notes'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
    ];
    return [
      'عنوان: ${record['subject'] ?? '-'}',
      'تاریخ و ساعت ثبت: ${_createdDate()}',
      if ((record['updatedAt'] ?? '').toString().isNotEmpty) 'آخرین ویرایش: ${_createdDateTimeFromRaw(record['updatedAt'])}',
      'نوع پیگیری: ${record['type'] ?? '-'}',
      'مربوط به: ${record['person'] ?? '-'} ${record['personName'] ?? ''}',
      'شماره تماس: ${record['phone'] ?? '-'}',
      'تاریخ: ${record['date'] ?? '-'}',
      'ساعت: ${record['time'] ?? '-'}',
      'وضعیت: ${record['completed'] == true ? 'انجام‌شده' : 'در انتظار'}',
      'شرح: ${record['description'] ?? '-'}',
    ];
  }

  @override
  Widget build(BuildContext context) {
    final media = List<String>.from(record['media'] ?? const []);
    return Scaffold(
      appBar: AppBar(
        title: Text(kind == 'فایل' ? 'پیش‌نمایش فایل ملک' : kind == 'مشتری' ? 'پیش‌نمایش مشتری' : 'پیش‌نمایش پیگیری'),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.edit),
            label: const Text('ویرایش'),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        if (media.isNotEmpty) ...[
          SizedBox(
            height: 270,
            child: PageView.builder(
              itemCount: media.length,
              itemBuilder: (_, index) => _PreviewMedia(path: media[index]),
            ),
          ),
          const SizedBox(height: 8),
          Center(child: Text('رسانه ${media.length} مورد | برای دیدن مورد بعدی ورق بزن')),
          const SizedBox(height: 14),
        ] else if (kind == 'فایل') ...[
          Container(height: 170, decoration: BoxDecoration(color: tiffany.withOpacity(.25), borderRadius: BorderRadius.circular(14)), child: const Icon(Icons.apartment, size: 64, color: brand)),
          const SizedBox(height: 14),
        ],
        Card(child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(kind == 'فایل' ? '${record['area'] ?? '-'} متر | ${record['bedrooms'] ?? '-'} خواب' : kind == 'مشتری' ? (record['name'] ?? 'مشتری').toString() : (record['subject'] ?? 'پیگیری').toString(), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const Divider(height: 22),
            ..._details().map((line) => Padding(padding: const EdgeInsets.only(bottom: 9), child: Text(line, style: const TextStyle(fontSize: 14, height: 1.4)))),
            if (kind == 'فایل' && (record['ownerPhone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['ownerPhone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم با مالک'))),
            if (kind != 'فایل' && (record['phone'] ?? '').toString().trim().isNotEmpty)
              SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: () => onCall(record['phone'].toString()), icon: const Icon(Icons.call), label: const Text('تماس مستقیم'))),
          ]),
        )),
      ]),
    );
  }
}

class _FullscreenVideoPage extends StatefulWidget {
  final String path;
  const _FullscreenVideoPage({required this.path});

  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  late final VideoPlayerController controller;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    controller = VideoPlayerController.file(File(widget.path));
    controller.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      controller.play();
    }).catchError((_) {
      if (mounted) setState(() => failed = true);
    });
    controller.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_refresh);
    controller.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  String _time(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final ready = controller.value.isInitialized;
    final duration = ready ? controller.value.duration : Duration.zero;
    final position = ready ? controller.value.position : Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: failed
            ? const Center(child: Text('پخش این ویدئو ممکن نشد.', style: TextStyle(color: Colors.white)))
            : !ready
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      Center(
                        child: AspectRatio(
                          aspectRatio: controller.value.aspectRatio > 0 ? controller.value.aspectRatio : 16 / 9,
                          child: VideoPlayer(controller),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: IconButton.filledTonal(
                          tooltip: 'بستن تمام صفحه',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 8,
                        child: Row(
                          children: [
                            IconButton.filled(
                              onPressed: () => controller.value.isPlaying ? controller.pause() : controller.play(),
                              icon: Icon(controller.value.isPlaying ? Icons.pause : Icons.play_arrow),
                            ),
                            const SizedBox(width: 8),
                            Text(_time(position), style: const TextStyle(color: Colors.white)),
                            Expanded(
                              child: Slider(
                                value: currentMs,
                                max: maxMs,
                                onChanged: (value) => controller.seekTo(Duration(milliseconds: value.round())),
                              ),
                            ),
                            Text(_time(duration), style: const TextStyle(color: Colors.white)),
                          ],
                        ),
                      ),
                    ],
                  ),
      ),
    );
  }
}

class _PreviewMedia extends StatefulWidget {
  final String path;
  const _PreviewMedia({required this.path});
  @override
  State<_PreviewMedia> createState() => _PreviewMediaState();
}

class _PreviewMediaState extends State<_PreviewMedia> {
  VideoPlayerController? controller;
  bool failed = false;

  bool get _isImage => RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(widget.path);
  bool get _isVideo => RegExp(r'\.(mp4|mov|m4v|3gp|mkv)$', caseSensitive: false).hasMatch(widget.path);

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      controller = VideoPlayerController.file(File(widget.path));
      controller!.initialize().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {
        if (mounted) setState(() => failed = true);
      });
    }
  }

  @override
  void dispose() {
    controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isImage) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: InteractiveViewer(
          child: Image.file(
            File(widget.path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image, size: 56)),
          ),
        ),
      );
    }
    if (_isVideo) {
      if (failed) return const Center(child: Text('پخش این ویدئو ممکن نشد.'));
      if (controller == null || !controller!.value.isInitialized) {
        return const Center(child: CircularProgressIndicator());
      }
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          alignment: Alignment.center,
          children: [
            AspectRatio(
              aspectRatio: controller!.value.aspectRatio,
              child: VideoPlayer(controller!),
            ),
            IconButton.filled(
              onPressed: () {
                if (controller!.value.isPlaying) {
                  controller!.pause();
                } else {
                  controller!.play();
                }
                setState(() {});
              },
              iconSize: 42,
              icon: Icon(controller!.value.isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton.filledTonal(
                tooltip: 'نمایش تمام صفحه',
                onPressed: () async {
                  await controller!.pause();
                  if (!mounted) return;
                  await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => _FullscreenVideoPage(path: widget.path),
                  ));
                  if (mounted) setState(() {});
                },
                icon: const Icon(Icons.fullscreen, size: 28),
              ),
            ),
          ],
        ),
      );
    }
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.insert_drive_file, size: 54),
          Text('پیوست صوتی یا فایل دیگر'),
        ],
      ),
    );
  }
}
