import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:shamsi_date/shamsi_date.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Pushes the adviser's existing local records to the central CRM.
/// Local storage remains the source of truth if the network is unavailable.
class TajMahalCrmSync {
  TajMahalCrmSync._();

  static const _mapKey = 'taj_mahal_cloud_record_ids_v1';
  static bool _running = false;
  static bool _pending = false;

  static Future<void> schedule({
    required List<Map<String, dynamic>> files,
    required List<Map<String, dynamic>> clients,
    required List<Map<String, dynamic>> tasks,
    required List<Map<String, dynamic>> activities,
  }) async {
    if (Supabase.instance.client.auth.currentUser == null) return;
    if (_running) {
      _pending = true;
      return;
    }
    _running = true;
    try {
      do {
        _pending = false;
        await _push(files, clients, tasks, activities);
      } while (_pending);
    } catch (error, stack) {
      // A cloud failure must never roll back a successful local save.
      // The next save or app launch will retry the sync.
      // ignore: avoid_print
      print('Taj Mahal CRM sync deferred: $error\n$stack');
    } finally {
      _running = false;
    }
  }

  static Future<void> _push(
    List<Map<String, dynamic>> files,
    List<Map<String, dynamic>> clients,
    List<Map<String, dynamic>> tasks,
    List<Map<String, dynamic>> activities,
  ) async {
    final db = Supabase.instance.client;
    final user = db.auth.currentUser;
    if (user == null) return;
    final prefs = await SharedPreferences.getInstance();
    final rawMap = prefs.getString(_mapKey);
    final ids = rawMap == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(jsonDecode(rawMap) as Map);

    // Customers first, so follow-ups can resolve their linked customer IDs.
    final clientIds = <String, String>{};
    for (final record in clients) {
      if (record['isDraft'] == true) continue;
      final localId = _localId(record);
      if (localId == null) continue;
      final cloudId = await _saveClient(db, user.id, record, ids, localId);
      if (cloudId != null) clientIds[localId] = cloudId;
    }

    for (final record in files) {
      final localId = _localId(record);
      if (localId == null) continue;
      await _saveProperty(db, user.id, record, ids, localId);
    }

    for (final record in tasks) {
      final localId = _localId(record);
      if (localId == null) continue;
      await _saveFollowup(db, user.id, record, ids, localId, clientIds);
    }

    for (final record in activities) {
      final localId = _localId(record);
      if (localId == null) continue;
      await _saveActivity(db, user.id, record, ids, localId);
    }

    await prefs.setString(_mapKey, jsonEncode(ids));
  }

  static String? _localId(Map<String, dynamic> record) {
    final value = (record['recordId'] ?? '').toString().trim();
    return value.isEmpty ? null : value;
  }

  static Map<String, dynamic> _legacy(Map<String, dynamic> record) {
    final copy = Map<String, dynamic>.from(record);
    // Media files remain on the device until a dedicated secure media upload
    // flow is implemented; never upload device-local file paths as attachments.
    copy.remove('media');
    copy.remove('_recordKind');
    return copy;
  }

  static String _text(dynamic value) => (value ?? '').toString().trim();

  static String _digits(String value) {
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    const ar = '٠١٢٣٤٥٦٧٨٩';
    var result = value;
    for (var i = 0; i < 10; i++) {
      result = result.replaceAll(fa[i], '$i').replaceAll(ar[i], '$i');
    }
    return result;
  }

  static double? _number(dynamic raw) {
    final value = _digits(_text(raw))
        .replaceAll(',', '')
        .replaceAll('٬', '')
        .replaceAll('٫', '.')
        .replaceAll(RegExp(r'[^0-9.]'), '');
    return double.tryParse(value);
  }

