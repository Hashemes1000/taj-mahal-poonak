import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const projectUrl = 'https://ltgkeuqernswusnxlujl.supabase.co';
const publishableKey = 'sb_publishable_VjJrulfquiBxBNw4q5Lauw_gLg1RO4w';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(url: projectUrl, publishableKey: publishableKey);
  runApp(const ManagerApp());
}

class ManagerApp extends StatelessWidget {
  const ManagerApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'مدیریت تاج محل پونک',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(useMaterial3: true, colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF167C68))),
    home: const ManagerGate(),
  );
}

class ManagerGate extends StatefulWidget {
  const ManagerGate({super.key});
  @override
  State<ManagerGate> createState() => _ManagerGateState();
}

class _ManagerGateState extends State<ManagerGate> {
  late Future<Map<String,dynamic>?> profileFuture;

  @override
  void initState() {
    super.initState();
    profileFuture = _loadManager();
  }

  Future<Map<String,dynamic>?> _loadManager() async {
    final auth = Supabase.instance.client.auth;
    final user = auth.currentUser;
    if (user == null) return null;
    final profile = await Supabase.instance.client.from('profiles')
      .select('full_name,role,is_active').eq('id',user.id).maybeSingle();
    if (profile == null || profile['role'] != 'manager' || profile['is_active'] != true) {
      await auth.signOut();
      return null;
    }
    return Map<String,dynamic>.from(profile);
  }

  @override
  Widget build(BuildContext context) {
    if (Supabase.instance.client.auth.currentUser == null) return const LoginPage();
    return FutureBuilder<Map<String,dynamic>?>(
      future: profileFuture,
      builder: (context,snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(body:Center(child:CircularProgressIndicator()));
        }
        if (snapshot.hasError) {
          return Scaffold(body:Center(child:Padding(
            padding:const EdgeInsets.all(24),
            child:Column(mainAxisSize:MainAxisSize.min,children:[
              const Text('بررسی نشست مدیر به سرور انجام نشد. اتصال اینترنت را بررسی کنید.'),
              const SizedBox(height:12),
              FilledButton(onPressed:()=>setState(()=>profileFuture=_loadManager()),child:const Text('تلاش دوباره')),
              TextButton(onPressed:() async {
                await Supabase.instance.client.auth.signOut();
                if(mounted)setState(()=>profileFuture=Future.value(null));
              },child:const Text('خروج از حساب')),
            ]),
          )));
        }
        final profile=snapshot.data;
        if(profile==null)return const LoginPage();
        return ManagerPage(managerName:(profile['full_name']??'مدیر').toString());
      },
    );
  }
}

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}
class _LoginPageState extends State<LoginPage> {
  final identifier = TextEditingController();
  final password = TextEditingController();
  bool busy = false, hide = true;
  String? error;

