import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'services/taj_mahal_supabase.dart';
import 'services/taj_mahal_crm_sync.dart';
import 'access_gate.dart';

import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:shamsi_date/shamsi_date.dart';
import 'package:flutter_ringtone_player/flutter_ringtone_player.dart';
import 'package:url_launcher/url_launcher.dart';

const MethodChannel _backupStorageChannel = MethodChannel('taj_mahal/backup');

class NeighborhoodHighlightController extends TextEditingController {
  NeighborhoodHighlightController({String? text}) : super(text: text);

  static final RegExp _neighborhoods =
      RegExp(r'پونک|شهرک[\s‌]*نفت|چهار[\s‌]*دیواری|چهاردیواری');

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final source = value.text;
    final composing = value.composing;
    final spans = <InlineSpan>[];
    var cursor = 0;

    TextStyle spanStyle(int start, int end, {Color? background, Color? foreground}) {
      var result = (style ?? const TextStyle()).copyWith(
        backgroundColor: background,
        color: foreground,
        fontWeight: background == null ? null : FontWeight.w700,
      );
      if (withComposing && composing.isValid && !composing.isCollapsed &&
          composing.start < end && composing.end > start) {
        result = result.copyWith(decoration: TextDecoration.underline);
      }
      return result;
    }

    for (final match in _neighborhoods.allMatches(source)) {
      if (match.start > cursor) {
        spans.add(TextSpan(
          text: source.substring(cursor, match.start),
          style: spanStyle(cursor, match.start),
        ));
      }
      final value = match.group(0) ?? '';
      final isPoonak = value == 'پونک';
      spans.add(TextSpan(
        text: value,
        style: spanStyle(
          match.start,
          match.end,
          background: isPoonak ? const Color(0xFFE5BD55) : const Color(0xFF7E57C2),
          foreground: isPoonak ? const Color(0xFF352A12) : Colors.white,
        ),
      ));
      cursor = match.end;
    }
    if (cursor < source.length) {
      spans.add(TextSpan(
        text: source.substring(cursor),
        style: spanStyle(cursor, source.length),
      ));
    }
    return TextSpan(style: style, children: spans);
  }
}

Future<Map<String, dynamic>> _restoreBackupSnapshot(Map<String, dynamic> args) async {
  final backupPath = args['backupPath'] as String;
  final rootPath = args['rootPath'] as String;
  // Release the original 326MB-class JSON text as soon as it has been
  // decoded; keeping both the source string and decoded media map alive
  // needlessly doubles peak memory during legacy backup restoration.
  var sourceJson = await File(backupPath).readAsString();
  final payload = jsonDecode(sourceJson) as Map<String, dynamic>;
  sourceJson = '';
  if (payload['format'] != 'taj-mahal-poonak-backup' || payload['version'] != 1) {
    throw const FormatException('قالب نسخه پشتیبان معتبر نیست.');
  }
  // Older app releases used the same v1 envelope but did not always include
  // every referenced media file in the media map. Some early exports also put
  // the records directly at the root instead of nesting them under "data".
  final rawData = payload['data'];
  final data = rawData is Map
      ? Map<String, dynamic>.from(rawData)
      : Map<String, dynamic>.from(payload);
  for (final requiredKey in const ['files', 'clients', 'tasks']) {
    if (data[requiredKey] is! List) {
      throw FormatException('بخش $requiredKey در نسخه پشتیبان وجود ندارد یا معتبر نیست.');
    }
  }
  final mediaMap = payload['media'] is Map ? payload['media'] as Map : <dynamic, dynamic>{};
  payload.clear();
  final mediaDirPath = '$rootPath/taj_mahal_media/restored_batch_${DateTime.now().microsecondsSinceEpoch}';
  final mediaDir = Directory(mediaDirPath);
  await mediaDir.create(recursive: true);
  try {
    final restoredPaths = <String, String>{};
    var missingMediaCount = 0;
    final mediaKeys = mediaMap.keys.toList(growable: false);
    var mediaIndex = 0;
    for (final rawKey in mediaKeys) {
      final oldKey = rawKey.toString();
      final encodedMedia = mediaMap.remove(rawKey);
      final oldName = oldKey.split(RegExp(r'[/\\\\]')).last;
      final safeName = oldName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final target = '${mediaDir.path}/${mediaIndex.toString().padLeft(5, '0')}_$safeName';
      final encodedText = encodedMedia.toString();
      final output = File(target).openWrite();
      try {
        final decoder = base64.decoder.startChunkedConversion(output);
        const chunkSize = 64 * 1024;
        for (var offset = 0; offset < encodedText.length; offset += chunkSize) {
          final end = (offset + chunkSize < encodedText.length) ? offset + chunkSize : encodedText.length;
          decoder.add(encodedText.substring(offset, end));
        }
        decoder.close();
        await output.flush();
      } finally {
        await output.close();
      }
      restoredPaths[oldKey] = target;
      mediaIndex++;
    }
    List<Map<String, dynamic>> restoreList(String key) {
      final raw = data[key];
      if (raw is! List) throw FormatException('بخش $key در نسخه پشتیبان معتبر نیست.');
      return raw.map((item) {
        final record = Map<String, dynamic>.from(item as Map);
        final media = record['media'];
        if (media is List) {
          final restoredRecordMedia = <String>[];
          for (final rawPath in media) {
            final oldPath = rawPath.toString();
            final restoredPath = restoredPaths[oldPath];
            if (restoredPath != null) {
              restoredRecordMedia.add(restoredPath);
            } else if (File(oldPath).existsSync()) {
              // If a legacy backup referenced media stored separately on the
              // same device, keep that still-accessible file path.
              restoredRecordMedia.add(oldPath);
            } else {
              // Early v1 exports could omit media that was unavailable when
              // the backup was made. Restore the records instead of rejecting
              // the entire backup; report the number of omitted media items.
              missingMediaCount++;
            }
          }
          record['media'] = restoredRecordMedia;
        } else {
          record['media'] = <String>[];
        }
        return record;
      }).toList();
    }
    final rawActivityLog = data['activityLog'];
    final restoredActivityLog = rawActivityLog is List
        ? rawActivityLog.map((item) => Map<String, dynamic>.from(item as Map)).toList()
        : <Map<String, dynamic>>[];
    return <String, dynamic>{
      'files': restoreList('files'),
      'clients': restoreList('clients'),
      'tasks': restoreList('tasks'),
      'activityLog': restoredActivityLog,
      'settings': data['settings'] is Map ? Map<String, dynamic>.from(data['settings'] as Map) : <String, dynamic>{},
      'mediaDirPath': mediaDir.path,
      'mediaCount': mediaIndex,
      'missingMediaCount': missingMediaCount,
    };
  } catch (_) {
    if (await mediaDir.exists()) await mediaDir.delete(recursive: true);
    rethrow;
  }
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

const brand = Color(0xFF167C68);
const tiffany = Color(0xFF81D8D0);
const dataKey = 'taj_mahal_poonak_v1';
final ValueNotifier<bool> darkMode = ValueNotifier<bool>(false);

const String alarmChannelId = 'taj_mahal_single_alarm_v4';
const int testAlarmNotificationId = 2147483000;
final FlutterLocalNotificationsPlugin notifications = FlutterLocalNotificationsPlugin();
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

Future<bool> _deferStoredTaskAlarm24Hours(int notificationId, Map<String, dynamic> payload) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(dataKey);
    if (raw == null) return false;
    final stored = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    final tasks = (stored['tasks'] as List? ?? []).map((item) => Map<String, dynamic>.from(item as Map)).toList();
    final recordId = (payload['recordId'] ?? '').toString();
    final index = tasks.indexWhere((task) => (task['recordId'] ?? '').toString() == recordId);
    if (index < 0) return false;
    final task = tasks[index];
    if (task['completed'] == true && task['autoFollowup'] != true && task['repeatUntilDeleted'] != true) return false;
    final due = tz.TZDateTime.now(tz.local).add(const Duration(hours: 24));
    final jalali = Jalali.fromDateTime(due);
    final date = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
    final time = '${due.hour.toString().padLeft(2, '0')}:${due.minute.toString().padLeft(2, '0')}';
    task['reminderDate'] = date;
    task['reminderTime'] = time;
    task['alarmId'] = notificationId;
    await notifications.zonedSchedule(
      notificationId,
      (task['subject'] ?? 'یادآوری پیگیری').toString(),
      (task['description'] ?? 'زمان پیگیری فرا رسیده است').toString(),
      due,
      const NotificationDetails(android: AndroidNotificationDetails(
        alarmChannelId, 'یادآورهای تاج محل',
        channelDescription: 'هشدار زمان پیگیری مشتریان و مالکین',
        importance: Importance.max, priority: Priority.max, playSound: true,
        sound: UriAndroidNotificationSound('content://settings/system/alarm_alert'),
        enableVibration: true, category: AndroidNotificationCategory.alarm,
        audioAttributesUsage: AudioAttributesUsage.alarm,
        visibility: NotificationVisibility.public, fullScreenIntent: true,
        ongoing: true, autoCancel: false,
        actions: <AndroidNotificationAction>[
          AndroidNotificationAction('stop_alarm', 'فقط توقف هشدار', cancelNotification: true),
        ],
      )),
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
      payload: jsonEncode({
        'recordId': recordId,
        'autoFollowup': task['autoFollowup'] == true,
        'repeatUntilDeleted': task['repeatUntilDeleted'] == true,
        'subject': task['subject'], 'description': task['description'],
        'phone': task['phone'], 'person': task['personName'] ?? task['person'],
        'personType': task['person'], 'type': task['type'],
      }),
    );
    final pending = await notifications.pendingNotificationRequests();
    if (!pending.any((item) => item.id == notificationId)) throw StateError('یادآور بعدی در گوشی ثبت نشد.');
    stored['tasks'] = tasks;
    final encoded = jsonEncode(stored);
    if (!await prefs.setString(dataKey, encoded) || prefs.getString(dataKey) != encoded) throw StateError('ذخیره زمان یادآور بعدی تأیید نشد.');
    return true;
  } catch (error) {
    debugPrint('Daily reminder deferral failed: $error');
    return false;
  }
}

Future<void> notificationResponseHandler(NotificationResponse response) async {
  final responseId = response.id ?? 0;
  if (responseId <= 0) return;
  final payload = response.payload ?? '';
  Map<String, dynamic> data = {};
  try { data = Map<String, dynamic>.from(jsonDecode(payload) as Map); } catch (_) {}
  if (response.actionId == 'stop_alarm') {
    await FlutterRingtonePlayer().stop();
    await _deferStoredTaskAlarm24Hours(responseId, data);
    return;
  }
  if (payload.isNotEmpty) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      appNavigatorKey.currentState?.push(MaterialPageRoute(
        builder: (_) => AlarmLandingPage(notificationId: responseId, data: data),
      ));
    });
  }
}

class AlarmLandingPage extends StatefulWidget {
  final int notificationId;
  final Map<String, dynamic> data;
  const AlarmLandingPage({super.key, required this.notificationId, required this.data});
  @override
  State<AlarmLandingPage> createState() => _AlarmLandingPageState();
}