  static int? _amount(dynamic raw) {
    final text = _digits(_text(raw)).replaceAll(',', '').replaceAll('٬', '');
    final direct = RegExp(r'[0-9]+(?:\.[0-9]+)?').firstMatch(text);
    if (direct == null) return null;
    final number = double.tryParse(direct.group(0)!);
    if (number == null) return null;
    final multiplier = text.contains('میلیارد')
        ? 1000000000
        : text.contains('میلیون')
            ? 1000000
            : text.contains('هزار')
                ? 1000
                : 1;
    return (number * multiplier).round();
  }

  static List<String> _areas(dynamic value) => _text(value)
      .split(RegExp(r'[،,؛]'))
      .map((item) => item.trim())
      .where((item) => item.isNotEmpty)
      .toSet()
      .toList();

  static String _phoneNormalized(dynamic value) =>
      _digits(_text(value)).replaceAll(RegExp(r'[^0-9]'), '');

  static DateTime? _jalaliDateTime(dynamic dateValue, dynamic timeValue) {
    final date = _digits(_text(dateValue));
    final time = _digits(_text(timeValue));
    final parts = date.split(RegExp(r'[-/]'));
    if (parts.length != 3) return DateTime.tryParse(date);
    final year = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final day = int.tryParse(parts[2]);
    if (year == null || month == null || day == null) return null;
    final clock = time.split(':');
    final hour = clock.isNotEmpty ? int.tryParse(clock[0]) ?? 0 : 0;
    final minute = clock.length > 1 ? int.tryParse(clock[1]) ?? 0 : 0;
    try {
      final gregorian = Jalali(year, month, day).toGregorian();
      return DateTime(gregorian.year, gregorian.month, gregorian.day, hour, minute);
    } catch (_) {
      return DateTime.tryParse(date);
    }
  }

  static Future<String?> _existingId(
    SupabaseClient db,
    String table,
    String ownerId,
    String localId,
  ) async {
    final row = await db.from(table)
        .select('id')
        .eq('owner_id', ownerId)
        .eq('local_record_id', localId)
        .maybeSingle();
    return row == null ? null : row['id'].toString();
  }

  static Future<String?> _writeOwned(
    SupabaseClient db,
    String table,
    String ownerId,
    String localId,
    Map<String, dynamic> ids,
    Map<String, dynamic> payload,
  ) async {
    final mapKey = '$table:$localId';
    final rememberedId = _text(ids[mapKey]);
    if (rememberedId.isNotEmpty) {
      // If the manager has reassigned this record, RLS intentionally makes it
      // invisible to the former owner; do not recreate it under the old owner.
      await db.from(table).update(payload).eq('id', rememberedId);
      return rememberedId;
    }

    final existingId = await _existingId(db, table, ownerId, localId);
    if (existingId != null) {
      await db.from(table).update(payload).eq('id', existingId);
      ids[mapKey] = existingId;
      return existingId;
    }

    final inserted = await db.from(table).insert(payload).select('id').single();
    final id = inserted['id'].toString();
    ids[mapKey] = id;
    return id;
  }

  static Future<String?> _saveClient(
    SupabaseClient db,
    String ownerId,
    Map<String, dynamic> r,
    Map<String, dynamic> ids,
    String localId,
  ) async {
    final category = _text(r['contactCategory']).toLowerCase();
    final clientType = category == 'owner'
        ? 'owner'
        : category == 'both'
            ? 'both'
            : 'buyer';
    final phone = _text(r['phone']);
    final now = DateTime.tryParse(_text(r['updatedAt'])) ?? DateTime.now();
    final payload = <String, dynamic>{
      'owner_id': ownerId,
      'full_name': _text(r['name']),
      'phone': phone,
      'phone_normalized': _phoneNormalized(phone),
      'client_type': clientType,
      'budget_min': null,
      'budget_max': _amount(r['budget']),
      'target_areas': _areas(r['preferredArea']),
      'requirements': _text(r['request']),
      'notes': _text(r['notes']),
      'source': _text(r['source']),
      'status': 'active',
      'updated_at': now.toUtc().toIso8601String(),
      'local_record_id': localId,
      'legacy_data': _legacy(r),
    };
    return _writeOwned(db, 'clients', ownerId, localId, ids, payload);
  }

