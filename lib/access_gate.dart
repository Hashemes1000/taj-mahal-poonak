import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'services/taj_mahal_supabase.dart';

/// The adviser application is closed by default: only a valid server session
/// with an active adviser profile can enter the local CRM.
class TajMahalAccessGate extends StatelessWidget {
  const TajMahalAccessGate({super.key, required this.offlineAppBuilder});
  final WidgetBuilder offlineAppBuilder;

  @override
  Widget build(BuildContext context) {
    if (!TajMahalSupabase.isInitialized) {
      return const _AccessProblem(message: 'اتصال امن سامانه برقرار نشد. برای ورود، اینترنت را بررسی کنید.');
    }
    return StreamBuilder<AuthState>(
      stream: TajMahalSupabase.authChanges,
      builder: (context, authSnapshot) {
        final user = TajMahalSupabase.currentUser;
        if (user == null) return _SignInPage(offlineAppBuilder: offlineAppBuilder);
        return FutureBuilder<Map<String, dynamic>?>(
          key: ValueKey(user.id),
          future: TajMahalSupabase.loadMyProfile(),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) return const _GateLoading();
            if (snapshot.hasError || snapshot.data == null) {
              return _AccessProblem(
                message: snapshot.hasError ? _friendlyError(snapshot.error) : 'حساب فعال و مجاز پیدا نشد.',
                onSignOut: TajMahalSupabase.signOut,
              );
            }
            if (snapshot.data!['role'] != 'adviser') {
              return _AccessProblem(
                message: snapshot.data!['role'] == 'manager'
                    ? 'این حساب مدیر است؛ از برنامه مدیریت استفاده کنید.'
                    : 'این حساب اجازه ورود به برنامه مشاوران را ندارد.',
                onSignOut: TajMahalSupabase.signOut,
              );
            }
            if (snapshot.data!['is_active'] != true) {
              return _AccessProblem(message: 'حساب شما غیرفعال شده است.', onSignOut: TajMahalSupabase.signOut);
            }
            return offlineAppBuilder(context);
          },
        );
      },
    );
  }
}

String _friendlyError(Object? error) {
  if (error is AuthException) return error.message;
  return 'ارتباط با سامانه برقرار نشد. اینترنت را بررسی و دوباره تلاش کنید.';
}

class _SignInPage extends StatefulWidget {
  const _SignInPage({required this.offlineAppBuilder});
  final WidgetBuilder offlineAppBuilder;
  @override
  State<_SignInPage> createState() => _SignInPageState();
}