class _AlarmLandingPageState extends State<AlarmLandingPage> {
  bool _allowPop = false;
  bool _continueDaily = true;
  bool _saving = false;
  final TextEditingController _resultController = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FlutterRingtonePlayer().playAlarm(looping: true, volume: 1.0, asAlarm: true);
    });
  }

  @override
  void dispose() {
    _resultController.dispose();
    super.dispose();
  }

  Future<void> _finish(String outcome) async {
    if (_saving) return;
    int? stagedNextAlarmId;
    setState(() => _saving = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(dataKey);
      final stored = raw == null ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
      final files = (stored['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      final clients = (stored['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      final tasks = (stored['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      final activityLog = (stored['activityLog'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      final taskId = (widget.data['recordId'] ?? '').toString();
      final taskIndex = tasks.indexWhere((task) => (task['recordId'] ?? '').toString() == taskId);
      if (taskIndex < 0) {
        throw StateError('پیگیری مربوط به این هشدار در دفترچه پیدا نشد؛ برای جلوگیری از حذف اشتباه، هشدار لغو نشد.');
      }
      Map<String, dynamic>? nextTask;
      final now = tz.TZDateTime.now(tz.local);
      final note = _resultController.text.trim();
      final fullResult = outcome + (note.isEmpty ? '' : '؛ ' + note);
      final task = tasks[taskIndex];
      task['completed'] = true;
      task['completedAt'] = now.toIso8601String();
      task['result'] = fullResult;
      if (_continueDaily && (task['autoFollowup'] == true || task['repeatUntilDeleted'] == true)) {
        final due = now.add(const Duration(hours: 24));
        final jalali = Jalali.fromDateTime(due);
        final nextId = DateTime.now().microsecondsSinceEpoch.toString();
        nextTask = <String, dynamic>{
          'recordId': nextId,
          'createdAt': DateTime.now().toIso8601String(),
          'subject': 'پیگیری روزانه: ' + (task['personName'] ?? 'مشتری').toString(),
          'type': 'تماس',
          'person': task['person'] ?? 'مشتری',
          'personName': task['personName'] ?? '',
          'phone': task['phone'] ?? '',
          'date': jalali.year.toString().padLeft(4, '0') + '-' + jalali.month.toString().padLeft(2, '0') + '-' + jalali.day.toString().padLeft(2, '0'),
          'time': due.hour.toString().padLeft(2, '0') + ':' + due.minute.toString().padLeft(2, '0'),
          'description': 'پیگیری خودکار بعدی؛ نتیجه تماس قبلی: ' + fullResult,
          'completed': false,
          'autoFollowup': task['autoFollowup'] == true,
          'repeatUntilDeleted': task['repeatUntilDeleted'] == true,
          'followupSequence': ((task['followupSequence'] ?? 0) as num).toInt() + 1,
          'customerRecordId': task['customerRecordId'] ?? '',
        };
        tasks.insert(0, nextTask);
      }
      activityLog.insert(0, {
        'recordId': now.microsecondsSinceEpoch.toString(),
        'action': 'تأیید اعلان و ثبت نتیجه',
        'category': 'پیگیری',
        'description': 'نتیجه پیگیری ' + (task['personName'] ?? task['subject'] ?? '').toString() + ': ' + fullResult,
        'person': (task['personName'] ?? '').toString(),
        'phone': (task['phone'] ?? '').toString(),
        'createdAt': now.toIso8601String(),
      });

      // Schedule the next daily reminder first. If scheduling or saving fails,
      // keep the current reminder and do not mark the task as safely completed.
      if (nextTask != null) {
        final identity = (nextTask['createdAt'] ?? nextTask['recordId']).toString();
        var hash = 2166136261;
        for (final unit in identity.codeUnits) {
          hash = ((hash ^ unit) * 16777619) & 0x7fffffff;
        }
        stagedNextAlarmId = hash == 0 ? 1 : hash;
        nextTask['alarmId'] = stagedNextAlarmId;
        final dueParts = (nextTask['date'] as String).split('-').map(int.parse).toList();
        final timeParts = (nextTask['time'] as String).split(':').map(int.parse).toList();
        final gregorian = Jalali(dueParts[0], dueParts[1], dueParts[2]).toGregorian();
        final when = tz.TZDateTime(tz.local, gregorian.year, gregorian.month, gregorian.day, timeParts[0], timeParts[1]);
        await notifications.zonedSchedule(
          stagedNextAlarmId!,
          'پیگیری روزانه تاج محل',
          (nextTask['subject'] ?? 'پیگیری مشتری').toString(),
          when,
          const NotificationDetails(android: AndroidNotificationDetails(
            alarmChannelId, 'یادآورهای تاج محل',
            channelDescription: 'هشدار زمان پیگیری مشتریان و مالکین',
            importance: Importance.max, priority: Priority.max, playSound: true,
            sound: UriAndroidNotificationSound('content://settings/system/alarm_alert'),
            enableVibration: true, category: AndroidNotificationCategory.alarm,
            audioAttributesUsage: AudioAttributesUsage.alarm,
            visibility: NotificationVisibility.public, fullScreenIntent: true,
            ongoing: true, autoCancel: false,
            actions: <AndroidNotificationAction>[
              AndroidNotificationAction('stop_alarm', 'فقط توقف هشدار', cancelNotification: true),
            ],
          )),
          androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
          uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
          payload: jsonEncode({
            'recordId': nextTask['recordId'],
            'autoFollowup': true,
            'subject': nextTask['subject'],
            'description': nextTask['description'],
            'phone': nextTask['phone'],
            'person': nextTask['personName'],
            'personType': nextTask['person'],
            'type': nextTask['type'],
          }),
        );
        final pending = await notifications.pendingNotificationRequests();
        if (!pending.any((item) => item.id == stagedNextAlarmId)) {
          throw StateError('یادآور بعدی در گوشی ثبت نشد؛ پیگیری فعلی تکمیل‌شده محسوب نمی‌شود.');
        }
      }

      final encoded = jsonEncode({'files': files, 'clients': clients, 'tasks': tasks, 'activityLog': activityLog});
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        if (raw == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, raw);
        }
        throw StateError('ذخیره نتیجه پیگیری تأیید نشد؛ اطلاعات قبلی حفظ شد.');
      }
      try {
        await notifications.cancel(widget.notificationId);
      } catch (error) {
        debugPrint('Previous alarm cancellation failed: ' + error.toString());
      }
      try {
        await FlutterRingtonePlayer().stop();
      } catch (error) {
        debugPrint('Alarm sound stop failed: ' + error.toString());
      }
      if (mounted) {
        setState(() => _allowPop = true);
        Navigator.pop(context);
      }
    } catch (error) {
      if (stagedNextAlarmId != null) {
        try { await notifications.cancel(stagedNextAlarmId!); } catch (_) {}
      }
      debugPrint('Alarm follow-up result save failed: ' + error.toString());
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('ثبت نتیجه انجام نشد: ' + error.toString())));
      }
    }
  }

  Future<void> _stopOnly() async {
    if (_saving) return;
    setState(() => _saving = true);
    await FlutterRingtonePlayer().stop();
    final rescheduled = await _deferStoredTaskAlarm24Hours(widget.notificationId, widget.data);
    if (!mounted) return;
    if (!rescheduled) {
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('صدای هشدار متوقف شد، اما تنظیم یادآور فردا ناموفق بود. پیگیری حذف نشده است.'),
        duration: Duration(seconds: 6),
      ));
      return;
    }
    setState(() => _allowPop = true);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop,
    child: Scaffold(
      backgroundColor: const Color(0xFF263B34),
      body: SafeArea(child: Center(child: SingleChildScrollView(padding: const EdgeInsets.all(24), child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        const Icon(Icons.alarm_on, size: 76, color: Color(0xFF81D8D0)),
        const SizedBox(height: 22),
        const Text('زمان پیگیری فرا رسیده است', style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold), textAlign: TextAlign.center),
        const SizedBox(height: 18),
        Text((widget.data['subject'] ?? 'یادآوری پیگیری').toString(), style: const TextStyle(color: Colors.white, fontSize: 20), textAlign: TextAlign.center),
        const SizedBox(height: 10),
        Text((widget.data['description'] ?? '').toString(), style: const TextStyle(color: Colors.white70, fontSize: 16), textAlign: TextAlign.center),
        if ((widget.data['phone'] ?? '').toString().isNotEmpty) ...[
          const SizedBox(height: 10),
          Text('شماره تماس: ' + widget.data['phone'].toString(), style: const TextStyle(color: Colors.white70, fontSize: 16)),
        ],
        const SizedBox(height: 18),
        TextField(
          controller: _resultController, minLines: 2, maxLines: 3,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            labelText: 'توضیح نتیجه (اختیاری)',
            labelStyle: TextStyle(color: Colors.white70),
            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.white54)),
            focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFF81D8D0))),
          ),
        ),
        if (widget.data['autoFollowup'] == true || widget.data['repeatUntilDeleted'] == true)
          CheckboxListTile(
            value: _continueDaily,
            onChanged: _saving ? null : (value) => setState(() => _continueDaily = value == true),
            title: const Text('ادامه پیگیری خودکار هر ۲۴ ساعت', style: TextStyle(color: Colors.white)),
            activeColor: const Color(0xFF81D8D0),
            checkColor: Color(0xFF263B34),
            controlAffinity: ListTileControlAffinity.leading,
          ),
        const SizedBox(height: 16),
        SizedBox(width: double.infinity, child: FilledButton.icon(
          onPressed: _saving ? null : () => _finish('تماس انجام شد'),
          icon: const Icon(Icons.check_circle), label: const Text('تماس انجام شد؛ ثبت نتیجه'),
        )),
        const SizedBox(height: 8),
        SizedBox(width: double.infinity, child: OutlinedButton.icon(
          onPressed: _saving ? null : () => _finish('تماس انجام نشد'),
          icon: const Icon(Icons.phone_missed), label: const Text('تماس انجام نشد؛ ثبت نتیجه'),
          style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white70)),
        )),
        const SizedBox(height: 8),
        TextButton(onPressed: _saving ? null : _stopOnly, child: const Text('فقط توقف هشدار', style: TextStyle(color: Colors.white70))),
      ])))),
    ),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await TajMahalSupabase.initialize();
  } catch (error, stackTrace) {
    // Keep the existing local app usable if the CRM service is temporarily unavailable.
    debugPrint('CRM initialization failed; continuing in local mode: $error');
    debugPrintStack(stackTrace: stackTrace);
  }
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Tehran'));
  const settings = InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher'));
  await notifications.initialize(settings, onDidReceiveNotificationResponse: notificationResponseHandler);
  final launchDetails = await notifications.getNotificationAppLaunchDetails();
  final android = notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  const channel = AndroidNotificationChannel(
    alarmChannelId,
    'یادآورهای تاج محل',
    description: 'هشدار زمان پیگیری مشتریان و مالکین',
    importance: Importance.max,
    playSound: true,
    sound: const UriAndroidNotificationSound('content://settings/system/alarm_alert'),
    enableVibration: true,
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );
  await android?.createNotificationChannel(channel);
  await android?.requestNotificationsPermission();
  await android?.requestExactAlarmsPermission();
  final prefs = await SharedPreferences.getInstance();
  darkMode.value = prefs.getBool('taj_dark_mode') ?? false;
  runApp(const TajMahalApp());
  if (launchDetails?.didNotificationLaunchApp ?? false) {
    final response = launchDetails?.notificationResponse;
    if (response != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => notificationResponseHandler(response));
    }
  }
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
      navigatorKey: appNavigatorKey,
      home: TajMahalAccessGate(offlineAppBuilder: (_) => const MainPage()),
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


int _persianNumberValue(String raw) {
  const values = <String, int>{
    'صفر': 0, 'یک': 1, 'یه': 1, 'دو': 2, 'سه': 3, 'چهار': 4, 'پنج': 5,
    'شش': 6, 'شیش': 6, 'هفت': 7, 'هشت': 8, 'نه': 9, 'ده': 10,
    'یازده': 11, 'دوازده': 12, 'سیزده': 13, 'چهارده': 14, 'پانزده': 15,
    'شانزده': 16, 'هفده': 17, 'هجده': 18, 'نوزده': 19, 'بیست': 20,
    'سی': 30, 'چهل': 40, 'پنجاه': 50, 'شصت': 60, 'هفتاد': 70,
    'هشتاد': 80, 'نود': 90, 'صد': 100, 'یکصد': 100, 'دویست': 200,
    'سیصد': 300, 'چهارصد': 400, 'پانصد': 500, 'پونصد': 500, 'ششصد': 600,
    'هفتصد': 700, 'هشتصد': 800, 'نهصد': 900,
  };
  return values[raw] ?? 0;
}

int _spokenPersianMoney(String source, {bool ignoreRemainderAfterBillion = false}) {
  var normalized = source
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll('‌', ' ')
      .replaceAll('٬', ' ')
      .replaceAll(',', ' ')
      .replaceAll('،', ' ');
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < 10; i++) {
    normalized = normalized.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }
  final tokens = RegExp(r'[0-9]+|[آ-ی]+')
      .allMatches(normalized)
      .map((m) => m.group(0)!)
      .toList();
  const scales = <String, int>{
    'هزار': 1000,
    'میلیون': 1000000,
    'میلیارد': 1000000000,
    'تریلیون': 1000000000000,
  };
  var total = 0;
  var group = 0;
  var lastScale = 0;
  var found = false;
  for (final token in tokens) {
    if (token == 'و' || token == 'تومان' || token == 'تومن' || token == 'ریال') continue;
    final scale = scales[token];
    if (scale != null) {
      total += (group == 0 ? 1 : group) * scale;
      group = 0;
      lastScale = scale;
      found = true;
      continue;
    }
    final digit = int.tryParse(token);
    final word = _persianNumberValue(token);
    if (digit != null) {
      group += digit;
      found = true;
    } else if (word > 0) {
      group += word;
      found = true;
    }
  }
  if (!found) return 0;
  if (group > 0) {
    // In file-entry voice input, deliberately ignore an ambiguous remainder
    // after «میلیارد» (e.g. «۴۵ میلیارد و پانصد» => ۴۵ میلیارد).
    if (!(ignoreRemainderAfterBillion && lastScale >= 1000000000)) {
      final remainderScale = lastScale >= 1000000000
          ? 1000000
          : lastScale >= 1000000
              ? 1000
              : 1;
      total += group * remainderScale;
    }
  }
  return total;
}

int spokenAmountFromVoice(String source) {
  final normalized = source
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll('پونصد', 'پانصد')
      .replaceAll('٬', '')
      .replaceAll(',', '');
  // Never interpret measurements such as «۷۲ متر» as a price.
  // A monetary unit or an explicit price/budget cue is mandatory.
  if (!RegExp(r'(?:میلیارد|میلیون|هزار|تومان|تومن|ریال|قیمت|بودجه|تا\s*سقف)')
      .hasMatch(normalized)) {
    return 0;
  }
  return _spokenPersianMoney(
    normalized,
    ignoreRemainderAfterBillion: true,
  );
}
 
// Extract only the amount phrase belonging to a file price. This prevents
// measurements (area, bedrooms, floor, etc.) elsewhere in the transcript
// from being added to the total price.
bool spokenFilePriceIsPerMeter(String source) {
  final normalized = source
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // «قیمت واحد» means the total price of the apartment.
  // Only explicit per-meter wording should trigger area multiplication.
  return RegExp(
    r'(?:قیمت\s*(?:هر\s*متر|متری)|(?:هر\s*متر|متری)\s*(?:قیمت)?)',
  ).hasMatch(normalized);
}

int spokenFilePriceFromVoice(String source) {
  var normalized = source
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll('پونصد', 'پانصد')
      .replaceAll('٬', '')
      .replaceAll(',', '');
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < 10; i++) {
    normalized = normalized.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }

  final cuePattern = RegExp(
    r'(?:قیمت(?:\s*کل)?(?:\s*فایل)?(?:\s*(?:هر\s*متر|متری|واحد))?|مبلغ(?:\s*کل)?|کل\s*فایل)',
  );
  final cues = cuePattern.allMatches(normalized).toList();
  String expression = '';

  if (cues.isNotEmpty) {
    final tail = normalized.substring(cues.last.end);
    final matches = RegExp(r'[0-9]+|[آ-ی]+').allMatches(tail);
    final parts = <String>[];
    for (final match in matches) {
      final token = match.group(0)!;
      if (token == 'و' || int.tryParse(token) != null ||
          _persianNumberValue(token) > 0 ||
          const ['هزار', 'میلیون', 'میلیارد', 'تومان', 'تومن', 'ریال'].contains(token)) {
        parts.add(token);
        if (const ['تومان', 'تومن', 'ریال'].contains(token)) break;
      } else {
        break;
      }
    }
    expression = parts.join(' ');
  } else {
    // When no explicit price label is spoken, use the final contiguous
    // number phrase immediately before a monetary scale or currency unit.
    final tokens = RegExp(r'[0-9]+|[آ-ی]+').allMatches(normalized).toList();
    var endIndex = -1;
    // Prefer a monetary scale over a trailing currency word. For
    // «نه میلیارد تومان», the amount ends at «میلیارد», not «تومان».
    for (var i = tokens.length - 1; i >= 0; i--) {
      if (const ['هزار', 'میلیون', 'میلیارد', 'تریلیون']
          .contains(tokens[i].group(0))) {
        endIndex = i;
        break;
      }
    }
    // Plain numeric amounts may have no scale, e.g. «25000000000 تومان».
    if (endIndex < 0) {
      for (var i = tokens.length - 1; i >= 0; i--) {
        if (const ['تومان', 'تومن', 'ریال'].contains(tokens[i].group(0))) {
          endIndex = i;
          break;
        }
      }
    }
    if (endIndex < 0) return 0;
    var startIndex = endIndex;
    while (startIndex > 0) {
      final previous = tokens[startIndex - 1].group(0)!;
      // Do not absorb a preceding numeric field (e.g. floor 4) into
      // the price when the amount itself starts with a spoken number.
      if (int.tryParse(previous) != null) {
        // Include a numeric amount only when it directly precedes the
        // monetary scale (e.g. 850 million), not an earlier floor number.
        if (startIndex == endIndex) startIndex--;
        break;
      }
      if (previous == 'و' || _persianNumberValue(previous) > 0) {
        startIndex--;
      } else {
        break;
      }
    }
    expression = normalized.substring(tokens[startIndex].start, tokens[endIndex].end);
  }

  if (expression.trim().isEmpty) return 0;
  return _spokenPersianMoney(
    expression,
    ignoreRemainderAfterBillion: true,
  );
}


