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

  static bool _initialized = false;
  static bool get isInitialized => _initialized;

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

    final row = await client
        .from('profiles')
        .select('id, full_name, phone, role, is_active')
        .eq('id', user.id)
        .maybeSingle();

    if (row == null) return null;
    if (row['is_active'] != true) {
      await client.auth.signOut();
      throw const AuthException('حساب کاربری شما غیرفعال است.');
    }
    return Map<String, dynamic>.from(row);
  }

  static Future<void> signOut() => client.auth.signOut();
}