  static Future<void> _saveProperty(
    SupabaseClient db,
    String ownerId,
    Map<String, dynamic> r,
    Map<String, dynamic> ids,
    String localId,
  ) async {
    final now = DateTime.tryParse(_text(r['updatedAt'])) ?? DateTime.now();
    final visibility = _text(r['visibility']) == 'public' ? 'public' : 'private';
    final features = _areas(r['features']);
    final payload = <String, dynamic>{
      'owner_id': ownerId,
      'visibility': visibility,
      'property_type': _text(r['propertyType']).isEmpty ? 'آپارتمان' : _text(r['propertyType']),
      'area_name': _text(r['address']),
      'address_text': _text(r['address']),
      'area_m2': _number(r['area']),
      'bedrooms': _number(r['bedrooms'])?.round(),
      'floor': _number(r['floor'])?.round(),
      'floors_total': _number(r['buildingFloors'])?.round(),
      'building_age': _number(r['buildingAge'])?.round(),
      'total_price': _amount(r['price']),
      'price_per_meter': _amount(r['pricePerMeter']),
      'features': features,
      'description': _text(r['voiceTranscript']).isNotEmpty
          ? _text(r['voiceTranscript'])
          : _text(r['features']),
      'status': r['archived'] == true ? 'archived' : 'active',
      'updated_at': now.toUtc().toIso8601String(),
      'local_record_id': localId,
      'legacy_data': _legacy(r),
    };
    await _writeOwned(db, 'property_files', ownerId, localId, ids, payload);
  }

  static Future<void> _saveFollowup(
    SupabaseClient db,
    String ownerId,
    Map<String, dynamic> r,
    Map<String, dynamic> ids,
    String localId,
    Map<String, String> clientIds,
  ) async {
    final due = _jalaliDateTime(r['date'], r['time']);
    final completed = r['completed'] == true;
    final customerLocalId = _text(r['customerRecordId']);
    final now = DateTime.tryParse(_text(r['updatedAt'])) ?? DateTime.now();
    final payload = <String, dynamic>{
      'owner_id': ownerId,
      'client_id': clientIds[customerLocalId],
      'title': _text(r['subject']).isEmpty ? 'پیگیری' : _text(r['subject']),
      'description': _text(r['description']),
      'due_at': due?.toUtc().toIso8601String(),
      'priority': 'normal',
      'status': completed ? 'completed' : 'pending',
      'result': _text(r['result']),
      'completed_at': DateTime.tryParse(_text(r['completedAt']))?.toUtc().toIso8601String(),
      'updated_at': now.toUtc().toIso8601String(),
      'local_record_id': localId,
      'legacy_data': _legacy(r),
    };
    await _writeOwned(db, 'followups', ownerId, localId, ids, payload);
  }

  static Future<void> _saveActivity(
    SupabaseClient db,
    String actorId,
    Map<String, dynamic> r,
    Map<String, dynamic> ids,
    String localId,
  ) async {
    final mapKey = 'activities:$localId';
    if (_text(ids[mapKey]).isNotEmpty) return; // Activity history is append-only.
    final existing = await db.from('activities')
        .select('id')
        .eq('actor_id', actorId)
        .eq('local_record_id', localId)
        .maybeSingle();
    if (existing != null) {
      ids[mapKey] = existing['id'].toString();
      return;
    }
    final occurred = DateTime.tryParse(_text(r['createdAt'])) ?? DateTime.now();
    final row = await db.from('activities').insert({
      'actor_id': actorId,
      'activity_type': _text(r['action']).isEmpty ? _text(r['category']) : _text(r['action']),
      'description': _text(r['description']),
      'occurred_at': occurred.toUtc().toIso8601String(),
      'local_record_id': localId,
      'metadata': _legacy(r),
    }).select('id').single();
    ids[mapKey] = row['id'].toString();
  }
}