  Future<void> login() async {
    if (identifier.text.trim().isEmpty || password.text.isEmpty) {
      setState(() => error = 'ایمیل یا شماره موبایل و رمز عبور را وارد کنید.');
      return;
    }
    setState(() { busy = true; error = null; });
    try {
      final auth = Supabase.instance.client.auth;
      final loginId = identifier.text.trim();
      if (loginId.contains('@')) {
        await auth.signInWithPassword(email: loginId, password: password.text);
      } else {
        await auth.signInWithPassword(phone: loginId, password: password.text);
      }
      final user = auth.currentUser;
      if (user == null) throw Exception('ورود انجام نشد.');
      final p = await Supabase.instance.client.from('profiles')
        .select('full_name,role,is_active').eq('id', user.id).maybeSingle();
      if (p == null || p['role'] != 'manager' || p['is_active'] != true) {
        await auth.signOut();
        throw Exception('این حساب دسترسی مدیریت ندارد یا غیرفعال است.');
      }
      if (!mounted) return;
      Navigator.pushReplacement(context, MaterialPageRoute(
        builder: (_) => ManagerPage(managerName: (p['full_name'] ?? 'مدیر').toString())));
    } on AuthException catch (e) {
      setState(() => error = e.message);
    } catch (e) {
      setState(() => error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() { identifier.dispose(); password.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      backgroundColor: const Color(0xFFF4F8F7),
      body: SafeArea(child: Center(child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420),
          child: Card(child: Padding(padding: const EdgeInsets.all(24), child: Column(
            mainAxisSize: MainAxisSize.min, children: [
              const CircleAvatar(radius: 34, backgroundColor: Color(0xFF167C68),
                child: Icon(Icons.apartment, color: Colors.white, size: 34)),
              const SizedBox(height: 16),
              const Text('تاج محل پونک', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
              const Text('پنل مدیریت مرکزی'),
              const SizedBox(height: 26),
              TextField(controller: identifier, keyboardType: TextInputType.emailAddress,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(labelText: 'ایمیل یا شماره موبایل', prefixIcon: Icon(Icons.person_outline), border: OutlineInputBorder())),
              const SizedBox(height: 14),
              TextField(controller: password, obscureText: hide, textDirection: TextDirection.ltr,
                onSubmitted: (_) { if (!busy) login(); },
                decoration: InputDecoration(labelText: 'رمز عبور', prefixIcon: const Icon(Icons.lock),
                  border: const OutlineInputBorder(), suffixIcon: IconButton(
                    onPressed: () => setState(() => hide = !hide),
                    icon: Icon(hide ? Icons.visibility : Icons.visibility_off)))),
              if (error != null) Padding(padding: const EdgeInsets.only(top: 12),
                child: Text(error!, style: const TextStyle(color: Colors.red))),
              const SizedBox(height: 20),
              SizedBox(width: double.infinity, height: 48, child: FilledButton(
                onPressed: busy ? null : login,
                child: busy ? const CircularProgressIndicator(color: Colors.white) : const Text('ورود مدیر'))),
              const SizedBox(height: 12),
              const Text('ورود فقط برای حساب فعال مدیر امکان‌پذیر است.',
                textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: Colors.black54)),
            ]))))))),
    ));
}

