import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:shamsi_date/shamsi_date.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Bidirectional bridge between the adviser's local database and the central CRM.
/// Local records remain durable offline; Supabase RLS controls every cloud read/write.
class TajMahalCrmSync {
  TajMahalCrmSync._();

  static const _mapKey = 'taj_mahal_cloud_record_ids_v1';
  static const _lastSyncKey = 'taj_mahal_cloud_last_sync_v1';
  static const _lastFullSyncKey = 'taj_mahal_cloud_last_full_sync_v1';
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

  /// Pulls the records visible to this signed-in adviser and merges them into
  /// the existing local database. RLS remains the authority for visibility.
  /// Shared records are tagged read-only and are never pushed back as owned data.
  static Future<bool> pullAndMerge({
    required List<Map<String, dynamic>> files,
    required List<Map<String, dynamic>> clients,
    required List<Map<String, dynamic>> tasks,
    required List<Map<String, dynamic>> activities,
  }) async {
    final db = Supabase.instance.client;
    final user = db.auth.currentUser;
    if (user == null) return false;

    final prefs = await SharedPreferences.getInstance();
    final rawMap = prefs.getString(_mapKey);
    final ids = rawMap == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(jsonDecode(rawMap) as Map);
    final lastSync = DateTime.tryParse(prefs.getString(_lastSyncKey) ?? '');
    final lastFullSync = DateTime.tryParse(prefs.getString(_lastFullSyncKey) ?? '');
    final now = DateTime.now().toUtc();
    // Incremental pulls keep resume-time sync light. A complete paginated
    // reconciliation runs daily to detect reassignment or revoked visibility.
    final fullScan = lastSync == null || lastFullSync == null ||
        now.difference(lastFullSync.toUtc()) >= const Duration(hours: 24);
    final syncStartedAt = now.toIso8601String();

    Future<List<Map<String, dynamic>>> fetchAll(
      String table, String timestampColumn,
    ) async {
      const pageSize = 100;
      final all = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += pageSize) {
        final base = db.from(table).select();
        final filtered = fullScan ? base : base.gte(timestampColumn, lastSync!.toUtc().toIso8601String());
        final page = await filtered.order('id', ascending: true)
            .range(offset, offset + pageSize - 1);
        final rows = List<Map<String, dynamic>>.from(page);
        all.addAll(rows);
        if (rows.length < pageSize) break;
      }
      return all;
    }

    // Do not mutate local data until every cloud query has succeeded.
    final pulled = await Future.wait<List<Map<String, dynamic>>>([
      fetchAll('clients', 'updated_at'),
      fetchAll('property_files', 'updated_at'),
      fetchAll('followups', 'updated_at'),
      fetchAll('activities', 'occurred_at'),
    ]);

    String? mappedLocalId(String table, String cloudId) {
      final prefix = '$table:';
      for (final entry in ids.entries) {
        if (entry.key.startsWith(prefix) && _text(entry.value) == cloudId) {
          return entry.key.substring(prefix.length);
        }
      }
      return null;
    }

    DateTime stamp(dynamic value) =>
        DateTime.tryParse(_text(value)) ?? DateTime.fromMillisecondsSinceEpoch(0);

    Map<String, dynamic> restore(
      String table,
      Map<String, dynamic> row,
      String localId,
      Map<String, String> cloudClientLocalIds,
    ) {
      final raw = table == 'activities' ? row['metadata'] : row['legacy_data'];
      final record = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};

