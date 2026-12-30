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

  /// Adviser accounts are provisioned by the manager; public sign-up is not
  /// exposed in the mobile app.
  static Future<AuthResponse> signInWithPhone({
    required String phone,
    required String password,
  }) {
    return client.auth.signInWithPassword(
      phone: phone.trim(),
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