// Customer-first matching: accept files within 3 billion toman below
// or above the customer's budget. Location, area and features are not filters.
const int clientBudgetMatchRangeToman = 3000000000;

String _normalizeAreaName(String value) => value
    .replaceAll('ي', 'ی')
    .replaceAll('ك', 'ک')
    .replaceAll('آ', 'ا')
    .replaceAll(RegExp(r'[\s‌ـ\-]+'), '');

Map<String, dynamic> parseContactTitle(String raw) {
  final normalized = raw.replaceAll('ي', 'ی').replaceAll('ك', 'ک').trim();
  final budget = money(normalized);
  var name = normalized.replaceAll(
    RegExp(r'(?:تا\s*سقف\s*)?[0-9۰-۹٠-٩][0-9۰-۹٠-٩,٬،.]*\s*(?:میلیارد|میلیون|هزار)\s*(?:تومان)?'),
    ' ',
  );
  name = name.replaceAll(
    RegExp(r'(?:^|[\s،,])(?:خرید|مالک|بودجه|قیمت|تا|سقف)(?=$|[\s،,])'),
    ' ',
  );
  name = name.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (name.isEmpty) name = normalized;
  final gender = normalized.contains('خانم')
      ? 'خانم'
      : (normalized.contains('آقای') || normalized.contains('اقای') || normalized.contains('آقا'))
          ? 'آقا'
          : '';
  return <String, dynamic>{'name': name, 'budget': budget, 'gender': gender};
}

String normalizePhoneForSearch(dynamic raw) {
  var value = (raw ?? '').toString();
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < 10; i++) {
    value = value.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }
  value = value.replaceAll(RegExp(r'[^0-9]'), '');
  if (value.startsWith('0098') && value.length == 14) return '0' + value.substring(4);
  if (value.startsWith('98') && value.length == 12) return '0' + value.substring(2);
  return value;
}

String jalaliDateLabel(Jalali date) =>
    '${date.year.toString().padLeft(4, '0')}/${date.month.toString().padLeft(2, '0')}/${date.day.toString().padLeft(2, '0')}';

String fileNeighborhoodLabel(dynamic rawAddress) {
  final address = (rawAddress ?? '').toString().trim();
  final firstPart = address.split(RegExp(r'[،,؛]')).first.trim();
  final firstNormalized = _normalizeAreaName(firstPart);
  final normalized = _normalizeAreaName(address);
  const known = <String>[
    'سازمان برنامه شمالی', 'جنت‌آباد شمالی', 'جنت‌آباد جنوبی',
    'جنت‌آباد مرکزی', 'چهار دیواری', 'پونک', 'سردار جنگل', 'شهرک نفت',
    'شهرک هما', 'باغ فیض', 'سازمان برنامه', 'اباذر', 'شهر زیبا',
    'شهران', 'فردوس', 'همیلا', 'میرزابابایی', 'گیشا',
  ];
  // The first address component is the primary neighborhood. For example,
  // "پونک، سردار جنگل، خیابان بهار غربی" must be titled "پونک".
  for (final name in known) {
    if (firstNormalized.contains(_normalizeAreaName(name))) return name;
  }
  for (final name in known) {
    if (normalized.contains(_normalizeAreaName(name))) return name;
  }
  return firstPart.isEmpty ? address : firstPart;
}