      if (record.isEmpty) {
        if (table == 'clients') {
          final areas = row['target_areas'];
          record.addAll({
            'name': row['full_name'] ?? '',
            'phone': row['phone'] ?? '',
            'contactCategory': row['client_type'] == 'owner'
                ? 'owner'
                : row['client_type'] == 'both' ? 'both' : 'client',
            'budget': row['budget_max']?.toString() ?? '',
            'preferredArea': areas is List ? areas.join('، ') : '',
            'request': row['requirements'] ?? '',
            'notes': row['notes'] ?? '',
            'source': row['source'] ?? '',
          });
        } else if (table == 'property_files') {
          final features = row['features'];
          record.addAll({
            'propertyType': row['property_type'] ?? 'آپارتمان',
            'address': row['address_text'] ?? row['area_name'] ?? '',
            'area': row['area_m2']?.toString() ?? '',
            'bedrooms': row['bedrooms']?.toString() ?? '',
            'floor': row['floor']?.toString() ?? '',
            'buildingFloors': row['floors_total']?.toString() ?? '',
            'buildingAge': row['building_age']?.toString() ?? '',
            'price': row['total_price']?.toString() ?? '',
            'pricePerMeter': row['price_per_meter']?.toString() ?? '',
            'features': features is List ? features.join('، ') : '',
            'visibility': row['visibility'] ?? 'private',
            'archived': row['status'] == 'archived',
          });
        } else if (table == 'followups') {
          final due = DateTime.tryParse(_text(row['due_at']));
          var date = '';
          var time = '';
          if (due != null) {
            final localDue = due.toLocal();
            final j = Jalali.fromDateTime(localDue);
            date = j.year.toString().padLeft(4, '0') + '-' +
                j.month.toString().padLeft(2, '0') + '-' +
                j.day.toString().padLeft(2, '0');
            time = localDue.hour.toString().padLeft(2, '0') + ':' +
                localDue.minute.toString().padLeft(2, '0');
          }
          record.addAll({
            'subject': row['title'] ?? 'پیگیری',
            'description': row['description'] ?? '',
            'date': date,
            'time': time,
            'completed': row['status'] == 'completed',
            'result': row['result'] ?? '',
            'priority': row['priority'] ?? 'normal',
            'customerRecordId': cloudClientLocalIds[_text(row['client_id'])] ?? '',
          });
        } else {
          record.addAll({
            'action': row['activity_type'] ?? '',
            'description': row['description'] ?? '',
            'createdAt': row['occurred_at'] ?? '',
          });
        }
      }

