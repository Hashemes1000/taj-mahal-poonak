import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'services/taj_mahal_supabase.dart';

/// Adds an optional authenticated CRM entry point without blocking the
/// existing offline workflow.
class TajMahalAccessGate extends StatefulWidget {
  const TajMahalAccessGate({super.key, required this.offlineAppBuilder});

  final WidgetBuilder offlineAppBuilder;

  @override
  State<TajMahalAccessGate> createState() => _TajMahalAccessGateState();
}

class _TajMahalAccessGateState extends State<TajMahalAccessGate> {
  bool _offlineMode = false;

  @override
  Widget build(BuildContext context) {
    if (_offlineMode) return widget.offlineAppBuilder(context);
    if (!TajMahalSupabase.isInitialized) {
      return _AccessProblem(
        message: 'اتصال سامانه آماده نشد. می‌توانید فعلاً آفلاین ادامه دهید.',
        onOffline: () => setState(() => _offlineMode = true),
      );
    }

    return StreamBuilder<AuthState>(
      stream: TajMahalSupabase.authChanges,
      builder: (context, authSnapshot) {
        final user = TajMahalSupabase.currentUser;
        if (user == null) {
          return _SignInPage(onOffline: () => setState(() => _offlineMode = true));
        }
        return FutureBuilder<Map<String, dynamic>?>(
          key: ValueKey(user.id),
          future: TajMahalSupabase.loadMyProfile(),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const _GateLoading();
            }
            if (snapshot.hasError || snapshot.data == null) {
              return _AccessProblem(
                message: snapshot.hasError
                    ? _friendlyError(snapshot.error)
                    : 'برای این حساب، پرونده کاربری فعالی پیدا نشد.',
                onOffline: () => setState(() => _offlineMode = true),
                onSignOut: TajMahalSupabase.signOut,
              );
            }
            final role = snapshot.data!['role']?.toString();
            if (role != 'adviser') {
              return _AccessProblem(
                message: role == 'manager'
                    ? 'این حساب مدیر است؛ برای ورود مدیر باید از برنامه مدیریت استفاده کنید.'
                    : 'سطح دسترسی این حساب برای برنامه مشاوران معتبر نیست.',
                onOffline: () => setState(() => _offlineMode = true),
                onSignOut: TajMahalSupabase.signOut,
              );
            }
            return widget.offlineAppBuilder(context);
          },
        );
      },
    );
  }

  String _friendlyError(Object? error) {
    if (error is AuthException) return error.message;
    return 'ارتباط با سامانه برقرار نشد. اینترنت را بررسی کنید یا آفلاین ادامه دهید.';
  }
}

class _SignInPage extends StatefulWidget {
  const _SignInPage({required this.onOffline});
  final VoidCallback onOffline;

  @override
  State<_SignInPage> createState() => _SignInPageState();
}

class _SignInPageState extends State<_SignInPage> {
  final _phone = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  bool _hidePassword = true;
  String? _error;

  @override
  void dispose() {
    _phone.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    if (_phone.text.trim().isEmpty || _password.text.isEmpty) {
      setState(() => _error = 'شماره موبایل و رمز عبور را وارد کنید.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      await TajMahalSupabase.signInWithPhone(
        phone: _phone.text.trim(),
        password: _password.text,
      );
      final profile = await TajMahalSupabase.loadMyProfile();
      if (profile == null) {
        await TajMahalSupabase.signOut();
        throw const AuthException('حساب کاربری شما در فهرست مشاوران ثبت نشده است.');
      }
      if (profile['role'] != 'adviser') {
        await TajMahalSupabase.signOut();
        throw const AuthException('این حساب، حساب مشاور نیست. از برنامه متناسب با نقش خود استفاده کنید.');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e is AuthException
          ? e.message
          : 'ورود انجام نشد. شماره، رمز عبور و اتصال اینترنت را بررسی کنید.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    const green = Color(0xFF167C68);
    const tiffany = Color(0xFF81D8D0);
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFFD2E0D7),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Card(
                  color: Colors.white,
                  elevation: 3,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 76,
                          height: 76,
                          decoration: const BoxDecoration(color: tiffany, shape: BoxShape.circle),
                          child: const Icon(Icons.apartment_rounded, size: 40, color: Color(0xFF163B36)),
                        ),
                        const SizedBox(height: 16),
                        const Text('تاج محل پونک', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Color(0xFF163B36))),
                        const SizedBox(height: 6),
                        const Text('ورود مشاوران به سامانه مرکزی', style: TextStyle(color: Color(0xFF587067))),
                        const SizedBox(height: 26),
                        TextField(
                          controller: _phone,
                          keyboardType: TextInputType.phone,
                          textDirection: TextDirection.ltr,
                          textAlign: TextAlign.right,
                          decoration: const InputDecoration(
                            labelText: 'شماره موبایل',
                            hintText: '09xxxxxxxxx',
                            prefixIcon: Icon(Icons.phone_android),
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 14),
                        TextField(
                          controller: _password,
                          obscureText: _hidePassword,
                          textDirection: TextDirection.ltr,
                          decoration: InputDecoration(
                            labelText: 'رمز عبور',
                            prefixIcon: const Icon(Icons.lock_outline),
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              onPressed: () => setState(() => _hidePassword = !_hidePassword),
                              icon: Icon(_hidePassword ? Icons.visibility : Icons.visibility_off),
                            ),
                          ),
                          onSubmitted: (_) => _busy ? null : _signIn(),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 14),
                          Align(
                            alignment: Alignment.centerRight,
                            child: Text(_error!, style: const TextStyle(color: Colors.red, fontSize: 13)),
                          ),
                        ],
                        const SizedBox(height: 20),
                        SizedBox(
                          width: double.infinity,
                          height: 50,
                          child: FilledButton(
                            style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white),
                            onPressed: _busy ? null : _signIn,
                            child: _busy
                                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                                : const Text('ورود به حساب مشاور', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextButton.icon(
                          onPressed: _busy ? null : widget.onOffline,
                          icon: const Icon(Icons.cloud_off_outlined),
                          label: const Text('فعلاً ادامه به‌صورت آفلاین'),
                        ),
                        const SizedBox(height: 4),
                        const Text('ساخت حساب توسط مدیر سامانه انجام می‌شود.', style: TextStyle(fontSize: 11, color: Color(0xFF71847C))),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GateLoading extends StatelessWidget {
  const _GateLoading();

  @override
  Widget build(BuildContext context) => const Scaffold(
    backgroundColor: Color(0xFFD2E0D7),
    body: Center(child: CircularProgressIndicator(color: Color(0xFF167C68))),
  );
}

class _AccessProblem extends StatelessWidget {
  const _AccessProblem({required this.message, required this.onOffline, this.onSignOut});
  final String message;
  final VoidCallback onOffline;
  final Future<void> Function()? onSignOut;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFFD2E0D7),
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.info_outline, size: 42, color: Color(0xFF167C68)),
              const SizedBox(height: 12),
              const Text('ورود به سامانه', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              const SizedBox(height: 10),
              Text(message, textAlign: TextAlign.center),
              const SizedBox(height: 18),
              FilledButton(onPressed: onOffline, child: const Text('ادامه آفلاین')),
              if (onSignOut != null)
                TextButton(onPressed: () async { await onSignOut!(); }, child: const Text('خروج از حساب')),
            ]),
          ),
        ),
      ),
    ),
  );
}