class ManagerPage extends StatefulWidget {
  const ManagerPage({super.key, required this.managerName});
  final String managerName;
  @override
  State<ManagerPage> createState() => _ManagerPageState();
}
class _ManagerPageState extends State<ManagerPage> {
  final db = Supabase.instance.client;
  int tab = 0;
  bool loading = true;
  String? error;
  List<Map<String,dynamic>> advisers = [], clients = [], properties = [], followups = [], activities = [], ownerHistory = [], duplicatePhones = [];
  int adviserTotal = 0, activeAdviserTotal = 0, clientTotal = 0, propertyTotal = 0, followupTotal = 0;
  int activityCount = 0;
  bool loadingMore = false;
  static const int pageSize = 50;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    setState(() { loading = true; error = null; });
    try {
      final r = await Future.wait<dynamic>([
        db.from('profiles').select('id,full_name,phone,role,is_active,created_at')
          .eq('role','adviser').order('created_at',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('clients').select('id,full_name,phone,client_type,status,owner_id,created_at')
          .order('created_at',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('property_files').select('id,property_type,area_name,area_m2,total_price,visibility,status,owner_id,created_at')
          .order('created_at',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('followups').select('id,title,due_at,priority,status,client_id,owner_id')
          .order('due_at',ascending:true).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('profiles').select('id').eq('role','adviser').count(CountOption.exact).then<dynamic>((v) => v),
        db.from('clients').count(CountOption.exact).then<dynamic>((v) => v),
        db.from('property_files').count(CountOption.exact).then<dynamic>((v) => v),
        db.from('followups').count(CountOption.exact).then<dynamic>((v) => v),
        db.from('activities').count(CountOption.exact).then<dynamic>((v) => v),
        db.from('profiles').select('id').eq('role','adviser').eq('is_active',true).count(CountOption.exact).then<dynamic>((v) => v),
        db.from('activities').select('id,activity_type,description,occurred_at,actor_id,client_id')
          .order('occurred_at',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('client_owner_history').select('id,client_id,previous_owner_id,new_owner_id,changed_by,changed_at')
          .order('changed_at',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
        db.from('manager_duplicate_client_phones').select('phone_normalized,duplicate_count,client_names,owner_ids')
          .order('duplicate_count',ascending:false).range(0,pageSize-1).then<dynamic>((v) => v),
      ]);
      advisers = List<Map<String,dynamic>>.from(r[0] as List);
      clients = List<Map<String,dynamic>>.from(r[1] as List);
      properties = List<Map<String,dynamic>>.from(r[2] as List);
      followups = List<Map<String,dynamic>>.from(r[3] as List);
      adviserTotal = r[4].count as int;
      clientTotal = r[5] as int;
      propertyTotal = r[6] as int;
      followupTotal = r[7] as int;
      activityCount = r[8] as int;
      activeAdviserTotal = r[9].count as int;
      activities = List<Map<String,dynamic>>.from(r[10] as List);
      ownerHistory = List<Map<String,dynamic>>.from(r[11] as List);
      duplicatePhones = List<Map<String,dynamic>>.from(r[12] as List);
    } catch(e) { error = 'دریافت اطلاعات ناموفق بود: ' + e.toString(); }
    finally { if (mounted) setState(() => loading = false); }
  }

  Future<void> loadMore() async {
    if (loadingMore) return;
    final currentLength = switch (tab) {
      1 => advisers.length,
      2 => clients.length,
      3 => properties.length,
      4 => followups.length,
      _ => 0,
    };
    final total = switch (tab) {
      1 => adviserTotal,
      2 => clientTotal,
      3 => propertyTotal,
      4 => followupTotal,
      _ => 0,
    };
    if (currentLength >= total || tab == 0) return;
    setState(() => loadingMore = true);
    try {
      final start = currentLength;
      final end = start + pageSize - 1;
      if (tab == 1) {
        final rows = await db.from('profiles').select('id,full_name,phone,role,is_active,created_at')
          .eq('role','adviser').order('created_at',ascending:false).range(start,end);
        advisers.addAll(List<Map<String,dynamic>>.from(rows));
      } else if (tab == 2) {
        final rows = await db.from('clients').select('id,full_name,phone,client_type,status,owner_id,created_at')
          .order('created_at',ascending:false).range(start,end);
        clients.addAll(List<Map<String,dynamic>>.from(rows));
      } else if (tab == 3) {
        final rows = await db.from('property_files').select('id,property_type,area_name,area_m2,total_price,visibility,status,owner_id,created_at')
          .order('created_at',ascending:false).range(start,end);
        properties.addAll(List<Map<String,dynamic>>.from(rows));
      } else if (tab == 4) {
        final rows = await db.from('followups').select('id,title,due_at,priority,status,client_id,owner_id')
          .order('due_at',ascending:true).range(start,end);
        followups.addAll(List<Map<String,dynamic>>.from(rows));
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('بارگذاری ادامه فهرست ناموفق بود: $e')));
    } finally {
      if (mounted) setState(() => loadingMore = false);
    }
  }

  Future<void> logout() async {
    await db.auth.signOut();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(context, MaterialPageRoute(builder: (_) => const LoginPage()), (_) => false);
  }

  @override
  Widget build(BuildContext context) {
    final titles = ['داشبورد مدیریت','مشاوران','مشتریان','فایل‌های ملک','پیگیری‌ها','سوابق'];
    final pages = [dashboard(), adviserList(), listPage(clients,'مشتری',Icons.people,clientTotal,trailingBuilder:(r)=>PopupMenuButton<String>(onSelected:(v){if(v=='reassign')reassignClient(r);if(v=='collaborators')manageCollaborators(r);},itemBuilder:(ctx)=>const [PopupMenuItem(value:'reassign',child:Text('واگذاری به مشاور')),PopupMenuItem(value:'collaborators',child:Text('مدیریت همکاران'))],icon:const Icon(Icons.more_vert))),
      listPage(properties,'فایل ملک',Icons.home_work,propertyTotal,trailingBuilder:(r)=>IconButton(tooltip:(r['visibility']??'private')=='public'?'خصوصی‌کردن فایل':'عمومی‌کردن فایل',onPressed:()=>togglePropertyVisibility(r),icon:Icon((r['visibility']??'private')=='public'?Icons.visibility:Icons.visibility_off))),
      listPage(followups,'پیگیری',Icons.event_note,followupTotal,trailingBuilder:(r)=>(r['status']??'')=='completed'?const Icon(Icons.check_circle,color:Colors.green):IconButton(tooltip:'ثبت نتیجه و تکمیل',onPressed:()=>completeFollowup(r),icon:const Icon(Icons.task_alt))),
      historyPage()];
    return Directionality(textDirection: TextDirection.rtl, child: Scaffold(
      appBar: AppBar(title: Text(titles[tab]), backgroundColor: const Color(0xFF167C68),
        foregroundColor: Colors.white, actions: [
          IconButton(onPressed: load, icon: const Icon(Icons.refresh)),
          IconButton(onPressed: logout, icon: const Icon(Icons.logout)),
        ]),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(onPressed: load, child: const Text('تلاش دوباره')),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(onRefresh: load, child: pages[tab]),
      bottomNavigationBar: NavigationBar(selectedIndex: tab,
        onDestinationSelected: (v) => setState(() => tab = v),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.dashboard_outlined),label:'داشبورد'),
          NavigationDestination(icon: Icon(Icons.badge_outlined),label:'مشاوران'),
          NavigationDestination(icon: Icon(Icons.people_outline),label:'مشتریان'),
          NavigationDestination(icon: Icon(Icons.home_work_outlined),label:'فایل‌ها'),
          NavigationDestination(icon: Icon(Icons.event_note),label:'پیگیری'),
          NavigationDestination(icon: Icon(Icons.history),label:'سوابق'),
        ]),
    ));
  }