      record['recordId'] = localId;
      record.putIfAbsent(
        'updatedAt',
        () => _text(row['updated_at']).isNotEmpty
            ? row['updated_at']
            : (row['occurred_at'] ?? row['created_at'] ?? ''),
      );
      if (table == 'followups') {
        record['completed'] = row['status'] == 'completed';
        record['result'] ??= row['result'] ?? '';
        final clientId = _text(row['client_id']);
        if (clientId.isNotEmpty && cloudClientLocalIds.containsKey(clientId)) {
          record['customerRecordId'] = cloudClientLocalIds[clientId];
        }
      }
      return record;
    }

    bool merge(
      List<Map<String, dynamic>> target,
      Map<String, dynamic> remote,
      String localId,
      String cloudId,
      bool readOnly,
    ) {
      final incoming = Map<String, dynamic>.from(remote)
        ..['recordId'] = localId
        ..['_cloudSourceId'] = cloudId;
      if (readOnly) {
        incoming['_cloudReadOnly'] = true;
      } else {
        incoming.remove('_cloudReadOnly');
        incoming.remove('_cloudSourceId');
      }
      final index = target.indexWhere((item) => _text(item['recordId']) == localId);
      if (index < 0) {
        target.add(incoming);
        return true;
      }
      final local = target[index];
      final localIsNewer = stamp(local['updatedAt'] ?? local['createdAt'])
          .isAfter(stamp(incoming['updatedAt'] ?? incoming['createdAt']));
      if (readOnly || !localIsNewer) {
        // Preserve device-local media and reminder IDs; neither is stored in
        // the central database and neither should be erased by a cloud refresh.
        if (local['media'] is List && (incoming['media'] is! List || (incoming['media'] as List).isEmpty)) {
          incoming['media'] = local['media'];
        }
        if (local['alarmId'] is int) incoming['alarmId'] = local['alarmId'];
        target[index] = incoming;
        return true;
      }
      // A manager may reassign a previously shared record to this adviser.
      // Keep newer local edits, but clear the old read-only marker so the
      // now-authorized owner can upload those edits on the next push.
      if (!readOnly) {
        local.remove('_cloudReadOnly');
        local.remove('_cloudAccessLost');
        local['_cloudSourceId'] = cloudId;
      }
      return false;
    }

    var changed = false;
    final visible = <String, Set<String>>{
      'clients': <String>{},
      'property_files': <String>{},
      'followups': <String>{},
      'activities': <String>{},
    };
    final cloudClientLocalIds = <String, String>{};
    for (final entry in ids.entries) {
      if (entry.key.startsWith('clients:')) {
        cloudClientLocalIds[_text(entry.value)] = entry.key.substring('clients:'.length);
      }
    }
    for (final record in clients) {
      final cloudId = _text(record['_cloudSourceId']);
      final localId = _text(record['recordId']);
      if (cloudId.isNotEmpty && localId.isNotEmpty) cloudClientLocalIds[cloudId] = localId;
    }

    for (final row in pulled[0]) {
      final cloudId = _text(row['id']);
      if (cloudId.isEmpty) continue;
      final ownerId = _text(row['owner_id']);
      final readOnly = ownerId != user.id;
      final localId = readOnly
          ? (mappedLocalId('clients', cloudId) ?? 'cloud:$cloudId')
          : (_text(row['local_record_id']).isNotEmpty
              ? _text(row['local_record_id'])
              : (mappedLocalId('clients', cloudId) ?? cloudId));
      visible['clients']!.add(cloudId);
      cloudClientLocalIds[cloudId] = localId;
      if (!readOnly) ids['clients:$localId'] = cloudId;
      final record = restore('clients', row, localId, cloudClientLocalIds);
      if (merge(clients, record, localId, cloudId, readOnly)) changed = true;
    }

    for (final row in pulled[1]) {
      final cloudId = _text(row['id']);
      if (cloudId.isEmpty) continue;
      final ownerId = _text(row['owner_id']);
      final readOnly = ownerId != user.id;
      final localId = readOnly
          ? (mappedLocalId('property_files', cloudId) ?? 'cloud:$cloudId')
          : (_text(row['local_record_id']).isNotEmpty
              ? _text(row['local_record_id'])
              : (mappedLocalId('property_files', cloudId) ?? cloudId));
      visible['property_files']!.add(cloudId);
      if (!readOnly) ids['property_files:$localId'] = cloudId;
      final record = restore('property_files', row, localId, cloudClientLocalIds);
      if (merge(files, record, localId, cloudId, readOnly)) changed = true;
    }

    for (final row in pulled[2]) {
      final cloudId = _text(row['id']);
      if (cloudId.isEmpty) continue;
      final ownerId = _text(row['owner_id']);
      final readOnly = ownerId != user.id;
      final localId = readOnly
          ? (mappedLocalId('followups', cloudId) ?? 'cloud:$cloudId')
          : (_text(row['local_record_id']).isNotEmpty
              ? _text(row['local_record_id'])
              : (mappedLocalId('followups', cloudId) ?? cloudId));
      visible['followups']!.add(cloudId);
      if (!readOnly) ids['followups:$localId'] = cloudId;
      final record = restore('followups', row, localId, cloudClientLocalIds);
      if (merge(tasks, record, localId, cloudId, readOnly)) changed = true;
    }

    for (final row in pulled[3]) {
      final cloudId = _text(row['id']);
      if (cloudId.isEmpty) continue;
      final actorId = _text(row['actor_id']);
      final readOnly = actorId != user.id;
      final localId = readOnly
          ? (mappedLocalId('activities', cloudId) ?? 'cloud:$cloudId')
          : (_text(row['local_record_id']).isNotEmpty
              ? _text(row['local_record_id'])
              : (mappedLocalId('activities', cloudId) ?? cloudId));
      visible['activities']!.add(cloudId);
      if (!readOnly) ids['activities:$localId'] = cloudId;
      final record = restore('activities', row, localId, cloudClientLocalIds);
      if (merge(activities, record, localId, cloudId, readOnly)) changed = true;
    }

    // Never silently delete a local record when access is revoked or a cloud
    // row disappears. Keep the local backup, mark it read-only and prevent
    // further uploads until the server makes it visible again.
    void markAccessLost(String table, List<Map<String, dynamic>> target) {
      final visibleIds = visible[table]!;
      for (final item in target) {
        final localId = _text(item['recordId']);
        final mapKey = '$table:$localId';
        final cloudId = _text(item['_cloudSourceId']).isNotEmpty
            ? _text(item['_cloudSourceId'])
            : _text(ids[mapKey]);
        if (cloudId.isEmpty) continue;
        if (!visibleIds.contains(cloudId)) {
          if (item['_cloudAccessLost'] != true || item['_cloudReadOnly'] != true) {
            changed = true;
          }
          item['_cloudAccessLost'] = true;
          item['_cloudReadOnly'] = true;
          item['_cloudSourceId'] = cloudId;
        } else if (item.remove('_cloudAccessLost') != null) {
          changed = true;
        }
      }
    }

    if (fullScan) {
      markAccessLost('clients', clients);
      markAccessLost('property_files', files);
      markAccessLost('followups', tasks);
      markAccessLost('activities', activities);
    }
    await prefs.setString(_mapKey, jsonEncode(ids));
    await prefs.setString(_lastSyncKey, syncStartedAt);
    if (fullScan) await prefs.setString(_lastFullSyncKey, syncStartedAt);
    return changed;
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
      if (record['isDraft'] == true || record['_cloudAccessLost'] == true) continue;
      final localId = _localId(record);
      if (record['_cloudReadOnly'] == true) {
        final cloudId = _text(record['_cloudSourceId']);
        if (localId != null && cloudId.isNotEmpty) clientIds[localId] = cloudId;
        continue;
      }
      if (localId == null) continue;
      final cloudId = await _saveClient(db, user.id, record, ids, localId);
      if (cloudId != null) clientIds[localId] = cloudId;
    }

    for (final record in files) {
      if (record['_cloudReadOnly'] == true || record['_cloudAccessLost'] == true) continue;
      final localId = _localId(record);
      if (localId == null) continue;
      await _saveProperty(db, user.id, record, ids, localId);
    }

    for (final record in tasks) {
      if (record['_cloudReadOnly'] == true || record['_cloudAccessLost'] == true) continue;
      final localId = _localId(record);
      if (localId == null) continue;
      await _saveFollowup(db, user.id, record, ids, localId, clientIds);
    }

    for (final record in activities) {
      if (record['_cloudReadOnly'] == true || record['_cloudAccessLost'] == true) continue;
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
    copy.remove('_cloudReadOnly');
    copy.remove('_cloudSourceId');
    copy.remove('_cloudAccessLost');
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
      // Request the changed row back so a zero-row RLS update is never reported
      // as a successful cloud save.
      final updated = await db.from(table).update(payload)
          .eq('id', rememberedId).select('id').maybeSingle();
      return updated == null ? null : updated['id'].toString();
    }

    final existingId = await _existingId(db, table, ownerId, localId);
    if (existingId != null) {
      final updated = await db.from(table).update(payload)
          .eq('id', existingId).select('id').maybeSingle();
      if (updated == null) return null;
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
    // The cloud schema requires a due_at value. Keep undated local drafts on
    // this device instead of aborting the rest of the batch with a DB error.
    if (due == null) return;
    final completed = r['completed'] == true;
    final rawPriority = _text(r['priority']).toLowerCase();
    final priority = const ['low', 'normal', 'high', 'urgent'].contains(rawPriority)
        ? rawPriority
        : 'normal';
    final customerLocalId = _text(r['customerRecordId']);
    final now = DateTime.tryParse(_text(r['updatedAt'])) ?? DateTime.now();
    final payload = <String, dynamic>{
      'owner_id': ownerId,
      'client_id': clientIds[customerLocalId],
      'title': _text(r['subject']).isEmpty ? 'پیگیری' : _text(r['subject']),
      'description': _text(r['description']),
      'due_at': due?.toUtc().toIso8601String(),
      'priority': priority,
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
