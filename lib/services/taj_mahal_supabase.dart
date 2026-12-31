import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Central CRM connection for the adviser application.
///
/// The publishable key is intended for client applications. Database access is
/// protected by Supabase Auth and Row Level Security; never put a service-role
/// key in this app.
class TajMahalSupabase {
  TajMahalSupabase._();

  static const String projectUrl = 'https://ltgkeuqernswusnxlujl.supabase.co';
  static const String publishableKey =
      'sb_publishable_VjJrulfquiBxBNw4q5Lauw_gLg1RO4w';

  static const String _cachedProfileKey = 'taj_mahal_last_verified_adviser_v1';
  static bool _initialized = false;
  static bool _offlineMode = false;
  static bool get isInitialized => _initialized;
  static bool get isOfflineMode => _offlineMode;
  static void enterOfflineMode() => _offlineMode = true;

  static SupabaseClient get client => Supabase.instance.client;

  static Future<void> initialize() async {
    await Supabase.initialize(
      url: projectUrl,
      publishableKey: publishableKey,
      authOptions: const FlutterAuthClientOptions(
        authFlowType: AuthFlowType.pkce,
      ),
    );
    _initialized = true;
  }

  static User? get currentUser => client.auth.currentUser;

  static Stream<AuthState> get authChanges => client.auth.onAuthStateChange;


  /// Normalize Iranian phone numbers to the E.164 format used by Supabase Auth.
  /// Accepts Persian/Arabic numerals and common local 09xx / 98 / 0098 forms.
  static String normalizeIranianPhone(String value) {
    const persian = '۰۱۲۳۴۵۶۷۸۹';
    const arabic = '٠١٢٣٤٥٦٧٨٩';
    final ascii = value.replaceAllMapped(RegExp(r'[۰-۹٠-٩]'), (match) {
      final digit = match.group(0)!;
      final p = persian.indexOf(digit);
      if (p >= 0) return p.toString();
      final a = arabic.indexOf(digit);
      return a >= 0 ? a.toString() : digit;
    });
    final cleaned = ascii.replaceAll(RegExp(r'[^0-9+]'), '');
    if (cleaned.startsWith('+')) return cleaned;
    final digits = cleaned.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.startsWith('0098')) return '+' + digits.substring(2);
    if (digits.startsWith('98')) return '+' + digits;
    if (digits.startsWith('0') && digits.length == 11) {
      return '+98' + digits.substring(1);
    }
    if (digits.length == 10 && digits.startsWith('9')) return '+98' + digits;
    return digits;
  }

  /// Adviser accounts are provisioned by the manager; public sign-up is not
  /// exposed in the mobile app.
  static Future<AuthResponse> signInWithPhone({
    required String phone,
    required String password,
  }) {
    return client.auth.signInWithPassword(
      phone: normalizeIranianPhone(phone),
      password: password,
    );
  }

  static Future<Map<String, dynamic>?> loadMyProfile() async {
    final user = currentUser;
    if (user == null) return null;

    try {
      final row = await client
          .from('profiles')
          .select('id, full_name, phone, role, is_active')
          .eq('id', user.id)
          .maybeSingle();

      if (row == null) {
        await _clearCachedProfile();
        return null;
      }
      final profile = Map<String, dynamic>.from(row);
      _offlineMode = false;
      if (profile['role'] != 'adviser' || profile['is_active'] != true) {
        await _clearCachedProfile();
        await client.auth.signOut();
        if (profile['is_active'] != true) {
          throw const AuthException('حساب کاربری شما غیرفعال است.');
        }
        return profile;
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cachedProfileKey, jsonEncode({
        ...profile,
        'validated_at': DateTime.now().toUtc().toIso8601String(),
      }));
      return profile;
    } on SocketException {
      _offlineMode = true;
      final cached = await loadCachedAdviserProfile();
      if (cached != null && cached['id'] == user.id) {
        return {...cached, 'offline_mode': true};
      }
      rethrow;
    } on TimeoutException {
      _offlineMode = true;
      final cached = await loadCachedAdviserProfile();
      if (cached != null && cached['id'] == user.id) {
        return {...cached, 'offline_mode': true};
      }
      rethrow;
    }
  }

  /// Returns a recently server-verified adviser profile for local-only access.
  /// This cache never grants backend permissions; without a live Auth session,
  /// all CRM writes and reads remain disabled by Supabase RLS.
  static Future<Map<String, dynamic>?> loadCachedAdviserProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_cachedProfileKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final profile = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      if (profile['role'] != 'adviser' || profile['is_active'] != true) return null;
      final validatedAt = DateTime.tryParse((profile['validated_at'] ?? '').toString());
      if (validatedAt == null ||
          DateTime.now().toUtc().difference(validatedAt.toUtc()) > const Duration(days: 30)) {
        return null;
      }
      return profile;
    } catch (_) {
      await _clearCachedProfile();
      return null;
    }
  }

  static Future<void> _clearCachedProfile() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cachedProfileKey);
  }

  static Future<void> signOut() async {
    await client.auth.signOut();
    await _clearCachedProfile();
  }
}