  Widget dashboard() => ListView(padding: const EdgeInsets.all(16), children: [
    Text('خوش آمدید، ' + widget.managerName, style: const TextStyle(fontSize:18,fontWeight:FontWeight.bold)),
    const SizedBox(height:14),
    GridView.count(shrinkWrap:true, physics:const NeverScrollableScrollPhysics(),
      crossAxisCount:2, mainAxisSpacing:10, crossAxisSpacing:10, childAspectRatio:1.55,
      children:[
        metric('مشاوران',adviserTotal,Icons.badge_outlined),
        metric('مشتریان',clientTotal,Icons.people_outline),
        metric('فایل‌های ملک',propertyTotal,Icons.home_work_outlined),
        metric('پیگیری‌ها',followupTotal,Icons.event_note),
        metric('فعالیت‌ها',activityCount,Icons.timeline),
      ]),
    const SizedBox(height:16),
    const Text('وضعیت سامانه',style:TextStyle(fontSize:16,fontWeight:FontWeight.bold)),
    info('مشاوران فعال',activeAdviserTotal),
    info('پیگیری‌های ثبت‌شده',followupTotal),
    info('فایل‌های ثبت‌شده',propertyTotal),
  ]);

  Widget metric(String label,int n,IconData icon) => Card(child: Padding(
    padding:const EdgeInsets.all(12), child:Column(mainAxisAlignment:MainAxisAlignment.center,children:[
      Icon(icon,color:const Color(0xFF167C68)), const SizedBox(height:5),
      Text(n.toString(),style:const TextStyle(fontSize:22,fontWeight:FontWeight.bold)),
      Text(label,textAlign:TextAlign.center,style:const TextStyle(fontSize:12)),
    ])));

  Widget info(String label,int n) => Card(child:ListTile(title:Text(label),trailing:Text(n.toString(),style:const TextStyle(fontWeight:FontWeight.bold))));