Color? fileCardColor(String rawAddress) {
  final address = _normalizeAreaName(rawAddress);
  // The user's fixed category color for Shahrak Naft and ChaharDivari is purple.
  if (address.contains('نفت') || address.contains('چهاردیواری')) {
    return const Color(0xFF7E57C2);
  }
  if (['شهرکهما', 'همیلا', 'هما', 'پونک'].any(address.contains)) {
    return const Color(0xFFE5BD55);
  }
  if (address.contains('جنتاباد')) {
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
  bool _contactWatcherStarted = false;
  bool _contactImportInProgress = false;
  Timer? _contactImportTimer;
  bool _dailyBackupInProgress = false;
  bool _dailyBackupPending = false;
  bool showArchivedFiles = false;
  // Resettable cache state referenced by restore; empty until matching is indexed.
  bool _matchingCacheReady = false;
  final Map<String, List<String>> _matchingFileIdsByClient = <String, List<String>>{};
  final Map<String, Map<String, dynamic>> _matchingFilesById = <String, Map<String, dynamic>>{};

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final current = DateTime.now();
      if (notebookPeriod == 'روز' &&
          (notebookDate.year != current.year || notebookDate.month != current.month || notebookDate.day != current.day)) {
        if (mounted) setState(() => notebookDate = current);
      }
      unawaited(_archiveExpiredFiles());
      if (!_contactWatcherStarted) {
        _startContactWatcher();
      } else {
        _importPendingContactDrafts();
      }
    }
  }

  Future<void> _startContactWatcher() async {
    if (_contactWatcherStarted) return;
    try {
      final started = await _contactChannel.invokeMethod<bool>('startWatcher') ?? false;
      _contactWatcherStarted = started;
      if (started) {
        _contactImportTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
          if (mounted && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
            _importPendingContactDrafts();
          }
        });
        await _importPendingContactDrafts();
      }
    } catch (e) { debugPrint('Contact watcher start failed: $e'); }
  }

  Future<void> _importPendingContactDrafts() async {
    if (_contactImportInProgress || !mounted) return;
    _contactImportInProgress = true;
    final previousClients = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final newlyImportedCustomers = <Map<String, dynamic>>[];
    try {
      // Acknowledge the native queue only after successful persistence.
      // Unrelated contacts are intentionally ignored instead of becoming customers.
      final rows = await _contactChannel.invokeListMethod<dynamic>('takePendingContacts') ?? [];
      if (rows.isEmpty || !mounted) return;
      var changed = false;
      final acknowledgedPhones = <String>[];
      for (final rawContact in rows) {
        if (rawContact is! Map) continue;
        final phone = (rawContact['phone'] ?? '').toString().trim();
        final normalized = phone.replaceAll(RegExp(r'[^0-9+]'), '');
        if (normalized.length < 7) continue;
        final rawName = (rawContact['name'] ?? '').toString().trim().replaceAll('ي', 'ی').replaceAll('ك', 'ک');
        final parsedTitle = parseContactTitle(rawName);
        final name = (parsedTitle['name'] ?? rawName).toString();
        final budgetValue = (parsedTitle['budget'] ?? 0) as int;
        final gender = (parsedTitle['gender'] ?? '').toString();
        final category = rawName.contains('مالک') ? 'owner' : rawName.contains('خرید') ? 'client' : 'ignore';
        if (category == 'ignore') {
          final staleIndex = clients.indexWhere((c) => c['draftSource'] == 'phone_contact' &&
            (c['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '') == normalized);
          if (staleIndex >= 0) { clients.removeAt(staleIndex); changed = true; }
          acknowledgedPhones.add(phone);
          continue;
        }
        final existingIndex = clients.indexWhere((c) => c['draftSource'] == 'phone_contact' &&
          (c['phone'] ?? '').toString().replaceAll(RegExp(r'[^0-9+]'), '') == normalized);
        if (existingIndex >= 0) {
          final existing = clients[existingIndex];
          final needsBudget = category == 'client' && budgetValue > 0 && money(existing['budget']) <= 0;
          if ((existing['contactCategory'] ?? 'client') != category || (existing['name'] ?? '').toString() != name || needsBudget) {
            existing['name'] = name;
            existing['contactCategory'] = category;
            existing['updatedAt'] = DateTime.now().toIso8601String();
            existing['sourceContactId'] = (rawContact['contactId'] ?? '').toString();
            existing['isDraft'] = category == 'client';
            if (needsBudget) existing['budget'] = _toman(budgetValue);
            if (gender.isNotEmpty && (existing['gender'] ?? '').toString().isEmpty) existing['gender'] = gender;
            changed = true;
          }
        } else {
          final manualIndex = category == 'client' ? clients.indexWhere((c) =>
            c['draftSource'] != 'phone_contact' && c['contactCategory'] != 'owner' &&
            normalizePhoneForSearch(c['phone']) == normalizePhoneForSearch(phone)) : -1;
          final manualMatch = manualIndex >= 0;
          if (manualMatch && budgetValue > 0 && money(clients[manualIndex]['budget']) <= 0) {
            clients[manualIndex]['budget'] = _toman(budgetValue);
            clients[manualIndex]['updatedAt'] = DateTime.now().toIso8601String();
            changed = true;
          }
          if (!manualMatch) {
            final addedContact = <String, dynamic>{
              'name': name,
              'phone': phone,
              'budget': category == 'client' && budgetValue > 0 ? _toman(budgetValue) : '',
              'gender': gender,
              'contactCategory': category,
              'grade': 'خاکستری',
              'isDraft': category == 'client',
              'draftSource': 'phone_contact',
              'sourceContactId': (rawContact['contactId'] ?? '').toString(),
              'recordId': 'contact_$normalized',
              'createdAt': DateTime.now().toIso8601String(),
              'updatedAt': DateTime.now().toIso8601String(),
              'media': <String>[],
            };
            clients.insert(0, addedContact);
            if (category == 'client') newlyImportedCustomers.add(addedContact);
            changed = true;
          }
        }
        acknowledgedPhones.add(phone);
      }
      if (changed) { await persist(); if (mounted) setState(() {}); }
      for (final customer in newlyImportedCustomers) {
        _recordActivity('ورود مخاطب خرید', 'مشتری', 'ثبت خودکار مخاطب خرید از دفترچه تلفن: ' + (customer['name'] ?? '').toString(), person: (customer['name'] ?? '').toString(), phone: (customer['phone'] ?? '').toString(), persistNow: false);
      }
      if (newlyImportedCustomers.isNotEmpty) await persist();
      if (acknowledgedPhones.isNotEmpty) {
        await _contactChannel.invokeMethod<void>('ackPendingContacts', {'phones': acknowledgedPhones});
      }
    } catch (e) {
      clients = previousClients;
      if (mounted) setState(() {});
      debugPrint('Pending contact import failed: $e');
    } finally { _contactImportInProgress = false; }
  }

  Future<void> _archiveExpiredFiles() async {
    final snapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final activitySnapshot = activityLog.map((item) => Map<String, dynamic>.from(item)).toList();
    final now = DateTime.now();
    var changed = false;
    for (final file in files) {
      if (file['archived'] == true) continue;
      final created = DateTime.tryParse((file['createdAt'] ?? '').toString());
      if (created == null || now.isBefore(created)) continue;
      if (now.difference(created) >= const Duration(days: 60)) {
        file['archived'] = true;
        file['archivedAt'] = now.toIso8601String();
        _recordActivity('بایگانی خودکار', 'فایل', 'بایگانی خودکار فایل ${file['area'] ?? ''} متری پس از ۶۰ روز', person: (file['owner'] ?? '').toString(), phone: (file['ownerPhone'] ?? '').toString(), persistNow: false);
        changed = true;
      }
    }
    if (!changed) return;
    try {
      await persist();
      if (mounted) setState(() {});
    } catch (error) {
      files = snapshot;
      activityLog = activitySnapshot;
      debugPrint('Automatic 60-day archive failed: $error');
    }
  }

  Future<void> _restoreArchivedFile(Map<String, dynamic> file) async {
    final index = files.indexWhere((item) => item['recordId'] == file['recordId']);
    if (index < 0) return;
    final previous = Map<String, dynamic>.from(files[index]);
    final previousActivityLog = activityLog.map((item) => Map<String, dynamic>.from(item)).toList();
    files[index].remove('archived');
    files[index].remove('archivedAt');
    _recordActivity('بازگردانی فایل', 'فایل', 'بازگردانی فایل ${files[index]['area'] ?? ''} متری به فهرست فعال', person: (files[index]['owner'] ?? '').toString(), phone: (files[index]['ownerPhone'] ?? '').toString(), persistNow: false);
    try {
      await persist();
      if (mounted) setState(() {});
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('فایل به دفتر فایل‌های فعال بازگردانده شد.')));
    } catch (error) {
      files[index] = previous;
      activityLog = previousActivityLog;
      if (mounted) setState(() {});
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('بازگردانی فایل انجام نشد: $error')));
    }
  }

  int tab = 0;
  bool busy = true;
  List<Map<String, dynamic>> files = [];
  List<Map<String, dynamic>> clients = [];
  List<Map<String, dynamic>> tasks = [];
  List<Map<String, dynamic>> activityLog = [];
  String notebookPeriod = 'روز';
  DateTime notebookDate = DateTime.now();
  Timer? _notebookMidnightTimer;
  String fileSearch = '';
  String phoneSearchQuery = '';
  final TextEditingController phoneSearchController = TextEditingController();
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
  String? lastAlarmError;
  final TextEditingController fileSearchController = TextEditingController();

  Future<void> requestFullScreenAlarmPermission() async {
    final android = notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    try {
      final granted = await android?.requestFullScreenIntentPermission();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(granted == true ? 'مجوز نمایش تمام‌صفحه آلارم فعال شد.' : 'مجوز تمام‌صفحه فعال نشد؛ از دسترسی‌های ویژه برنامه آن را روشن کن.'),
      ));
    } catch (error) {
      debugPrint('Full-screen alarm permission request failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن تنظیمات مجوز تمام‌صفحه ممکن نشد.')));
    }
  }

  Future<void> scheduleTestAlarm() async {
    final android = notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    try {
      if (!(await android?.areNotificationsEnabled() ?? false)) {
        await android?.requestNotificationsPermission();
      }
      if (!(await android?.canScheduleExactNotifications() ?? false)) {
        await android?.requestExactAlarmsPermission();
      }
      if (!(await android?.areNotificationsEnabled() ?? false)) {
        throw StateError('مجوز اعلان‌ها فعال نیست.');
      }
      if (!(await android?.canScheduleExactNotifications() ?? false)) {
        throw StateError('مجوز «آلارم و یادآور دقیق» فعال نیست.');
      }
      await notifications.cancel(testAlarmNotificationId);
      final when = tz.TZDateTime.now(tz.local).add(const Duration(seconds: 30));
      await notifications.zonedSchedule(
        testAlarmNotificationId,
        'آزمایش آلارم تاج محل',
        'اگر صدا و صفحه هشدار فعال شد، آلارم پیگیری آماده است.',
        when,
        const NotificationDetails(android: AndroidNotificationDetails(
          alarmChannelId, 'آلارم پیگیری تاج محل',
          channelDescription: 'هشدارهای دقیق و صوتی پیگیری‌ها',
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          sound: UriAndroidNotificationSound('content://settings/system/alarm_alert'),
          enableVibration: true,
          category: AndroidNotificationCategory.alarm,
          audioAttributesUsage: AudioAttributesUsage.alarm,
          visibility: NotificationVisibility.public,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: false,
          actions: <AndroidNotificationAction>[
            AndroidNotificationAction('stop_alarm', 'توقف آلارم', cancelNotification: true),
          ],
        )),
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
        payload: jsonEncode({
          'subject': 'آزمایش آلارم تاج محل',
          'description': 'اگر این صفحه باز شده و صدای هشدار را می‌شنوی، عملکرد آلارم فعال است.',
          'type': 'آزمایش',
        }),
      );
      final pending = await notifications.pendingNotificationRequests();
      if (!pending.any((item) => item.id == testAlarmNotificationId)) {
        throw StateError('آلارم آزمایشی در فهرست زمان‌بندی اندروید پیدا نشد.');
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('آلارم آزمایشی برای ۳۰ ثانیه دیگر تنظیم شد؛ گوشی را قفل کن و منتظر بمان.'),
        duration: Duration(seconds: 6),
      ));
    } catch (error) {
      debugPrint('Taj Mahal test alarm failed: $error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('آزمایش آلارم انجام نشد: $error'),
        duration: const Duration(seconds: 7),
      ));
    }
  }

  Future<void> _callPhone(String phone) async {
    final cleaned = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: cleaned);
    try {
      if (!await launchUrl(uri)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بازکردن شماره‌گیر ممکن نشد.')));
        return;
      }
      var person = '';
      var category = 'تماس';
      final normalizedTarget = normalizePhoneForSearch(cleaned);
      for (final client in clients) {
        final candidate = normalizePhoneForSearch(client['phone']);
        if (candidate.isNotEmpty && candidate == normalizedTarget) {
          person = (client['name'] ?? '').toString();
          category = client['contactCategory'] == 'owner' ? 'مالک' : 'مشتری';
          break;
        }
      }
      if (person.isEmpty) {
        for (final file in files) {
          final candidate = normalizePhoneForSearch(file['ownerPhone']);
          if (candidate.isNotEmpty && candidate == normalizedTarget) {
            person = (file['owner'] ?? '').toString();
            category = 'مالک';
            break;
          }
        }
      }
      _recordActivity('تماس خروجی آغاز شد', category,
          person.isEmpty ? 'تماس خروجی با شماره $cleaned آغاز شد؛ نتیجه تماس هنوز تأیید نشده است.' : 'تماس خروجی با $person آغاز شد؛ نتیجه تماس هنوز تأیید نشده است.',
          person: person, phone: cleaned, persistNow: false);
      await persist();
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
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleNotebookMidnightRefresh();
    load();
  }

  void _scheduleNotebookMidnightRefresh() {
    _notebookMidnightTimer?.cancel();
    final now = DateTime.now();
    final nextMidnight = DateTime(now.year, now.month, now.day + 1);
    _notebookMidnightTimer = Timer(nextMidnight.difference(now), () {
      if (!mounted) return;
      if (notebookPeriod == 'روز') {
        setState(() => notebookDate = DateTime.now());
      }
      _scheduleNotebookMidnightRefresh();
    });
  }

  @override
  void dispose() {
    fileSearchController.dispose();
    phoneSearchController.dispose();
    _contactImportTimer?.cancel();
    _notebookMidnightTimer?.cancel();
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
    var contactClassificationMigrated = false;
    if (raw != null) {
      try {
        final d = jsonDecode(raw) as Map<String, dynamic>;
        files = (d['files'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        clients = (d['clients'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        tasks = (d['tasks'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        activityLog = (d['activityLog'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList();
        // Reclassify legacy auto-imported contacts created by older builds.
        for (final record in clients.where((item) => item['draftSource'] == 'phone_contact')) {
          if (record['contactCategory'] != null) continue;
          final contactName = (record['name'] ?? '').toString().replaceAll('ي', 'ی').replaceAll('ك', 'ک');
          if (contactName.contains('مالک')) {
            record['contactCategory'] = 'owner';
            record['isDraft'] = false;
          } else if (contactName.contains('خرید')) {
            record['contactCategory'] = 'client';
            record['isDraft'] = true;
          } else {
            record['_removeUnrelatedLegacyContact'] = true;
          }
          contactClassificationMigrated = true;
        }
        clients.removeWhere((item) => item.remove('_removeUnrelatedLegacyContact') == true);
      } catch (error) {
        debugPrint('Taj Mahal data loading failed: $error');
      }
    }
    await _archiveExpiredFiles();
    if (contactClassificationMigrated) await persist();
    // Start phone-contact capture immediately after loading the saved records;
    // do not make it wait behind restoring many scheduled alarms.
    unawaited(_startContactWatcher());
    // Restore every future, unfinished reminder after app restart or device reboot.
    var remindersChanged = false;
    for (final task in tasks) {
      if (task['completed'] == true) continue;
      if ((task['date'] ?? '').toString().isEmpty || (task['time'] ?? '').toString().isEmpty) continue;
      final wasMissingId = !(task['alarmId'] is int) || (task['alarmId'] as int) <= 0;
      final restored = await scheduleTaskAlarm(task);
      if (restored && wasMissingId) remindersChanged = true;
    }
    if (remindersChanged) await persist();
    if (mounted) setState(() => busy = false);
    // Ensure a private daily snapshot exists even when the user has not edited
    // anything since opening the app. Previously backups only started after persist().
    unawaited(_ensureDailyLocalBackup().catchError((Object error, StackTrace stack) {
      _reportDailyBackupFailure(error, stack);
    }));
    // First authenticated launch migrates existing local records to the central CRM.
    unawaited(TajMahalCrmSync.schedule(files: files, clients: clients, tasks: tasks, activities: activityLog));
  }

  void _reportDailyBackupFailure(Object error, StackTrace stack) {
    debugPrint('Automatic local backup failed: $error\\n$stack');
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('پشتیبان خودکار ساخته نشد: $error'),
      duration: const Duration(seconds: 10),
    ));
  }

  Future<File> _dailyLocalBackupTarget() async {
    final root = await getApplicationDocumentsDirectory();
    final dir = Directory('${root.path}/taj_mahal_backups');
    if (!await dir.exists()) await dir.create(recursive: true);
    final now = tz.TZDateTime.now(tz.local);
    final day = Jalali.fromDateTime(now);
    final name = 'backup_${day.year}_${day.month.toString().padLeft(2, '0')}_${day.day.toString().padLeft(2, '0')}.json';
    return File('${dir.path}/$name');
  }

  Future<void> _ensureDailyLocalBackup() async {
    final target = await _dailyLocalBackupTarget();
    if (await target.exists() && await target.length() >= 80) return;
    await _writeDailyLocalBackup();
  }

  Future<void> persist() async {
    final p = await SharedPreferences.getInstance();
    final encoded = jsonEncode({'files': files, 'clients': clients, 'tasks': tasks, 'activityLog': activityLog});
    final written = await p.setString(dataKey, encoded);
    if (!written) throw StateError('حافظه گوشی ذخیره اطلاعات را تأیید نکرد.');
    final readBack = p.getString(dataKey);
    if (readBack != encoded) {
      throw StateError('بررسی دوباره اطلاعات ذخیره‌شده با اطلاعات اصلی یکسان نیست.');
    }
    // Serialize local snapshots. If data changes while a large backup is being
    // written, queue one more snapshot so the latest saved state is included.
    if (_dailyBackupInProgress) {
      _dailyBackupPending = true;
    } else {
      unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
        _reportDailyBackupFailure(error, stack);
      }));
    }
    // Keep cloud sync best-effort: local persistence remains authoritative offline.
    unawaited(TajMahalCrmSync.schedule(files: files, clients: clients, tasks: tasks, activities: activityLog));
  }

  // Write the existing v1 JSON backup format incrementally. Media bytes are
  // base64-encoded in chunks so a large photo/video collection is never loaded
  // into one giant in-memory Map<String, String>.
  Future<void> _writeBackupFile(File target) async {
    // Snapshot record metadata so the exported database and media paths belong
    // to one consistent point in time while files are streamed to disk.
    final preferences = await SharedPreferences.getInstance();
    final settingsSnapshot = <String, dynamic>{
      'darkMode': preferences.getBool('taj_dark_mode') ?? darkMode.value,
      'fileFilters': preferences.getString('taj_file_filters_v1'),
    };
    final fileSnapshot = files.map((item) => Map<String, dynamic>.from(item)).toList();
    final clientSnapshot = clients.map((item) => Map<String, dynamic>.from(item)).toList();
    final taskSnapshot = tasks.map((item) => Map<String, dynamic>.from(item)).toList();
    final activitySnapshot = activityLog.map((item) => Map<String, dynamic>.from(item)).toList();
    final mediaPaths = <String>{};
    for (final record in <Map<String, dynamic>>[...fileSnapshot, ...clientSnapshot, ...taskSnapshot]) {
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
      sink.write(jsonEncode({'files': fileSnapshot, 'clients': clientSnapshot, 'tasks': taskSnapshot, 'activityLog': activitySnapshot, 'settings': settingsSnapshot}));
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
      await _writeBackupFile(await _dailyLocalBackupTarget());
    } finally {
      _dailyBackupInProgress = false;
      if (_dailyBackupPending && mounted) {
        _dailyBackupPending = false;
        unawaited(_writeDailyLocalBackup().catchError((Object error, StackTrace stack) {
          _reportDailyBackupFailure(error, stack);
        }));
      }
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
      if (uri == null || uri.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('ذخیره پشتیبان لغو شد؛ هنوز فایلی ذخیره نشده است.'),
        ));
        return;
      }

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
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('تأیید بازیابی اطلاعات'),
          content: const Text('اطلاعات فعلی برنامه با اطلاعات نسخه پشتیبان جایگزین می‌شود. قبل از ادامه مطمئن شو فایل پشتیبان موردنظر را انتخاب کرده‌ای.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('تأیید و بازیابی')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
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
      final restored = await compute(_restoreBackupSnapshot, <String, dynamic>{
        'backupPath': backupPath,
        'rootPath': root.path,
      });
      restoredMediaDir = restored['mediaDirPath'] as String;
      final nextFiles = List<Map<String, dynamic>>.from(restored['files'] as List);
      final nextClients = List<Map<String, dynamic>>.from(restored['clients'] as List);
      final nextTasks = List<Map<String, dynamic>>.from(restored['tasks'] as List);
      final nextActivityLog = List<Map<String, dynamic>>.from(restored['activityLog'] as List? ?? const []);
      final encoded = jsonEncode({
        'files': nextFiles,
        'clients': nextClients,
        'tasks': nextTasks,
        'activityLog': nextActivityLog,
      });

      final prefs = await SharedPreferences.getInstance();
      final previousStoredData = prefs.getString(dataKey);
      final previousDarkMode = prefs.getBool('taj_dark_mode');
      final previousFileFilters = prefs.getString('taj_file_filters_v1');
      final written = await prefs.setString(dataKey, encoded);
      if (!written || prefs.getString(dataKey) != encoded) {
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        throw StateError('بررسی اطلاعات بازیابی‌شده ناموفق بود؛ اطلاعات قبلی حفظ شد.');
      }
      try {
        final restoredSettings = Map<String, dynamic>.from(restored['settings'] as Map? ?? const {});
        Map<String, dynamic>? restoredFilters;
        if (restoredSettings['fileFilters'] is String) {
          restoredFilters = Map<String, dynamic>.from(jsonDecode(restoredSettings['fileFilters'] as String) as Map);
        }
        if (restoredSettings['darkMode'] is bool) {
          final ok = await prefs.setBool('taj_dark_mode', restoredSettings['darkMode'] as bool);
          if (!ok) throw StateError('بازیابی حالت نمایش انجام نشد.');
        }
        if (restoredSettings.containsKey('fileFilters')) {
          final filters = restoredSettings['fileFilters'];
          final ok = filters is String
              ? await prefs.setString('taj_file_filters_v1', filters)
              : await prefs.remove('taj_file_filters_v1');
          if (!ok) throw StateError('بازیابی تنظیمات فیلتر فایل‌ها انجام نشد.');
          fileSearch = (restoredFilters?['search'] ?? '').toString();
          fileSearchController.text = fileSearch;
          fileNeighborhood = (restoredFilters?['neighborhood'] ?? 'همه محله‌ها').toString();
          fileBedrooms = (restoredFilters?['bedrooms'] ?? 'همه خواب‌ها').toString();
          fileDateFilter = (restoredFilters?['dateFilter'] ?? 'همه تاریخ‌ها').toString();
          fileSort = (restoredFilters?['sort'] ?? 'جدیدترین').toString();
          fileMinArea = (restoredFilters?['minArea'] ?? '').toString();
          fileMaxArea = (restoredFilters?['maxArea'] ?? '').toString();
          fileMinPrice = (restoredFilters?['minPrice'] ?? '').toString();
          fileMaxPrice = (restoredFilters?['maxPrice'] ?? '').toString();
          fileFloor = (restoredFilters?['floor'] ?? '').toString();
          fileYear = (restoredFilters?['year'] ?? '').toString();
          fileParking = (restoredFilters?['parking'] ?? 'همه').toString();
          fileElevator = (restoredFilters?['elevator'] ?? 'همه').toString();
          fileStorage = (restoredFilters?['storage'] ?? 'همه').toString();
          fileBalcony = (restoredFilters?['balcony'] ?? 'همه').toString();
        }
        if (restoredSettings['darkMode'] is bool) {
          darkMode.value = restoredSettings['darkMode'] as bool;
        }
      } catch (error) {
        if (previousStoredData == null) {
          await prefs.remove(dataKey);
        } else {
          await prefs.setString(dataKey, previousStoredData);
        }
        if (previousDarkMode == null) {
          await prefs.remove('taj_dark_mode');
        } else {
          await prefs.setBool('taj_dark_mode', previousDarkMode);
        }
        if (previousFileFilters == null) {
          await prefs.remove('taj_file_filters_v1');
        } else {
          await prefs.setString('taj_file_filters_v1', previousFileFilters);
        }
        if (previousDarkMode != null) darkMode.value = previousDarkMode;
        rethrow;
      }

      if (mounted) {
        setState(() {
          files = nextFiles;
          clients = nextClients;
          tasks = nextTasks;
          activityLog = nextActivityLog;
          _matchingCacheReady = false;
          _matchingFileIdsByClient.clear();
          _matchingFilesById.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
            'بازیابی انجام شد؛ ${nextFiles.length} فایل، ${nextClients.length} مشتری و ${restored['mediaCount']} رسانه بازیابی شد.'
            '${(restored['missingMediaCount'] as int? ?? 0) > 0 ? ' ${restored['missingMediaCount']} رسانه در نسخه قدیمی موجود نبود و قابل بازیابی نبود؛ اطلاعات اصلی رکوردها حفظ شد.' : ''}',
          ),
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
    try {
      await _editRecord(kind, old: old, index: index);
    } catch (error, stack) {
      debugPrint('Taj Mahal record save flow failed: $error\\n$stack');
      if (!mounted) return;
      final label = kind == 'مشتری' ? 'مشتری' : kind == 'فایل' ? 'فایل' : 'پیگیری';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('ذخیره $label کامل نشد. اطلاعات قبلی حفظ شده است؛ لطفاً دوباره تلاش کن.'),
        duration: const Duration(seconds: 6),
      ));
    }
  }

  Future<void> _editRecord(String kind, {Map<String, dynamic>? old, int? index}) async {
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
    var alarmScheduled = true;
    final list = listFor(kind);
    final previousList = kind == 'فایل' ? null : List<Map<String, dynamic>>.from(list);
    final previousTasks = kind == 'مشتری' ? List<Map<String, dynamic>>.from(tasks) : null;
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
    String? taskSaveMessage;
    if (kind == 'پیگیری') {
      var hasDateAndTime = (result['date'] ?? '').toString().isNotEmpty &&
          (result['time'] ?? '').toString().isNotEmpty;
      // New manual follow-ups first alert two hours after registration.
      // Keep the user's planned work date/time separately from reminder time.
      if (old == null) {
        final due = tz.TZDateTime.now(tz.local).add(const Duration(hours: 2));
        final jalali = Jalali.fromDateTime(due);
        result['reminderDate'] = '${jalali.year.toString().padLeft(4, '0')}-${jalali.month.toString().padLeft(2, '0')}-${jalali.day.toString().padLeft(2, '0')}';
        result['reminderTime'] = '${due.hour.toString().padLeft(2, '0')}:${due.minute.toString().padLeft(2, '0')}';
        result['repeatUntilDeleted'] = true;
        hasDateAndTime = true;
      }
      alarmScheduled = await scheduleTaskAlarm(result);
      if (result['completed'] == true) {
        taskSaveMessage = 'پیگیری ذخیره شد و یادآور قبلی آن لغو شد.';
      } else if (!hasDateAndTime) {
        taskSaveMessage = 'پیگیری ذخیره شد؛ یادآوری فقط با تعیین تاریخ و ساعت فعال می‌شود.';
      } else {
        taskSaveMessage = alarmScheduled
            ? 'پیگیری ذخیره شد و آلارم در گوشی ثبت شد.'
            : 'پیگیری ذخیره شد، اما آلارم ثبت نشد: ${lastAlarmError ?? 'علت مشخص نشد'}';
      }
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
    try {
      // File records were already persisted and verified in their dedicated
      // transaction above; avoid a second full database write.
      if (kind != 'فایل') await persist();
      if (kind == 'مشتری') {
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(dataKey);
        final decoded = saved == null ? <String, dynamic>{} : jsonDecode(saved) as Map<String, dynamic>;
        final savedClients = (decoded['clients'] as List? ?? []);
        final expectedRecordId = (result['recordId'] ?? '').toString();
        final confirmed = expectedRecordId.isNotEmpty && savedClients.any((item) {
          if (item is! Map) return false;
          return (item['recordId'] ?? '').toString() == expectedRecordId;
        });
        if (!confirmed) throw StateError('تأیید ذخیره مشتری در حافظه گوشی انجام نشد.');
      }
    } catch (error) {
      if (previousList != null) {
        list
          ..clear()
          ..addAll(previousList);
      }
      if (previousTasks != null) {
        tasks
          ..clear()
          ..addAll(previousTasks);
      }
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('ذخیره ${kind == 'مشتری' ? 'مشتری' : kind == 'پیگیری' ? 'پیگیری' : 'پرونده'} تأیید نشد؛ اطلاعات قبلی حفظ شد: $error'),
          duration: const Duration(seconds: 7),
        ));
      }
      return;
    }
    if (kind == 'مشتری' && old == null) {
    }
    final draftPrefs = await SharedPreferences.getInstance();
    await draftPrefs.remove('taj_draft_${kind}_${old?['createdAt'] ?? 'new'}');
    {
      final label = kind == 'فایل'
          ? (old == null ? 'ثبت فایل' : 'ویرایش فایل')
          : kind == 'مشتری'
              ? (old == null ? 'ثبت مشتری' : 'ویرایش مشتری')
              : (old == null ? 'ثبت پیگیری' : 'ویرایش پیگیری');
      final personName = (result['name'] ?? result['personName'] ?? result['owner'] ?? '').toString();
      final phone = (result['phone'] ?? result['ownerPhone'] ?? '').toString();
      final subject = (result['subject'] ?? result['address'] ?? '').toString();
      _recordActivity(old == null ? 'ثبت' : 'ویرایش', kind, '$label: ${personName.isNotEmpty ? personName : subject}', person: personName, phone: phone, persistNow: false);
      await persist();
    }
    if (kind == 'پیگیری' && mounted && taskSaveMessage != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(taskSaveMessage),
        duration: const Duration(seconds: 5),
      ));
    }
  }

  Future<bool> scheduleTaskAlarm(Map<String, dynamic> task) async {
    var alarmId = task['alarmId'] is int ? task['alarmId'] as int : 0;
    lastAlarmError = null;
    try {
      // Keep a stable notification ID so editing replaces the old reminder.
      if (alarmId <= 0) {
        final identity = (task['createdAt'] ?? task['subject'] ?? DateTime.now().microsecondsSinceEpoch).toString();
        var hash = 2166136261;
        for (final unit in identity.codeUnits) {
          hash = ((hash ^ unit) * 16777619) & 0x7fffffff;
        }
        alarmId = hash == 0 ? 1 : hash;
        task['alarmId'] = alarmId;
      }
      if (task['completed'] == true && task['autoFollowup'] != true && task['repeatUntilDeleted'] != true) { await notifications.cancel(alarmId); return false; }
      final rawDate = (task['reminderDate'] ?? task['date'] ?? '').toString().trim();
      final rawTime = (task['reminderTime'] ?? task['time'] ?? '').toString().trim();
      if (rawDate.isEmpty || rawTime.isEmpty) { await notifications.cancel(alarmId); return false; }
      final dateParts = rawDate.split('-');
      final timeParts = rawTime.split(':');
      if (dateParts.length != 3 || timeParts.length != 2) {
        throw FormatException('برای ثبت آلارم، تاریخ و ساعت کامل لازم است.');
      }
      final date = dateParts.map((part) => int.parse(part)).toList();
      final time = timeParts.map((part) => int.parse(part)).toList();
      if (date[1] < 1 || date[1] > 12 || date[2] < 1 || date[2] > 31 ||
          time[0] < 0 || time[0] > 23 || time[1] < 0 || time[1] > 59) {
        throw FormatException('تاریخ یا ساعت پیگیری معتبر نیست.');
      }
      // New reminders use Jalali dates; old Gregorian records remain supported.
      int gregorianYear = date[0];
      int gregorianMonth = date[1];
      int gregorianDay = date[2];
      if (date[0] >= 1300 && date[0] < 1700) {
        final converted = Jalali(date[0], date[1], date[2]).toGregorian();
        gregorianYear = converted.year;
        gregorianMonth = converted.month;
        gregorianDay = converted.day;
      } else if (date[0] < 1900) {
        throw FormatException('سال تاریخ پیگیری معتبر نیست.');
      }
      // Interpret the selected clock time in Tehran, independently of device timezone.
      final when = tz.TZDateTime(tz.local, gregorianYear, gregorianMonth, gregorianDay, time[0], time[1]);
      final now = tz.TZDateTime.now(tz.local);
      if (!when.isAfter(now) || when.isAfter(now.add(const Duration(days: 366)))) {
        throw StateError('زمان آلارم باید در آینده و حداکثر تا یک سال بعد باشد.');
      }

      final android = notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (!(await android?.areNotificationsEnabled() ?? false)) {
        await android?.requestNotificationsPermission();
      }
      if (!(await android?.canScheduleExactNotifications() ?? false)) {
        await android?.requestExactAlarmsPermission();
      }
      if (!(await android?.areNotificationsEnabled() ?? false)) {
        throw StateError('مجوز اعلان‌ها فعال نیست؛ اعلان‌های تاج محل پونک را در تنظیمات گوشی روشن کن.');
      }
      if (!(await android?.canScheduleExactNotifications() ?? false)) {
        throw StateError('مجوز آلارم دقیق فعال نیست؛ اجازه آلارم و یادآور را برای برنامه روشن کن.');
      }

      // Reusing the stable ID replaces the previous reminder after validation.
      // Invalid edits must not silently cancel a working alarm.
      await notifications.zonedSchedule(
        alarmId,
        (task['subject'] ?? 'یادآوری پیگیری').toString(),
        (task['description'] ?? 'زمان پیگیری فرا رسیده است').toString(),
        when,
        const NotificationDetails(android: AndroidNotificationDetails(
          alarmChannelId, 'یادآورهای تاج محل',
          channelDescription: 'هشدار زمان پیگیری مشتریان و مالکین',
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          sound: UriAndroidNotificationSound('content://settings/system/alarm_alert'),
          enableVibration: true,
          category: AndroidNotificationCategory.alarm,
        audioAttributesUsage: AudioAttributesUsage.alarm,
        visibility: NotificationVisibility.public,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: false,
          actions: <AndroidNotificationAction>[
            AndroidNotificationAction('stop_alarm', 'توقف آلارم', cancelNotification: true),
          ],
        )),
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
        payload: jsonEncode({
          'recordId': (task['recordId'] ?? '').toString(),
          'autoFollowup': task['autoFollowup'] == true,
          'repeatUntilDeleted': task['repeatUntilDeleted'] == true,
          'subject': (task['subject'] ?? 'یادآوری پیگیری').toString(),
          'description': (task['description'] ?? 'زمان پیگیری فرا رسیده است').toString(),
          'phone': (task['phone'] ?? '').toString(),
          'person': (task['personName'] ?? task['person'] ?? '').toString(),
          'personType': (task['person'] ?? '').toString(),
          'type': (task['type'] ?? '').toString(),
        }),
      );
      final pending = await notifications.pendingNotificationRequests();
      if (!pending.any((item) => item.id == alarmId)) {
        throw StateError('اندروید آلارم را در فهرست یادآورها ثبت نکرد.');
      }
      return true;
    } catch (error) {
      lastAlarmError = error.toString();
      debugPrint('Taj Mahal alarm scheduling failed: $error');
      return false;
    }
  }

  Future<void> moveTaskToTomorrow(Map<String, dynamic> task) async {
    final previousTask = Map<String, dynamic>.from(task);
    final previousActivityLog = activityLog.map((item) => Map<String, dynamic>.from(item)).toList();
    final tomorrow = Jalali.fromDateTime(tz.TZDateTime.now(tz.local)).addDays(1);
    _recordActivity('انتقال پیگیری', 'پیگیری', 'انتقال پیگیری «${task['subject'] ?? 'پیگیری'}» به فردا', person: (task['personName'] ?? '').toString(), phone: (task['phone'] ?? '').toString(), persistNow: false);
    task['date'] = '${tomorrow.year.toString().padLeft(4,'0')}-${tomorrow.month.toString().padLeft(2,'0')}-${tomorrow.day.toString().padLeft(2,'0')}';
    task['completed'] = false;
    try {
      final alarmScheduled = await scheduleTaskAlarm(task);
      await persist();
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(alarmScheduled ? 'پیگیری به فردا منتقل و آلارم آن ثبت شد.' : 'پیگیری به فردا منتقل شد؛ خطای آلارم: ${lastAlarmError ?? 'علت مشخص نشد'}'),
        ));
      }
    } catch (error) {
      task
        ..clear()
        ..addAll(previousTask);
      activityLog = previousActivityLog;
      final oldAlarm = task['alarmId'];
      if (oldAlarm is int && oldAlarm > 0) {
        try { await scheduleTaskAlarm(task); } catch (_) {}
      }
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('انتقال پیگیری ذخیره نشد؛ اطلاعات قبلی حفظ شد: $error')));
      }
    }
  }

  Future<void> remove(String kind, int index) async {
    final list = listFor(kind);
    if (index < 0 || index >= list.length || !mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('تأیید حذف'),
        content: Text('آیا از حذف این ${kind == 'فایل' ? 'فایل ملک' : kind == 'مشتری' ? 'مشتری' : 'پیگیری'} مطمئن هستی؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('انصراف')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('حذف')),
        ],
      ),
    );
    if (confirmed != true || !mounted || index >= list.length) return;
    final removed = list[index];
    final previousActivityLog = activityLog.map((item) => Map<String, dynamic>.from(item)).toList();
    final prefs = await SharedPreferences.getInstance();
    final previousStoredData = prefs.getString(dataKey);
    _recordActivity('حذف', kind, 'حذف ${kind == 'فایل' ? 'فایل ملک' : kind == 'مشتری' ? 'مشتری' : 'پیگیری'}: ${(removed['name'] ?? removed['subject'] ?? removed['address'] ?? '').toString()}', person: (removed['name'] ?? removed['personName'] ?? '').toString(), phone: (removed['phone'] ?? removed['ownerPhone'] ?? '').toString(), persistNow: false);
    setState(() => list.removeAt(index));
    try {
      await persist();
    } catch (error) {
      setState(() {
        list.insert(index, removed);
        activityLog = previousActivityLog;
      });
      if (previousStoredData == null) {
        await prefs.remove(dataKey);
      } else {
        await prefs.setString(dataKey, previousStoredData);
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('حذف ذخیره نشد؛ اطلاعات قبلی حفظ شد: $error')));
      return;
    }
    if (kind == 'پیگیری') {
      final alarmId = removed['alarmId'];
      if (alarmId is int && alarmId > 0) {
        try { await notifications.cancel(alarmId); }
        catch (error) { debugPrint('Taj Mahal alarm cancellation failed: $error'); }
      }
    }
  }

  // تنها معیار تطبیق: اختلاف قیمت کل فایل با بودجه مشتری حداکثر ۳ میلیارد.
  bool _matchesClientBudget(Map<String, dynamic> client, Map<String, dynamic> file) =>
      matchesClientBudgetRecords(client, file);

  List<Map<String, dynamic>> clientFiles(Map<String, dynamic> client) {
    if (client['contactCategory'] == 'owner') return <Map<String, dynamic>>[];
    final matches = files.where((file) => file['archived'] != true && _matchesClientBudget(client, file)).toList();
    matches.sort((a, b) {
      final difference = clientBudgetDifference(client, a).compareTo(clientBudgetDifference(client, b));
      if (difference != 0) return difference;
      return money(a['price']).compareTo(money(b['price']));
    });
    return matches;
  }

  List<Map<String, dynamic>> fileClients(Map<String, dynamic> file) {
    final matches = clients.where((client) => client['contactCategory'] != 'owner' && _matchesClientBudget(client, file)).toList();
    matches.sort((a, b) => clientBudgetDifference(a, file).compareTo(clientBudgetDifference(b, file)));
    return matches;
  }

  Widget inlineMatchSummary(String kind, Map<String, dynamic> record) {
    if (kind == 'مشتری') {
      final matches = clientFiles(record);
      if (matches.isEmpty) return const SizedBox.shrink();
      return Align(alignment: Alignment.centerRight, child: TextButton.icon(
        onPressed: () => showMatches('فایل‌های منطبق با ${record['name'] ?? 'مشتری'}', matches, true),
        icon: const Icon(Icons.apartment, size: 17),
        label: Text('${matches.length} فایل منطبق با بودجه'),
      ));
    }
    if (kind == 'فایل' && record['archived'] != true) {
      final matches = fileClients(record);
      if (matches.isEmpty) return const SizedBox.shrink();
      return Align(alignment: Alignment.centerRight, child: TextButton.icon(
        onPressed: () => showMatches('مشتری‌های منطبق با این فایل', matches, false),
        icon: const Icon(Icons.people_outline, size: 17),
        label: Text('${matches.length} مشتری منطبق با قیمت'),
      ));
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final labels = ['خانه', 'فایل‌ها', 'مشتری‌ها', 'مالکین', 'پیگیری‌ها', 'دفترچه', 'تنظیمات'];
    return Scaffold(
      appBar: AppBar(title: Text('تاج محل پونک | ' + labels[tab], style: const TextStyle(fontWeight: FontWeight.bold)), actions: [ValueListenableBuilder<bool>(valueListenable: darkMode, builder: (_, isDark, __) => IconButton(tooltip: isDark ? 'حالت روشن' : 'حالت تاریک', icon: Icon(isDark ? Icons.light_mode : Icons.dark_mode), onPressed: toggleTheme)), IconButton(tooltip: 'یادآور جدید', icon: const Icon(Icons.alarm_add), onPressed: () => edit('پیگیری')), IconButton(tooltip: 'جست‌وجوی مرکزی', icon: const Icon(Icons.search), onPressed: openGlobalSearch)]),
      body: busy ? const Center(child: CircularProgressIndicator()) : IndexedStack(index: tab, children: [
        dashboard(),
        records('فایل', files),
        records('مشتری', clients),
        ownersPage(),
        records('پیگیری', tasks),
        notebookPage(),
        settingsPage(),
      ]),
      floatingActionButton: tab == 0 || tab == 3 || tab == 5 || tab == 6 ? null : FloatingActionButton.extended(
        backgroundColor: brand, foregroundColor: Colors.white,
        onPressed: () => edit(tab == 1 ? 'فایل' : tab == 2 ? 'مشتری' : 'پیگیری'),
        icon: const Icon(Icons.add), label: Text(tab == 1 ? 'ثبت فایل جدید' : tab == 2 ? 'ثبت مشتری' : 'ثبت پیگیری'),
      ),
      bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (v) => setState(() => tab = v), destinations: const [
        NavigationDestination(icon: Icon(Icons.home_outlined), label: 'خانه'),
        NavigationDestination(icon: Icon(Icons.apartment), label: 'فایل‌ها'),
        NavigationDestination(icon: Icon(Icons.people_outline), label: 'مشتری‌ها'),
        NavigationDestination(icon: Icon(Icons.person_outline), label: 'مالکین'),
        NavigationDestination(icon: Icon(Icons.event_note), label: 'پیگیری‌ها'),
        NavigationDestination(icon: Icon(Icons.menu_book_outlined), label: 'دفترچه'),
        NavigationDestination(icon: Icon(Icons.settings), label: 'تنظیمات'),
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
    // Compatibility for older records created before completion timestamps existed.
    return task['completed'] == true && _normalizedTaskDateKey(task['date']) == _jalaliTodayKey();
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

  Widget phoneSearchPanel() {
    final query = normalizePhoneForSearch(phoneSearchQuery);
    final results = <Map<String, dynamic>>[];
    if (query.length >= 3) {
      for (final client in clients) {
        if (client['contactCategory'] == 'owner') continue;
        final phone = normalizePhoneForSearch(client['phone']);
        if (phone.contains(query)) results.add({'kind': 'مشتری', 'record': client});
      }
      final owners = <String, Map<String, dynamic>>{};
      for (final contact in clients.where((item) => item['contactCategory'] == 'owner')) {
        final phone = normalizePhoneForSearch(contact['phone']);
        if (phone.isEmpty || !phone.contains(query)) continue;
        owners.putIfAbsent(phone, () => {
          'name': (contact['name'] ?? 'مالک').toString(),
          'phone': (contact['phone'] ?? '').toString(),
          'files': <Map<String, dynamic>>[],
        });
      }
      for (final file in files) {
        final phone = normalizePhoneForSearch(file['ownerPhone']);
        if (phone.isEmpty || !phone.contains(query)) continue;
        final owner = owners.putIfAbsent(phone, () => {
          'name': (file['owner'] ?? 'مالک').toString(),
          'phone': (file['ownerPhone'] ?? '').toString(),
          'files': <Map<String, dynamic>>[],
        });
        (owner['files'] as List<Map<String, dynamic>>).add(file);
      }
      for (final owner in owners.values) {
        results.add({'kind': 'مالک', 'record': owner});
      }
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('جست‌وجوی مرکزی شماره مشتری یا مالک', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          TextField(
            controller: phoneSearchController,
            keyboardType: TextInputType.phone,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: 'شماره تماس را وارد کن',
              suffixIcon: phoneSearchQuery.isEmpty ? null : IconButton(
                tooltip: 'پاک‌کردن جست‌وجو',
                icon: const Icon(Icons.close),
                onPressed: () {
                  phoneSearchController.clear();
                  setState(() => phoneSearchQuery = '');
                },
              ),
            ),
            onChanged: (value) => setState(() => phoneSearchQuery = value),
          ),
          if (phoneSearchQuery.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            if (query.length < 3)
              const Text('برای جست‌وجو حداقل ۳ رقم وارد کن.', style: TextStyle(fontSize: 12))
            else if (results.isEmpty)
              const Text('مشتری یا مالکی با این شماره پیدا نشد.', style: TextStyle(fontSize: 12))
            else ...[
              Text('${results.length} نتیجه پیدا شد', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              ...results.take(8).map((item) {
                final kind = item['kind'].toString();
                final record = item['record'] as Map<String, dynamic>;
                final phone = (kind == 'مالک' ? record['phone'] : record['phone'])?.toString() ?? '';
                final name = (record['name'] ?? (kind == 'مالک' ? 'مالک' : 'مشتری')).toString();
                final ownerFiles = kind == 'مالک'
                    ? List<Map<String, dynamic>>.from(record['files'] as List? ?? const [])
                    : <Map<String, dynamic>>[];
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(kind == 'مالک' ? Icons.person_pin_circle_outlined : Icons.person_outline, color: brand),
                  title: Text(name),
                  subtitle: Text(kind == 'مالک'
                      ? 'مالک | $phone | ${ownerFiles.length} فایل'
                      : 'مشتری | $phone'),
                  trailing: IconButton(
                    tooltip: 'تماس',
                    icon: const Icon(Icons.call, color: brand),
                    onPressed: phone.trim().isEmpty ? null : () => _callPhone(phone),
                  ),
                  onTap: () {
                    if (kind == 'مالک') {
                      showMatches('فایل‌های مالک $name', ownerFiles, true);
                    } else {
                      final index = clients.indexOf(record);
                      if (index >= 0) openRecordPreview('مشتری', record, index);
                    }
                  },
                );
              }),
              if (results.length > 8)
                Text('۸ نتیجه اول نمایش داده شده است.', style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
          ],
        ]),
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
    final todaysClients = clients.where((item) => item['contactCategory'] != 'owner' && _createdToday(item)).toList();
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
      const SizedBox(height: 12),
      phoneSearchPanel(),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(child: metric('فایل‌ها', files.length, Icons.apartment)),
        Expanded(child: metric('مشتری‌ها', clients.where((item) => item['contactCategory'] != 'owner').length, Icons.people)),
        Expanded(child: metric('پیگیری‌ها', tasks.length, Icons.alarm)),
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
    ]);
  }

  Widget ownersPage() {
    final grouped = <String, Map<String, dynamic>>{};
    for (final contact in clients.where((item) => item['contactCategory'] == 'owner')) {
      final name = (contact['name'] ?? '').toString().trim();
      final phone = (contact['phone'] ?? '').toString().trim();
      if (name.isEmpty && phone.isEmpty) continue;
      final key = phone.isNotEmpty ? phone : name;
      grouped.putIfAbsent(key, () => {'name': name.isEmpty ? 'مالک بدون نام' : name, 'phone': phone, 'files': <Map<String, dynamic>>[]});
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
            onTap: () => showMatches('فایل‌های مالک ${owner['name']}', ownerFiles, true),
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
    Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Row(children: [Icon(Icons.alarm, color: brand), SizedBox(width: 8), Text('تنظیمات ضروری آلارم گوشی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16))]),
      const SizedBox(height: 10),
      const Text('برای اینکه یادآورها روی گوشی Realme به‌موقع اجرا شوند:'),
      const SizedBox(height: 8),
      const Text('۱. اعلان‌های تاج محل پونک را مجاز کن.'),
      const Text('۲. اجازه «آلارم و یادآور دقیق» و نمایش تمام‌صفحه را فعال کن.'),
      const Text('۳. در بخش باتری، محدودیت مصرف برنامه را بردار و اجرای خودکار را مجاز کن.'),
      const Text('۴. صدای هشدار گوشی را بالا نگه دار؛ صدای آلارم از تنظیم صدای هشدار گوشی پیروی می‌کند.'),
      const SizedBox(height: 12),
      OutlinedButton.icon(onPressed: requestFullScreenAlarmPermission, icon: const Icon(Icons.lock_open), label: const Text('فعال‌سازی نمایش تمام‌صفحه آلارم')),
      const SizedBox(height: 8),
      FilledButton.icon(onPressed: scheduleTestAlarm, icon: const Icon(Icons.notifications_active), label: const Text('آزمایش صدای آلارم (۳۰ ثانیه‌ای)')),
    ]))),
    const SizedBox(height: 10),
    const Card(child: ListTile(
      leading: Icon(Icons.info_outline, color: brand),
      title: Text('دستیار هوشمند تاج محل'),
      subtitle: Text('نسخه خصوصی اندروید | طراح و پیاده‌ساز: هاشم اسماعیلی'),
    )),
  ]);

  Map<String, dynamic> _recordActivity(String action, String category, String description, {String person = '', String phone = '', bool persistNow = true}) {
    final now = DateTime.now();
    final entry = <String, dynamic>{
      'recordId': now.microsecondsSinceEpoch.toString(),
      'action': action,
      'category': category,
      'description': description,
      'person': person,
      'phone': phone,
      'createdAt': now.toIso8601String(),
    };
    activityLog.insert(0, entry);
    if (activityLog.length > 10000) activityLog.removeRange(10000, activityLog.length);
    if (mounted) setState(() {});
    if (persistNow) unawaited(persist());
    return entry;
  }

  Future<String?> _askFollowUpOutcome(Map<String, dynamic> task) async {
    final controller = TextEditingController(text: (task['result'] ?? '').toString());
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ثبت نتیجه پیگیری'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(labelText: 'نتیجه تماس / بازدید / مذاکره'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('انصراف')),
          FilledButton(onPressed: () {
            final value = controller.text.trim();
            if (value.isNotEmpty) Navigator.pop(dialogContext, value);
          }, child: const Text('ثبت نتیجه و اتمام')),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Widget notebookPage() {
    final anchor = DateTime(notebookDate.year, notebookDate.month, notebookDate.day);
    late DateTime start;
    late DateTime end;
    if (notebookPeriod == 'هفته') {
      start = anchor.subtract(Duration(days: anchor.weekday - 1));
      end = start.add(const Duration(days: 7));
    } else if (notebookPeriod == 'ماه') {
      start = DateTime(anchor.year, anchor.month, 1);
      end = DateTime(anchor.year, anchor.month + 1, 1);
    } else {
      start = anchor;
      end = start.add(const Duration(days: 1));
    }
    final entries = activityLog.where((entry) {
      final created = DateTime.tryParse((entry['createdAt'] ?? '').toString());
      return created != null && !created.isBefore(start) && created.isBefore(end);
    }).toList()
      ..sort((a, b) => (b['createdAt'] ?? '').toString().compareTo((a['createdAt'] ?? '').toString()));
    final startJalali = Jalali.fromDateTime(start);
    final endJalali = Jalali.fromDateTime(end.subtract(const Duration(days: 1)));
    final periodLabel = notebookPeriod == 'ماه'
        ? '${startJalali.formatter.mN} ${startJalali.year}'
        : notebookPeriod == 'هفته'
            ? '${jalaliDateLabel(startJalali)} تا ${jalaliDateLabel(endJalali)}'
            : jalaliDateLabel(startJalali);
    return ListView(padding: const EdgeInsets.fromLTRB(12, 12, 12, 90), children: [
      Row(children: [
        Expanded(child: SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'روز', label: Text('روز')),
            ButtonSegment(value: 'هفته', label: Text('هفته')),
            ButtonSegment(value: 'ماه', label: Text('ماه')),
          ],
          selected: <String>{notebookPeriod},
          onSelectionChanged: (value) => setState(() => notebookPeriod = value.first),
        )),
        const SizedBox(width: 6),
        IconButton(tooltip: 'انتخاب تاریخ دفترچه', onPressed: () async {
          final picked = await showDatePicker(
            context: context,
            initialDate: notebookDate,
            firstDate: DateTime(2020),
            lastDate: DateTime.now().add(const Duration(days: 366)),
          );
          if (picked != null) setState(() => notebookDate = picked);
        }, icon: const Icon(Icons.calendar_month)),
      ]),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('گزارش $notebookPeriod: $periodLabel | ${entries.length} فعالیت', style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
      if (entries.isEmpty)
        const Padding(padding: EdgeInsets.all(28), child: Center(child: Text('در این بازه فعالیتی ثبت نشده است.')))
      else
        ...entries.map((entry) {
          final created = DateTime.tryParse((entry['createdAt'] ?? '').toString());
          final time = created == null ? '-' : '${created.hour.toString().padLeft(2, '0')}:${created.minute.toString().padLeft(2, '0')}';
          final person = (entry['person'] ?? '').toString();
          return Card(
            margin: const EdgeInsets.only(bottom: 7),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.history, color: brand),
              title: Text((entry['description'] ?? 'فعالیت ثبت‌شده').toString()),
              subtitle: Text('${entry['category'] ?? ''} | ${entry['action'] ?? ''} | $time${person.isEmpty ? '' : ' | $person'}'),
              trailing: (entry['phone'] ?? '').toString().isEmpty
                  ? null
                  : IconButton(icon: const Icon(Icons.call), onPressed: () => _callPhone(entry['phone'].toString())),
            ),
          );
        }),
    ]);
  }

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
    final visibleCount = kind == 'مشتری' ? list.where((item) => item['contactCategory'] != 'owner').length : list.length;
    if (visibleCount == 0 && kind != 'فایل' && kind != 'پیگیری') return Center(child: Text('هنوز موردی ثبت نشده است.'));
    var ordered = List<Map<String, dynamic>>.from(list);
    if (kind == 'مشتری') ordered = ordered.where((item) => item['contactCategory'] != 'owner').toList();
    if (kind == 'فایل') {
      ordered = ordered.where((item) => (item['archived'] == true) == showArchivedFiles).toList();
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
          SegmentedButton<bool>(segments: const [
            ButtonSegment<bool>(value: false, label: Text('فایل‌های فعال')),
            ButtonSegment<bool>(value: true, label: Text('بایگانی ۶۰روزه')),
          ], selected: <bool>{showArchivedFiles}, onSelectionChanged: (value) => setState(() => showArchivedFiles = value.first)),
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
        child: SegmentedButton<bool>(
          segments: const [
            ButtonSegment<bool>(value: false, label: Text('پیگیری‌های پیش‌رو'), icon: Icon(Icons.pending_actions)),
            ButtonSegment<bool>(value: true, label: Text('سوابق انجام‌شده'), icon: Icon(Icons.check_circle_outline)),
          ],
          selected: <bool>{showTaskHistory},
          onSelectionChanged: (value) => setState(() => showTaskHistory = value.first),
        ),
      );
      final recordIndex = i - headerCount;
      if (headerCount == 1 && ordered.isEmpty) return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(hasFileHeader ? 'فایلی با این فیلترها پیدا نشد.' : showTaskHistory ? 'هنوز پیگیری انجام‌شده‌ای در سوابق نیست.' : 'پیگیری پیش‌رو ثبت نشده است.')),
      );
      final r = ordered[recordIndex];
      final originalIndex = list.indexOf(r);
      final title = kind == 'فایل'
        ? '${r['area'] ?? '-'} متر | ${r['bedrooms'] ?? '-'} خواب | طبقه ${r['floor'] ?? '-'}'
        : kind == 'مشتری' ? ((r['name'] ?? '').toString().trim().isEmpty ? 'مشتری جدید' : r['name'].toString()) : (r['subject'] ?? 'پیگیری').toString();
      final String details = kind == 'فایل'
        ? [
            'واحد در هر طبقه: ${r['unitCount'] ?? '-'} | سن بنا: ${r['buildingAge'] ?? '-'} سال | ${fileCardAmenities(r)}',
            'موقعیت: ${mergeFileAddress(r['address'], r['addressDetails'])}',
            'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])} | تماس: ${r['ownerPhone'] ?? '-'}',
            'املاک تاج محل | شعبه پونک، میرزابابایی',
          ].join('\n')
        : kind == 'مشتری'
          ? [(r['isDraft'] == true ? 'مخاطب واردشده از گوشی' : 'درجه: ${r['grade'] ?? 'خاکستری'}'), 'بودجه: ${(r['budget'] ?? '').toString().trim().isEmpty ? 'ثبت نشده' : r['budget']}', 'تماس: ${r['phone'] ?? '-'}', 'ثبت: ${_createdAtDateTimeLabel(r['createdAt'])}'].join('\n')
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
                final outcome = await _askFollowUpOutcome(r);
                if (outcome == null) return;
                setState(() {
                  r['completed'] = true;
                  r['completedAt'] = DateTime.now().toIso8601String();
                  r['result'] = outcome;
                });
                _recordActivity('انجام پیگیری', 'پیگیری', 'نتیجه پیگیری «${r['subject'] ?? 'پیگیری'}»: $outcome', person: (r['personName'] ?? '').toString(), phone: (r['phone'] ?? '').toString(), persistNow: false);
                final alarmId = r['alarmId'];
                if (alarmId is int && alarmId > 0) await notifications.cancel(alarmId);
              } else {
                setState(() {
                  r['completed'] = false;
                  r.remove('completedAt');
                  r.remove('result');
                });
                await scheduleTaskAlarm(r);
              }
              await persist();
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
              if (r['archived'] != true)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: cardTextColor,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    ),
                    onPressed: () => showMatches(
                      'مشتری‌های منطبق با این فایل',
                      fileClients(r),
                      false,
                    ),
                    icon: const Icon(Icons.people_outline, size: 17),
                    label: Text(
                      fileClients(r).isEmpty
                          ? 'تطبیق مشتری'
                          : 'تطبیق مشتری (${fileClients(r).length})',
                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
            ],

            if (kind != 'فایل' && (r['phone'] ?? '').toString().trim().isNotEmpty)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cardTextColor),
                onPressed: () => _callPhone(r['phone'].toString()), icon: const Icon(Icons.call, size: 17), label: const Text('تماس مستقیم'))),
            if (kind != 'فایل') inlineMatchSummary(kind, r),
            Row(children: [
              const Spacer(),
              PopupMenuButton<String>(onSelected: (v) { if (v == 'edit') edit(kind, old: r, index: originalIndex); if (v == 'tomorrow') moveTaskToTomorrow(r); if (v == 'restore') _restoreArchivedFile(r); if (v == 'delete') remove(kind, originalIndex); }, itemBuilder: (_) => [if (kind == 'فایل' && r['archived'] == true) const PopupMenuItem(value: 'restore', child: Text('بازگردانی به فایل‌های فعال')), if (kind != 'فایل' || r['archived'] != true) const PopupMenuItem(value: 'edit', child: Text('ویرایش')), if (kind == 'پیگیری' && r['completed'] != true) const PopupMenuItem(value: 'tomorrow', child: Text('انتقال به فردا')), const PopupMenuItem(value: 'delete', child: Text('حذف'))])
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

  Widget matchingPage() {
    final grouped = <Map<String, dynamic>>[];
    for (final client in clients.where((item) => item['contactCategory'] != 'owner')) {
      final matches = clientFiles(client);
      if (matches.isNotEmpty) grouped.add({'client': client, 'files': matches});
    }
    if (grouped.isEmpty) {
      return const Center(child: Padding(
        padding: EdgeInsets.all(24),
        child: Text('برای مشتری‌ها در محدوده ۳ میلیارد پایین‌تر یا بالاتر از بودجه، فایلی پیدا نشد.'),
      ));
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
      itemCount: grouped.length,
      itemBuilder: (context, index) {
        final client = grouped[index]['client'] as Map<String, dynamic>;
        final matches = grouped[index]['files'] as List<Map<String, dynamic>>;
        final clientName = (client['name'] ?? 'مشتری').toString();
        final clientPhone = (client['phone'] ?? '').toString();
        final budget = money(client['budget']);
        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  CircleAvatar(
                    radius: 18,
                    backgroundColor: client['grade'] == 'طلایی'
                        ? const Color(0xFFFFE6A3)
                        : client['grade'] == 'قرمز'
                            ? const Color(0xFFF6D2D2)
                            : client['grade'] == 'زرد'
                                ? const Color(0xFFFFF2BD)
                                : const Color(0xFFE5E8EB),
                    child: const Icon(Icons.person, size: 19, color: Color(0xFF202820)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(clientName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16))),
                  Text((client['grade'] ?? 'خاکستری').toString(), style: const TextStyle(fontSize: 11)),
                ]),
                const SizedBox(height: 7),
                Text('بودجه مشتری: ${client['budget'] ?? '-'}'),
                Text('شماره تماس: ${clientPhone.isEmpty ? '-' : clientPhone}'),
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerRight, child: OutlinedButton.icon(
                  onPressed: () => showMatches('فایل‌های منطبق با $clientName', matches, true),
                  icon: const Icon(Icons.list_alt),
                  label: Text('${matches.length} فایل منطبق - نمایش فهرست'),
                )),
                if (clientPhone.isNotEmpty)
                  Align(alignment: Alignment.centerLeft, child: OutlinedButton.icon(
                    onPressed: () => _callPhone(clientPhone),
                    icon: const Icon(Icons.call, size: 17),
                    label: const Text('تماس با مشتری'),
                  )),
                Text('معیار تطبیق فقط اختلاف قیمت کل فایل با بودجه مشتری است؛ محله، متراژ و امکانات فیلتر نیستند.',
                  style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ],
            ),
          ),
        );
      },
    );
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
          Navigator.pop(context);
          if (showFile) {
            final idx = files.indexOf(m);
            if (idx >= 0) openRecordPreview('فایل', m, idx);
          } else {
            final idx = clients.indexOf(m);
            if (idx >= 0) openRecordPreview('مشتری', m, idx);
          }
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