class _SignInPageState extends State<_SignInPage> {
  late final Future<Map<String, dynamic>?> _cachedProfile;
  final _phone = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();
  bool _busy = false, _hidePassword = true, _activationMode = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _cachedProfile = TajMahalSupabase.loadCachedAdviserProfile();
  }

  @override
  void dispose() {
    _phone.dispose(); _password.dispose(); _code.dispose(); super.dispose();
  }

  Future<void> _submit() async {
    if (_phone.text.trim().isEmpty || _password.text.isEmpty ||
        (_activationMode && _code.text.trim().isEmpty)) {
      setState(() => _error = 'همه موارد خواسته‌شده را وارد کنید.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      if (_activationMode) {
        await TajMahalSupabase.client.functions.invoke(
          'redeem-adviser-code',
          body: {
            'code': _code.text.trim(),
            'phone': TajMahalSupabase.normalizeIranianPhone(_phone.text),
            'password': _password.text,
          },
        );
      }
      await TajMahalSupabase.signInWithPhone(
        phone: _phone.text.trim(),
        password: _password.text,
      );
      final profile = await TajMahalSupabase.loadMyProfile();
      if (profile == null || profile['role'] != 'adviser' || profile['is_active'] != true) {
        await TajMahalSupabase.signOut();
        throw const AuthException('حساب فعال مشاور برای این شماره پیدا نشد.');
      }
    } on FunctionException catch (e) {
      if (mounted) setState(() => _error = e.details?.toString() ?? e.reasonPhrase ?? 'فعال‌سازی انجام نشد.');
    } catch (e) {
      if (mounted) setState(() => _error = e is AuthException
          ? e.message
          : 'ورود یا فعال‌سازی انجام نشد. شماره، کد و رمز عبور را بررسی کنید.');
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
                          width: 76, height: 76,
                          decoration: const BoxDecoration(color: tiffany, shape: BoxShape.circle),
                          child: const Icon(Icons.apartment_rounded, size: 40, color: Color(0xFF163B36)),
                        ),
                        const SizedBox(height: 16),
                        const Text('تاج محل پونک', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Color(0xFF163B36))),
                        const SizedBox(height: 6),
                        Text(_activationMode ? 'فعال‌سازی با کد اختصاصی دفتر' : 'ورود مشاوران به سامانه مرکزی',
                          style: const TextStyle(color: Color(0xFF587067))),
                        const SizedBox(height: 24),
                        if (_activationMode) ...[
                          TextField(
                            controller: _code, textDirection: TextDirection.ltr,
                            decoration: const InputDecoration(labelText: 'کد فعال‌سازی', hintText: 'TM-XXXX-XXXX-XXXX-XXXX',
                              prefixIcon: Icon(Icons.key), border: OutlineInputBorder()),
                          ),
                          const SizedBox(height: 14),
                        ],
                        TextField(
                          controller: _phone, keyboardType: TextInputType.phone, textDirection: TextDirection.ltr,
                          decoration: const InputDecoration(labelText: 'شماره موبایل', hintText: '09xxxxxxxxx',
                            prefixIcon: Icon(Icons.phone_android), border: OutlineInputBorder()),
                        ),
                        const SizedBox(height: 14),
                        TextField(
                          controller: _password, obscureText: _hidePassword, textDirection: TextDirection.ltr,
                          decoration: InputDecoration(
                            labelText: _activationMode ? 'انتخاب رمز عبور (حداقل ۱۰ نویسه)' : 'رمز عبور',
                            prefixIcon: const Icon(Icons.lock_outline), border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              onPressed: () => setState(() => _hidePassword = !_hidePassword),
                              icon: Icon(_hidePassword ? Icons.visibility : Icons.visibility_off),
                            ),
                          ),
                          onSubmitted: (_) => _busy ? null : _submit(),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 14),
                          Align(alignment: Alignment.centerRight,
                            child: Text(_error!, style: const TextStyle(color: Colors.red, fontSize: 13))),
                        ],
                        const SizedBox(height: 20),
                        SizedBox(
                          width: double.infinity, height: 50,
                          child: FilledButton(
                            style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white),
                            onPressed: _busy ? null : _submit,
                            child: _busy
                              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                              : Text(_activationMode ? 'فعال‌سازی و ورود' : 'ورود به حساب مشاور',
                                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextButton(
                          onPressed: _busy ? null : () => setState(() { _activationMode = !_activationMode; _error = null; }),
                          child: Text(_activationMode ? 'قبلاً حساب دارم؛ ورود' : 'کد فعال‌سازی دارم؛ ثبت و فعال‌سازی حساب'),
                        ),
                        FutureBuilder<Map<String, dynamic>?>(
                          future: _cachedProfile,
                          builder: (context, cached) {
                            if (cached.data == null) return const SizedBox.shrink();
                            return Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: OutlinedButton.icon(
                                onPressed: _busy ? null : () {
                                  TajMahalSupabase.enterOfflineMode();
                                  Navigator.of(context).pushReplacement(MaterialPageRoute(
                                    builder: widget.offlineAppBuilder,
                                  ));
                                },
                                icon: const Icon(Icons.offline_bolt_outlined),
                                label: const Text('ادامه آفلاین با اطلاعات همین گوشی'),
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 4),
                        const Text('صدور کد فقط از پنل مدیر دفتر انجام می‌شود.',
                          style: TextStyle(fontSize: 11, color: Color(0xFF71847C))),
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
  const _AccessProblem({required this.message, this.onSignOut});
  final String message;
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
              const Icon(Icons.lock_outline, size: 42, color: Color(0xFF167C68)),
              const SizedBox(height: 12),
              const Text('ورود امن به سامانه', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              const SizedBox(height: 10),
              Text(message, textAlign: TextAlign.center),
              if (onSignOut != null) ...[
                const SizedBox(height: 18),
                FilledButton(onPressed: () async { await onSignOut!(); }, child: const Text('خروج از حساب')),
              ],
            ]),
          ),
        ),
      ),
    ),
  );
}