  Widget adviserList() => ListView(padding:const EdgeInsets.all(16),children:[
    SizedBox(height:46,child:FilledButton.icon(onPressed:createAdviser,
      icon:const Icon(Icons.person_add),label:const Text('صدور کد فعال‌سازی مشاور'))),
    const SizedBox(height:10),
    if(advisers.isEmpty) const Padding(padding:EdgeInsets.all(24),child:Text('هنوز مشاوری ثبت نشده است. برای شروع، کد فعال‌سازی صادر کنید.',textAlign:TextAlign.center)),
    ...advisers.map((a)=>Card(child:ListTile(
      leading:const CircleAvatar(child:Icon(Icons.person)),
      title:Text((a['full_name']??'بدون نام').toString()),
      subtitle:Text((a['phone']??'شماره ثبت نشده').toString()),
      trailing:Row(mainAxisSize:MainAxisSize.min,children:[
        Chip(label:Text(a['is_active']==true?'فعال':'غیرفعال')),
        IconButton(
          tooltip:a['is_active']==true?'غیرفعال‌سازی مشاور':'فعال‌سازی مشاور',
          onPressed:()=>toggleAdviser(a),
          icon:Icon(a['is_active']==true?Icons.person_off_outlined:Icons.person_add_alt_1),
        ),
      ]),
    ))),
    if (advisers.length < adviserTotal) Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(child: OutlinedButton.icon(
        onPressed: loadingMore ? null : loadMore,
        icon: loadingMore
          ? const SizedBox(width:16,height:16,child:CircularProgressIndicator(strokeWidth:2))
          : const Icon(Icons.expand_more),
        label: Text(loadingMore ? 'در حال بارگذاری…' : 'نمایش مشاوران بیشتر'),
      )),
    ),
  ]);

  Future<void> toggleAdviser(Map<String,dynamic> adviser) async {
    final currentlyActive = adviser['is_active'] == true;
    final confirmed = await showDialog<bool>(context:context,builder:(ctx)=>Directionality(
      textDirection:TextDirection.rtl,
      child:AlertDialog(
        title:Text(currentlyActive?'غیرفعال‌سازی مشاور':'فعال‌سازی مشاور'),
        content:Text(currentlyActive
          ? 'با غیرفعال‌سازی، این حساب دیگر نمی‌تواند وارد سامانه شود.'
          : 'دسترسی این مشاور دوباره فعال می‌شود.'),
        actions:[
          TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('انصراف')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تأیید')),
        ],
      )));
    if(confirmed!=true)return;
    try{
      await db.from('profiles').update({'is_active':!currentlyActive})
        .eq('id',adviser['id']).select('id').single();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:Text(currentlyActive?'حساب مشاور غیرفعال شد.':'حساب مشاور فعال شد.')));
      await load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تغییر وضعیت انجام نشد: $e')));
    }
  }

  Future<void> manageCollaborators(Map<String,dynamic> client) async {
    final ownerId=(client['owner_id']??'').toString();
    final options=advisers.where((a)=>a['is_active']==true && (a['id']??'').toString()!=ownerId).toList();
    if(options.isEmpty){
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('مشاور فعال دیگری برای همکاری وجود ندارد.')));
      return;
    }
    try{
      final existing=await db.from('client_collaborators').select('user_id')
        .eq('client_id',client['id']);
      final currentIds=List<Map<String,dynamic>>.from(existing)
        .map((r)=>(r['user_id']??'').toString()).where((v)=>v.isNotEmpty).toSet();
      final selected=Set<String>.from(currentIds);
      final result=await showDialog<Set<String>>(context:context,builder:(ctx)=>StatefulBuilder(
        builder:(ctx,setDialogState)=>Directionality(
          textDirection:TextDirection.rtl,
          child:AlertDialog(
            title:const Text('مدیریت همکاران مشتری'),
            content:SizedBox(
              width:340,
              child:SingleChildScrollView(child:Column(
                mainAxisSize:MainAxisSize.min,
                children:options.map((a){
                  final id=(a['id']??'').toString();
                  return CheckboxListTile(
                    dense:true,
                    value:selected.contains(id),
                    title:Text((a['full_name']??'بدون نام').toString()),
                    subtitle:Text((a['phone']??'').toString()),
                    onChanged:(checked)=>setDialogState((){
                      if(checked==true){selected.add(id);}else{selected.remove(id);}
                    }),
                  );
                }).toList(),
              )),
            ),
            actions:[
              TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('انصراف')),
              FilledButton(onPressed:()=>Navigator.pop(ctx,Set<String>.from(selected)),child:const Text('ذخیره همکاران')),
            ],
          ),
        ),
      ));
      if(result==null)return;
      final add=result.difference(currentIds);
      final remove=currentIds.difference(result);
      final actor=db.auth.currentUser?.id;
      if(actor==null)throw Exception('نشست مدیر معتبر نیست.');
      for(final adviserId in add){
        await db.from('client_collaborators').insert({
          'client_id':client['id'],
          'user_id':adviserId,
          'granted_by':actor,
          'collaboration_role':'collaborator',
        });
      }
      for(final adviserId in remove){
        await db.from('client_collaborators').delete()
          .eq('client_id',client['id']).eq('user_id',adviserId);
      }
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('همکاران مشتری به‌روزرسانی شدند.')));
      await load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('مدیریت همکاران ناموفق بود: $e')));
    }
  }

  Future<void> reassignClient(Map<String,dynamic> client) async {
    final options=advisers.where((a)=>a['is_active']==true).toList();
    if(options.isEmpty){
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('مشاور فعال برای واگذاری وجود ندارد.')));
      return;
    }
    final currentOwner=(client['owner_id']??'').toString();
    var selected=options.any((a)=>(a['id']??'').toString()==currentOwner)
      ? currentOwner : (options.first['id']??'').toString();
    final next=await showDialog<String>(context:context,builder:(ctx)=>Directionality(
      textDirection:TextDirection.rtl,
      child:AlertDialog(
        title:const Text('واگذاری مشتری به مشاور'),
        content:DropdownButtonFormField<String>(
          value:selected,
          isExpanded:true,
          decoration:const InputDecoration(labelText:'مشاور جدید'),
          items:options.map((a)=>DropdownMenuItem<String>(
            value:(a['id']??'').toString(),
            child:Text((a['full_name']??'بدون نام').toString()),
          )).toList(),
          onChanged:(value){if(value!=null)selected=value;},
        ),
        actions:[
          TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('انصراف')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,selected),child:const Text('ثبت واگذاری')),
        ],
      )));
    if(next==null||next==currentOwner)return;
    try{
      await db.from('clients').update({'owner_id':next})
        .eq('id',client['id']).select('id').single();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content:Text('مشتری واگذار شد و سابقه تغییر مالکیت در سرور ثبت شد.')));
      await load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('واگذاری مشتری ناموفق بود: $e')));
    }
  }

  Future<void> createAdviser() async {
    final name=TextEditingController(), phone=TextEditingController();
    final key=GlobalKey<FormState>();
    final values=await showDialog<List<String>>(context:context,builder:(ctx)=>Directionality(
      textDirection:TextDirection.rtl,child:AlertDialog(title:const Text('صدور کد فعال‌سازی مشاور'),
        content:Form(key:key,child:Column(mainAxisSize:MainAxisSize.min,children:[
          TextFormField(controller:name,decoration:const InputDecoration(labelText:'نام و نام خانوادگی'),
            validator:(v)=>(v==null||v.trim().length<2)?'نام را وارد کنید':null),
          TextFormField(controller:phone,keyboardType:TextInputType.phone,decoration:const InputDecoration(labelText:'شماره موبایل مشاور'),
            validator:(v)=>(v==null||v.trim().length<10)?'شماره معتبر وارد کنید':null),
          const SizedBox(height:8),
          const Text('کد به همین شماره متصل است و تا ۷۲ ساعت اعتبار دارد.',style:TextStyle(fontSize:12)),
        ])),
        actions:[
          TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('انصراف')),
          FilledButton(onPressed:(){if(key.currentState!.validate()) Navigator.pop(ctx,[name.text.trim(),phone.text.trim()]);},
            child:const Text('صدور کد')),
        ])));
    if(values==null){name.dispose();phone.dispose();return;}
    try{
      final response=await db.functions.invoke('issue-adviser-code',body:{
        'full_name':values[0],'phone':values[1],'expires_in_hours':72,
      });
      final data=Map<String,dynamic>.from(response.data as Map);
      final code=(data['activation_code']??'').toString();
      if(code.isEmpty) throw Exception('کد از سرور دریافت نشد.');
      if(!mounted)return;
      await showDialog<void>(context:context,builder:(ctx)=>Directionality(
        textDirection:TextDirection.rtl,child:AlertDialog(
          title:const Text('کد فعال‌سازی صادر شد'),
          content:Column(mainAxisSize:MainAxisSize.min,children:[
            const Text('این کد فقط یک‌بار قابل استفاده است. آن را همین حالا به مشاور تحویل دهید.'),
            const SizedBox(height:14),
            SelectableText(code,textAlign:TextAlign.center,style:const TextStyle(fontSize:20,fontWeight:FontWeight.bold,letterSpacing:1.2)),
            const SizedBox(height:8),
            Text('شماره: ${values[1]}',style:const TextStyle(fontSize:12)),
            const Text('اعتبار: ۷۲ ساعت',style:TextStyle(fontSize:12)),
          ]),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('بستن')),
            FilledButton.icon(onPressed:()async{
              await Clipboard.setData(ClipboardData(text:code));
              if(ctx.mounted)ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content:Text('کد کپی شد.')));
            },icon:const Icon(Icons.copy),label:const Text('کپی کد')),
          ],
        )));
      await load();
    } on FunctionException catch(e){
      if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('خطا: '+(e.details?.toString()??e.reasonPhrase??e.toString()))));
    } catch(e){if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('خطا: '+e.toString())));}
    finally{name.dispose();phone.dispose();}
  }

  Future<void> togglePropertyVisibility(Map<String,dynamic> property) async {
    final next=(property['visibility']??'private')=='public'?'private':'public';
    try{
      await db.from('property_files').update({'visibility':next})
        .eq('id',property['id']).select('id').single();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:Text(next=='public'?'فایل برای مشاوران فعال قابل مشاهده شد.':'فایل خصوصی شد.')));
      await load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تغییر دسترسی فایل ناموفق بود: $e')));
    }
  }

  Future<void> completeFollowup(Map<String,dynamic> followup) async {
    final result=TextEditingController(text:(followup['result']??'').toString());
    final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>Directionality(
      textDirection:TextDirection.rtl,
      child:AlertDialog(
        title:const Text('ثبت نتیجه پیگیری'),
        content:TextField(controller:result,minLines:2,maxLines:4,
          decoration:const InputDecoration(labelText:'نتیجه یا توضیح مذاکره',border:OutlineInputBorder())),
        actions:[
          TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('انصراف')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('ثبت انجام‌شدن')),
        ],
      )));
    if(confirmed!=true){result.dispose();return;}
    try{
      await db.from('followups').update({
        'status':'completed','result':result.text.trim(),'completed_at':DateTime.now().toUtc().toIso8601String(),
      }).eq('id',followup['id']).select('id').single();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('نتیجه پیگیری ثبت شد.')));
      await load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('ثبت نتیجه ناموفق بود: $e')));
    }finally{result.dispose();}
  }

  String _adviserName(dynamic id) {
    final key=(id??'').toString();
    final found=advisers.where((a)=>(a['id']??'').toString()==key);
    if(found.isEmpty)return key.isEmpty?'نامشخص':'مشاور دیگر';
    return (found.first['full_name']??'بدون نام').toString();
  }

  Widget historyPage() => ListView(padding:const EdgeInsets.all(16),children:[
    const Text('شماره‌های تکراری مشتریان',style:TextStyle(fontSize:17,fontWeight:FontWeight.bold)),
    if(duplicatePhones.isEmpty) const Padding(padding:EdgeInsets.all(12),child:Text('شماره تکراری شناسایی نشده است.')),
    ...duplicatePhones.map((d){
      final names=List<dynamic>.from(d['client_names']??[]).map((v)=>v.toString()).join('، ');
      final owners=List<dynamic>.from(d['owner_ids']??[]).map(_adviserName).toSet().join('، ');
      return Card(child:ListTile(
        leading:const Icon(Icons.warning_amber_rounded,color:Colors.deepOrange),
        title:Text((d['phone_normalized']??'').toString()),
        subtitle:Text((d['duplicate_count']??0).toString()+' پرونده: '+names+'\\nمشاوران: '+owners),
      ));
    }),
    const Divider(height:28),
    const Text('آخرین فعالیت‌های ثبت‌شده',style:TextStyle(fontSize:17,fontWeight:FontWeight.bold)),
    if(activities.isEmpty) const Padding(padding:EdgeInsets.all(16),child:Text('هنوز فعالیتی ثبت نشده است.')),
    ...activities.map((a)=>Card(child:ListTile(
      leading:const Icon(Icons.timeline,color:Color(0xFF167C68)),
      title:Text((a['activity_type']??'فعالیت').toString()),
      subtitle:Text(_adviserName(a['actor_id'])+' • '+(a['description']??'').toString()+'\n'+(a['occurred_at']??'').toString()),
    ))),
    const Divider(height:28),
    const Text('تاریخچه واگذاری مشتریان',style:TextStyle(fontSize:17,fontWeight:FontWeight.bold)),
    if(ownerHistory.isEmpty) const Padding(padding:EdgeInsets.all(16),child:Text('هنوز واگذاری ثبت نشده است.')),
    ...ownerHistory.map((h){
      final client=clients.where((x)=>(x['id']??'').toString()==(h['client_id']??'').toString());
      final clientName=client.isEmpty?'مشتری ثبت‌شده':(client.first['full_name']??'مشتری').toString();
      return Card(child:ListTile(
        leading:const Icon(Icons.swap_horiz,color:Color(0xFF167C68)),
        title:Text(clientName),
        subtitle:Text(_adviserName(h['previous_owner_id'])+' ← '+_adviserName(h['new_owner_id'])+'\nتغییر توسط: '+_adviserName(h['changed_by'])+' • '+(h['changed_at']??'').toString()),
      ));
    }),
  ]);

  Widget listPage(List<Map<String,dynamic>> rows,String label,IconData icon,int total,{Widget? Function(Map<String,dynamic>)? trailingBuilder}) => ListView(
    padding:const EdgeInsets.all(16),children:[
      Text('نمایش '+rows.length.toString()+' مورد از '+total.toString(),style:const TextStyle(color:Colors.black54)),
      const SizedBox(height:8),
      if(rows.isEmpty) Padding(padding:const EdgeInsets.all(24),child:Text('هنوز '+label+' ثبت نشده است.',textAlign:TextAlign.center)),
      ...rows.map((r){
        String title;
        if(r.containsKey('full_name')) title=(r['full_name']??'بدون نام').toString()+' • '+(r['phone']??'بدون شماره').toString();
        else if(r.containsKey('area_name')) title=(r['area_name']??'بدون منطقه').toString()+' • '+(r['area_m2']??'-').toString()+' متر';
        else title=(r['title']??'پیگیری').toString()+' • '+(r['status']??'-').toString();
        return Card(child:ListTile(leading:Icon(icon,color:const Color(0xFF167C68)),
          title:Text(title),subtitle:Text('وضعیت: '+(r['status']??'-').toString()),trailing:trailingBuilder?.call(r)));
      }),
      if (rows.length < total) Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Center(child: OutlinedButton.icon(
          onPressed: loadingMore ? null : loadMore,
          icon: loadingMore
            ? const SizedBox(width:16,height:16,child:CircularProgressIndicator(strokeWidth:2))
            : const Icon(Icons.expand_more),
          label: Text(loadingMore ? 'در حال بارگذاری…' : 'نمایش موارد بیشتر'),
        )),
      ),
    ]);
}