bool isPerMeterPriceSpeech(String text) =>
    RegExp(r'(?:قیمت\s*(?:هر\s*متر|متری)|(?:هر\s*متر|متری)\s*(?:قیمت)?)').hasMatch(text);

int calculateTotalFilePriceFromSpeech(
  int spokenPrice, {
  required bool perMeter,
  required String areaText,
}) {
  if (spokenPrice <= 0) return 0;
  if (!perMeter) return spokenPrice;
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  const ar = '٠١٢٣٤٥٦٧٨٩';
  var normalized = areaText.trim();
  for (var i = 0; i < 10; i++) {
    normalized = normalized.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
  }
  if (normalized.startsWith('-') || normalized.startsWith('−')) return 0;
  final area = double.tryParse(normalized
      .replaceAll(',', '')
      .replaceAll('٬', '')
      .replaceAll('٫', '.')
      .replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
  return area > 0 ? (area * spokenPrice).round() : 0;
}

class _RecordFormState extends State<RecordForm> {
  final Map<String, TextEditingController> c = {};
  final List<String> media = [];
  final picker = ImagePicker();
  final speech = stt.SpeechToText();
  bool listening = false;
  bool draftFinalized = false;
  Timer? draftTimer;
  String recognized = '';
  String voiceBase = '';
  String voiceTarget = 'features';
  bool speechInitialized = false;
  String speechLocaleId = 'fa_IR';
  String voiceOriginalCustomerRequest = '';
  int voiceSession = 0;
  final TextEditingController voiceTranscriptController = TextEditingController();
  final Set<String> voiceLockedFields = <String>{};
  final Set<String> voiceTransferredFields = <String>{};
  final Map<String, String> voiceFieldValues = <String, String>{};

  List<String> get keys => widget.kind == 'فایل'
    ? ['area','bedrooms','floor','buildingFloors','unitCount','buildingAge','facade','price','pricePerMeter','source','address','parking','elevator','storage','balcony','renovation','features','owner','ownerPhone']
    : widget.kind == 'مشتری'
      ? ['name','gender','phone','budget','preferredArea','request','grade','notes']
      : ['subject','type','person','personName','phone','date','time','description'];

  Map<String, String> get labels => {
    'area':'متراژ (متر)','bedrooms':'تعداد خواب','floor':'طبقه واحد','buildingFloors':'تعداد کل طبقات ساختمان','unitCount':'تعداد واحد در هر طبقه','buildingAge':'سن بنا','facade':'نوع نمای ساختمان','price':'قیمت کل (تومان)','pricePerMeter':'قیمت هر متر (تومان)','source':'منبع فایل (از چه کسی یا کجا گرفتی؟)','deposit':'توضیحات قیمت',
    'address':'محدوده / آدرس کامل','propertyType':'نوع ملک','document':'نوع سند','direction':'جهت و نورگیری','parking':'پارکینگ','elevator':'آسانسور',
    'storage':'انباری','balcony':'بالکن','renovation':'وضعیت بازسازی','features':'توضیحات تکمیلی',
    'owner':'نام مالک','ownerSurname':'نام خانوادگی مالک','ownerPhone':'شماره مالک','notes':'یادداشت و توضیحات','name':'نام و نام خانوادگی مشتری','gender':'جنسیت مشتری','phone':'شماره تماس','budget':'بودجه مشتری',
    'preferredArea':'محدوده درخواستی','request':'درخواست مشتری','grade':'درجه مشتری','subject':'عنوان پیگیری','person':'مربوط به مشتری یا مالک',
    'type':'نوع پیگیری','personName':'نام مشتری یا مالک','date':'تاریخ پیگیری','time':'ساعت پیگیری','description':'شرح پیگیری'
  };

  @override
  void initState() {
    super.initState();
    for (final k in keys) {
      final initial = widget.old?[k]?.toString() ?? '';
      c[k] = widget.kind == 'فایل' && k == 'address'
          ? NeighborhoodHighlightController(text: initial)
          : TextEditingController(text: initial);
    }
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
      // Customer speech is appended only to the request field. Never copy a
      // manually typed name, budget, or notes into the speech parser, and never
      // overwrite the notes field when the microphone starts or stops.
      final field = c['request'];
      if (field != null) {
        final text = [voiceOriginalCustomerRequest, combined]
            .where((part) => part.trim().isNotEmpty)
            .join(' ');
        field.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
    } else {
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
      // Invalidate any delayed status callback before stopping manually; the
      // final transcript is processed exactly once below.
      voiceSession++;
      setState(() => listening = false);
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
    final currentSession = ++voiceSession;
    // Customer manual fields are not speech input. Start a clean speech
    // session and keep the existing request as a separate append-only prefix.
    if (widget.kind == 'مشتری') {
      voiceBase = '';
      voiceOriginalCustomerRequest = c['request']?.text.trim() ?? '';
    } else {
      voiceBase = widget.kind == 'پیگیری'
          ? (c['description']?.text.trim() ?? '')
          : (voiceTranscriptController.text.trim().isNotEmpty
              ? voiceTranscriptController.text.trim()
              : (c['features']?.text.trim() ?? ''));
    }
    recognized = '';
    voiceTransferredFields.clear();
    try {
      // speech_to_text should be initialized once per SpeechToText instance.
      // Reinitializing and querying device locales on every tap adds latency.
      if (!speechInitialized) {
        final ok = await speech.initialize(
          onStatus: (status) {
            if (status == 'done' || status == 'notListening') {
              final statusSession = voiceSession;
              Future.delayed(const Duration(milliseconds: 350), () {
                if (!mounted || !listening || statusSession != voiceSession) return;
                final finalTranscript = [voiceBase, recognized]
                    .where((part) => part.trim().isNotEmpty)
                    .join(' ')
                    .trim();
                if (finalTranscript.isNotEmpty) {
                  _persistCompleteVoiceText(finalTranscript);
                  parseVoice(finalTranscript, finalChunk: true);
                }
                if (mounted && statusSession == voiceSession) setState(() => listening = false);
              });
            }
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
        speechInitialized = true;
        final locales = await speech.locales();
        for (final locale in locales) {
          final id = locale.localeId.toLowerCase().replaceAll('-', '_');
          if (id == 'fa_ir' || id == 'fa') { speechLocaleId = locale.localeId; break; }
        }
      }
      if (!mounted || currentSession != voiceSession) return;
      setState(() => listening = true);
      await speech.listen(
        localeId: speechLocaleId,
        listenFor: const Duration(minutes: 30),
        pauseFor: const Duration(minutes: 5),
        partialResults: true,
        cancelOnError: false,
        onResult: (result) {
          if (currentSession != voiceSession) return;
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
            // Partial hypotheses can change while Android is decoding. Do not
            // let unstable fragments fill structured customer fields.
            if (chunk.isNotEmpty && widget.kind != 'مشتری') parseVoice(chunk);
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

  // Update only a value previously filled by speech; preserve manual edits.
  void _setVoicePriceFromSpeech(int amount) {
    if (widget.kind != 'فایل' || amount <= 0) return;
    final controller = c['price'];
    if (controller == null) return;
    final current = controller.text.trim();
    final wasFilledByVoice = voiceTransferredFields.contains('price') &&
        voiceFieldValues['price'] == current;
    if (current.isNotEmpty && !wasFilledByVoice) return;
    final formatted = _toman(amount);
    if (formatted == current) return;
    controller.value = TextEditingValue(
      text: formatted,
      selection: TextSelection.collapsed(offset: formatted.length),
    );
    voiceLockedFields.add('price');
    voiceTransferredFields.add('price');
    voiceFieldValues['price'] = formatted;
    _recalculatePricePerMeter();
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

int _filePriceFromSpeech(String source) {
    var normalized = _digits(source)
        .replaceAll('ي', 'ی')
        .replaceAll('ك', 'ک')
        .replaceAll('پونصد', 'پانصد')
        .replaceAll('٬', '')
        .replaceAll(',', '')
        .replaceAll(RegExp(r'[\u200c\u200dـ]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final tokens = RegExp(r'[0-9]+|[آ-ی]+').allMatches(normalized).toList();
    const scales = ['هزار', 'میلیون', 'میلیارد'];
    final cue = RegExp(r'(?:قیمت(?:\s*(?:کل|فایل|واحد|هر\s*متر|متری))?|مبلغ(?:\s*کل)?|کل\s*فایل)')
        .allMatches(normalized).toList();
    var scaleIndex = -1;
    for (var i = tokens.length - 1; i >= 0; i--) {
      if (scales.contains(tokens[i].group(0))) {
        scaleIndex = i;
        break;
      }
    }
    if (scaleIndex >= 0 && scales.contains(tokens[scaleIndex].group(0))) {
      var start = scaleIndex - 1;
      if (start < 0) return 0;
      final last = tokens[start].group(0)!;
      if (int.tryParse(last) == null) {
        while (start > 0) {
          final previous = tokens[start - 1].group(0)!;
          if (previous == 'و' || _persianNumberWords(previous) > 0) {
            start--;
          } else {
            break;
          }
        }
      }
      final phrase = tokens.sublist(start, scaleIndex).map((m) => m.group(0)!).join(' ');
      final scale = tokens[scaleIndex].group(0)!;
      final multiplier = scale == 'میلیارد' ? 1000000000 : scale == 'میلیون' ? 1000000 : 1000;
      final numeric = int.tryParse(phrase);
      if (numeric != null) return numeric * multiplier;
      final words = _persianNumberWords('$phrase $scale');
      return words > 0 ? words : 0;
    }
    if (cue.isNotEmpty) {
      final tail = normalized.substring(cue.last.end);
      final explicit = RegExp(r'[0-9]{5,}').firstMatch(tail);
      if (explicit != null) return int.tryParse(explicit.group(0)!) ?? 0;
    }
    final currencyMatch = RegExp(r'([0-9]{5,})\s*(?:تومان|تومن|ریال)').allMatches(normalized).toList();
    if (currencyMatch.isNotEmpty) return int.tryParse(currencyMatch.last.group(1)!) ?? 0;
    return 0;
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
      final price = spokenFilePriceFromVoice(text);
      if (price > 0) {
        final perMeter = spokenFilePriceIsPerMeter(text);
        final hasMoneyUnit = RegExp(r'(?:میلیارد|میلیون|هزار|تومان|تومن|ریال)').hasMatch(text);
        final total = calculateTotalFilePriceFromSpeech(
          price,
          perMeter: perMeter,
          areaText: c['area']?.text ?? '',
        );
        if (hasMoneyUnit && total > 0) _setVoicePriceFromSpeech(total);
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
        final capturedAddresses = <String>[];
        void addAddress(String raw) {
          var value = raw.trim();
          value = value.replaceFirst(RegExp(r'^(?:در|محدوده(?: آدرس| درخواستی| مورد نظر| ملک| فایل)?|محله|آدرس(?: کامل)?|واقع در|لوکیشن(?: ملک| فایل| آدرس)?|موقعیت(?: ملک| فایل| آدرس)?|خیابان|خیابون|کوچه|بلوار|میدان|بزرگراه|اتوبان|پلاک|ساختمان|فاز)\s*[:：]?\s*'), '');
          value = value.replaceFirst(RegExp(r'^ملک\s+'), '');
          value = value.replaceFirst(RegExp(r'^[،؛,:：\s]+'), '');
          value = value.replaceFirst(RegExp(r'[،؛,:：\s]+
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

        // Do not run both strategies on one transcript; this duplicated
        // addresses when a spoken street also contained a known neighbourhood.
        if (explicitAddresses.isEmpty) {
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
        if (capturedAddresses.isNotEmpty) {
          _setVoiceField('address', capturedAddresses.join('، '), append: true);
        }
      }
    } else if (widget.kind == 'مشتری') {
      final phone = RegExp(r'(09[0-9]{9})').firstMatch(text);
      if (phone != null) _setVoiceField('phone', phone.group(1)!);
      final budget = _amountFromSpeech(text);
      if (budget.isNotEmpty) {
        final parsedBudget = int.tryParse(budget) ?? 0;
        if (parsedBudget > 0) _setVoiceField('budget', _toman(parsedBudget));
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
      final normalizedCustomerVoice = s
          .replaceAll('ي', 'ی')
          .replaceAll('ك', 'ک')
          .replaceAll('ۀ', 'ه')
          .replaceAll('ة', 'ه')
          .replaceAll(RegExp(r'[\u200c\u200d]+'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      // Capture the complete first/middle/last name after a title or an
      // explicit name cue; stop before budget, phone, area and purchase details.
      const nameStopWords = r'بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه|مبلغ|قیمت|تا|سقف|لوکیشن|درخواست|با|برای|در|از|تماس|مشتری|مالک|آقای|خانم';
      const nameToken = r'[آ-یءئ]{2,20}';
      final titledName = RegExp(
        '(?:خانم|آقای|اقای|آقا)\\s*($nameToken(?:\\s+(?!$nameStopWords)$nameToken){0,2})'
      ).firstMatch(normalizedCustomerVoice);
      final explicitName = RegExp(
        '(?:اسمش|نامش|نام\\s*مشتری|اسم\\s*مشتری)\\s*($nameToken(?:\\s+(?!$nameStopWords)$nameToken){0,2})'
      ).firstMatch(normalizedCustomerVoice);
      final name = titledName ?? explicitName;
      if (name != null) {
        final candidate = name.group(1)!.trim();
        final current = (c['name']?.text ?? '').trim();
        if (current.isEmpty) {
          _setVoiceField('name', candidate);
        } else if (voiceTransferredFields.contains('name') &&
            candidate.length > current.length &&
            candidate.startsWith('$current ')) {
          // Speech engines often emit the first name in a partial result and
          // the surname only in a later result. Extend only that same
          // voice-originated prefix; never overwrite a manually entered name.
          c['name']!.text = candidate;
          voiceLockedFields.add('name');
          voiceTransferredFields.add('name');
          voiceFieldValues['name'] = candidate;
          scheduleDraftSave();
        }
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

  Future<void> save() async {
    try {
      await _saveRecord();
    } catch (error, stack) {
      debugPrint('Taj Mahal form save failed: $error\\n$stack');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('ذخیره انجام نشد. فرم باز می‌ماند و اطلاعات واردشده حفظ می‌شود؛ لطفاً دوباره تلاش کن.'),
        duration: Duration(seconds: 6),
      ));
    }
  }

  Future<void> _saveRecord() async {
    // Keep a final draft snapshot until the parent page confirms that the
    // permanent customer/file/task database write has succeeded.
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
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
    // Editing an archived record must not silently restore it to active files.
    if (widget.kind == 'فایل' && widget.old?['archived'] == true) {
      data['archived'] = true;
      data['archivedAt'] = widget.old?['archivedAt'] ?? now.toIso8601String();
    }
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
      if (widget.old?['alarmId'] is int) data['alarmId'] = widget.old?['alarmId'];
    }
    final p = await SharedPreferences.getInstance();
    await p.setString(draftKey, jsonEncode(data));
    draftFinalized = true;
    if (mounted) Navigator.pop(context, data);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: true,
    onPopInvokedWithResult: (didPop, result) { if (didPop) _saveDraft(); },
    child: Scaffold(
    appBar: AppBar(title: Text(widget.old == null ? 'ثبت ' + widget.kind : 'ویرایش ' + widget.kind)),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      if (widget.kind == 'فایل')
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
        child: widget.kind == 'پیگیری' && k == 'type'
          ? DropdownButtonFormField<String>(
              value: ['کارشناسی','بازدید','تماس','مذاکره','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('نوع کار پیگیری را انتخاب کن'),
              items: const ['کارشناسی','بازدید','تماس','مذاکره','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
              onChanged: (v) { c[k]!.text = v ?? ''; scheduleDraftSave(); setState(() {}); },
            )
          : widget.kind == 'پیگیری' && k == 'person'
          ? DropdownButtonFormField<String>(value: ['مشتری','مالک'].contains(c[k]?.text) ? c[k]!.text : 'مشتری', decoration: InputDecoration(labelText: labels[k]), items: const [DropdownMenuItem(value: 'مشتری', child: Text('پیگیری مشتری')), DropdownMenuItem(value: 'مالک', child: Text('پیگیری مالک'))], onChanged: (v) { if (v != null) { c[k]!.text = v; scheduleDraftSave(); } })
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
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && k == 'pricePerMeter'),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea'].contains(k) ? 3 : 1,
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
          if (value.length < 3) return;
          final normalized = _normalizeAreaName(value);
          for (var i = 0; i < capturedAddresses.length; i++) {
            final prior = _normalizeAreaName(capturedAddresses[i]);
            if (prior == normalized || prior.contains(normalized) || normalized.contains(prior)) {
              if (normalized.length > prior.length) capturedAddresses[i] = value;
              return;
            }
          }
          capturedAddresses.add(value);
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
      final budget = _amountFromSpeech(text);
      if (budget.isNotEmpty) {
        final parsedBudget = int.tryParse(budget) ?? 0;
        if (parsedBudget > 0) _setVoiceField('budget', _toman(parsedBudget));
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
      final normalizedCustomerVoice = s
          .replaceAll('ي', 'ی')
          .replaceAll('ك', 'ک')
          .replaceAll('ۀ', 'ه')
          .replaceAll('ة', 'ه')
          .replaceAll(RegExp(r'[\u200c\u200d]+'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      // Capture the complete first/middle/last name after a title or an
      // explicit name cue; stop before budget, phone, area and purchase details.
      const nameStopWords = r'بودجه|تلفن|شماره|محله|محدوده|خرید|فروش|آپارتمان|خانه|مبلغ|قیمت|تا|سقف|لوکیشن|درخواست|با|برای|در|از|تماس|مشتری|مالک|آقای|خانم';
      const nameToken = r'[آ-یءئ]{2,20}';
      final titledName = RegExp(
        '(?:خانم|آقای|اقای|آقا)\\s*($nameToken(?:\\s+(?!$nameStopWords)$nameToken){0,2})'
      ).firstMatch(normalizedCustomerVoice);
      final explicitName = RegExp(
        '(?:اسمش|نامش|نام\\s*مشتری|اسم\\s*مشتری)\\s*($nameToken(?:\\s+(?!$nameStopWords)$nameToken){0,2})'
      ).firstMatch(normalizedCustomerVoice);
      final name = titledName ?? explicitName;
      if (name != null) {
        final candidate = name.group(1)!.trim();
        final current = (c['name']?.text ?? '').trim();
        if (current.isEmpty) {
          _setVoiceField('name', candidate);
        } else if (voiceTransferredFields.contains('name') &&
            candidate.length > current.length &&
            candidate.startsWith('$current ')) {
          // Speech engines often emit the first name in a partial result and
          // the surname only in a later result. Extend only that same
          // voice-originated prefix; never overwrite a manually entered name.
          c['name']!.text = candidate;
          voiceLockedFields.add('name');
          voiceTransferredFields.add('name');
          voiceFieldValues['name'] = candidate;
          scheduleDraftSave();
        }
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

  Future<void> save() async {
    try {
      await _saveRecord();
    } catch (error, stack) {
      debugPrint('Taj Mahal form save failed: $error\\n$stack');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('ذخیره انجام نشد. فرم باز می‌ماند و اطلاعات واردشده حفظ می‌شود؛ لطفاً دوباره تلاش کن.'),
        duration: Duration(seconds: 6),
      ));
    }
  }

  Future<void> _saveRecord() async {
    // Keep a final draft snapshot until the parent page confirms that the
    // permanent customer/file/task database write has succeeded.
    draftTimer?.cancel();
    final data = <String, dynamic>{};
    for (final e in c.entries) { data[e.key] = e.value.text.trim(); }
    if (widget.kind != 'مشتری') {
      data['voiceTranscript'] = voiceTranscriptController.text;
    }
    if (widget.kind == 'فایل') {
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
    // Editing an archived record must not silently restore it to active files.
    if (widget.kind == 'فایل' && widget.old?['archived'] == true) {
      data['archived'] = true;
      data['archivedAt'] = widget.old?['archivedAt'] ?? now.toIso8601String();
    }
    if (widget.kind == 'پیگیری') {
      data['completed'] = widget.old?['completed'] == true;
      if (widget.old?['completedAt'] != null && data['completed'] == true) {
        data['completedAt'] = widget.old?['completedAt'];
      }
      if (widget.old?['alarmId'] is int) data['alarmId'] = widget.old?['alarmId'];
    }
    final p = await SharedPreferences.getInstance();
    await p.setString(draftKey, jsonEncode(data));
    draftFinalized = true;
    if (mounted) Navigator.pop(context, data);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: true,
    onPopInvokedWithResult: (didPop, result) { if (didPop) _saveDraft(); },
    child: Scaffold(
    appBar: AppBar(title: Text(widget.old == null ? 'ثبت ' + widget.kind : 'ویرایش ' + widget.kind)),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      if (widget.kind == 'فایل')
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
              value: ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','سایر'].contains(c[k]?.text) ? c[k]!.text : null,
              decoration: InputDecoration(labelText: labels[k]),
              hint: const Text('منبع پیدا کردن این فایل را انتخاب کن'),
              items: const ['دیوار','کانال تلگرام','بله','سایت یا نرم‌افزار بله','سایت کاشانو','املاک پلاس','سایر'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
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
          readOnly: (widget.kind == 'پیگیری' && (k == 'date' || k == 'time')) || (widget.kind == 'فایل' && k == 'pricePerMeter'),
          onTap: widget.kind == 'پیگیری' && k == 'date' ? chooseTaskDate : widget.kind == 'پیگیری' && k == 'time' ? chooseTaskTime : null,
          maxLines: ['address','features','notes','request','description','preferredArea'].contains(k) ? 3 : 1,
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
