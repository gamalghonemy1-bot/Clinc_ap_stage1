import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart';
import 'license.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:share_plus/share_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart' show Printing;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as pth;
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

late Database db;
final tick = ValueNotifier(0);
final clinic = ValueNotifier<String>('العيادة');
final doctor = ValueNotifier<String>('');
final voiceOn = ValueNotifier<bool>(true);
final listening = ValueNotifier<TextEditingController?>(null);
final stt = SpeechToText();
final tts = FlutterTts();
bool sttReady = false, ttsReady = false;
String? arLocale, enLocale;
final announced = <int>{};

bool micOk(String l) => !['الهاتف', 'السن', 'الرقم', 'رقم', 'رابط', 'مفتاح', 'كود', 'سعر'].any(l.startsWith);

Future<void> speak(String t) async {
  if (!ttsReady) {
    final ok = await tts.isLanguageAvailable('ar-EG');
    await tts.setLanguage(ok == true ? 'ar-EG' : 'ar');
    await tts.setSpeechRate(0.45);
    await tts.setVolume(1.0);
    ttsReady = true;
  }
  await tts.stop();
  await tts.speak(t);
}

Future<void> toggleMic(BuildContext c, TextEditingController ctl, {bool en = false}) async {
  if (listening.value == ctl) {
    await stt.stop();
    listening.value = null;
    return;
  }
  if (!sttReady) {
    sttReady = await stt.initialize(
        onStatus: (st) {
          if (st == 'done' || st == 'notListening') listening.value = null;
        },
        onError: (_) => listening.value = null);
    if (sttReady) {
      final ar = (await stt.locales()).where((l) => l.localeId.toLowerCase().startsWith('ar')).toList();
      if (ar.isNotEmpty) arLocale = ar.firstWhere((l) => l.localeId.replaceAll('-', '_') == 'ar_EG', orElse: () => ar.first).localeId;
      final enl = (await stt.locales()).where((l) => l.localeId.toLowerCase().startsWith('en')).toList();
      if (enl.isNotEmpty) enLocale = enl.firstWhere((l) => l.localeId.replaceAll('-', '_') == 'en_US', orElse: () => enl.first).localeId;
    }
  }
  if (!sttReady) {
    if (c.mounted) toast(c, 'الإدخال الصوتي غير متاح — تأكد من إذن الميكروفون وخدمة التعرف على الكلام');
    return;
  }
  if (listening.value != null) await stt.stop();
  final base = ctl.text.isEmpty ? '' : '${ctl.text} ';
  listening.value = ctl;
  await stt.listen(
      localeId: en ? enLocale : arLocale,
      pauseFor: const Duration(seconds: 4),
      listenFor: const Duration(seconds: 40),
      listenOptions: SpeechListenOptions(partialResults: true),
      onResult: (r) {
        ctl.text = base + r.recognizedWords;
        ctl.selection = TextSelection.collapsed(offset: ctl.text.length);
      });
}

class MicButton extends StatelessWidget {
  final TextEditingController ctl;
  final bool en;
  const MicButton(this.ctl, {this.en = false, super.key});
  @override
  Widget build(BuildContext c) => ValueListenableBuilder<TextEditingController?>(
      valueListenable: listening,
      builder: (_, v, __) => IconButton(
          icon: Icon(v == ctl ? Icons.mic : Icons.mic_none, color: v == ctl ? Colors.red : null),
          onPressed: () => toggleMic(c, ctl, en: en)));
}
void refresh() => tick.value++;
typedef DbRow = Map<String, Object?>;
const sts = ['محجوز', 'وصل', 'داخل الكشف', 'انتهى', 'ألغي'];
final fmt = DateFormat('yyyy-MM-dd HH:mm');
String day(DateTime t) => DateFormat('yyyy-MM-dd').format(t);
Future<List<DbRow>> q(String s, [List<Object?> a = const []]) => db.rawQuery(s, a);

const msgsSql = 'CREATE TABLE IF NOT EXISTS msgs(k TEXT PRIMARY KEY,dt TEXT)';
Future<Database> openDb() async => openDatabase(pth.join(await getDatabasesPath(), 'clinic.db'),
    version: 4,
    onCreate: (d, v) async {
      await d.execute('CREATE TABLE patients(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,phone TEXT,age INTEGER,notes TEXT,uid TEXT,upd INTEGER DEFAULT 0,del INTEGER DEFAULT 0)');
      await d.execute('CREATE TABLE appts(id INTEGER PRIMARY KEY AUTOINCREMENT,pid INTEGER,dt TEXT,status TEXT,reason TEXT,uid TEXT,puid TEXT,fee REAL DEFAULT 0,paid INTEGER DEFAULT 0,upd INTEGER DEFAULT 0,del INTEGER DEFAULT 0)');
      await d.execute('CREATE TABLE records(id INTEGER PRIMARY KEY AUTOINCREMENT,pid INTEGER,dt TEXT,complaint TEXT,diagnosis TEXT,treatment TEXT,meds TEXT)');
      await d.execute(msgsSql);
    },
    onUpgrade: (d, o, n) async {
      if (o < 2) await d.execute(msgsSql);
      if (o < 4) await d.execute('ALTER TABLE records ADD COLUMN meds TEXT');
      if (o < 3) {
        for (final s in [
          'ALTER TABLE patients ADD COLUMN uid TEXT',
          'ALTER TABLE patients ADD COLUMN upd INTEGER DEFAULT 0',
          'ALTER TABLE patients ADD COLUMN del INTEGER DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN uid TEXT',
          'ALTER TABLE appts ADD COLUMN puid TEXT',
          'ALTER TABLE appts ADD COLUMN fee REAL DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN paid INTEGER DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN upd INTEGER DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN del INTEGER DEFAULT 0'
        ]) {
          await d.execute(s);
        }
        final now = nowMs();
        for (final t in ['patients', 'appts']) {
          for (final r in await d.query(t, columns: ['id'])) {
            await d.update(t, {'uid': newUid(), 'upd': now}, where: 'id=?', whereArgs: [r['id']]);
          }
        }
        await d.execute('UPDATE appts SET puid=(SELECT uid FROM patients WHERE patients.id=appts.pid)');
      }
    });

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  db = await openDb();
  final sp = await SharedPreferences.getInstance();
  clinic.value = sp.getString('clinic_name') ?? 'العيادة';
  doctor.value = sp.getString('doctor_name') ?? '';
  voiceOn.value = sp.getBool('voice_on') ?? true;
  defFee.value = sp.getDouble('def_fee') ?? 0;
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext c) => MaterialApp(
        title: 'عيادة - الاستقبال',
        navigatorKey: navKey,
        builder: (ctx, child) => Column(children: [
          const IdentityBar(),
          Expanded(child: MediaQuery.removePadding(context: ctx, removeTop: true, child: child ?? const SizedBox())),
        ]),
        debugShowCheckedModeBanner: false,
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate
        ],
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        home: const LicenseGate(),
      );
}

class Live extends StatelessWidget {
  final Future<Widget> Function() b;
  const Live(this.b, {super.key});
  @override
  Widget build(BuildContext c) => ValueListenableBuilder<int>(
      valueListenable: tick,
      builder: (_, __, ___) => FutureBuilder<Widget>(
          future: b(), builder: (_, s) => s.data ?? const Center(child: CircularProgressIndicator())));
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  int i = 0;
  Timer? tm, st;
  DateTime? away;
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.paused) {
      away = DateTime.now();
    } else if (s == AppLifecycleState.resumed) {
      if (away != null && DateTime.now().difference(away!).inMinutes >= 3) unlocked.value = false;
      away = null;
      syncNow();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    tm = Timer.periodic(const Duration(seconds: 45), (_) => checkUpcoming());
    st = Timer.periodic(Duration(seconds: role.value == 'nurse' ? 8 : 15), (_) => syncNow());
    syncNow();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    tm?.cancel();
    st?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) {
    final doc = role.value == 'doctor';
    final tabs = doc
        ? const <Widget>[MonitorTab(), TodayTab(), PatientsTab(), MsgTab(followOnly: true)]
        : const <Widget>[TodayTab(), ApptsTab(), PatientsTab(), AccountsTab(), MsgTab()];
    final dests = doc
        ? const [
            NavigationDestination(icon: Icon(Icons.monitor_heart), label: 'المتابعة'),
            NavigationDestination(icon: Icon(Icons.today), label: 'اليوم'),
            NavigationDestination(icon: Icon(Icons.people), label: 'المرضى'),
            NavigationDestination(icon: Icon(Icons.medication), label: 'المتابعة العلاجية'),
          ]
        : const [
            NavigationDestination(icon: Icon(Icons.today), label: 'اليوم'),
            NavigationDestination(icon: Icon(Icons.event), label: 'المواعيد'),
            NavigationDestination(icon: Icon(Icons.people), label: 'المرضى'),
            NavigationDestination(icon: Icon(Icons.payments), label: 'الحسابات'),
            NavigationDestination(icon: Icon(Icons.sms), label: 'الرسائل'),
          ];
    return Scaffold(
      appBar: AppBar(
        title: ValueListenableBuilder<String>(
            valueListenable: clinic,
            builder: (_, cl, __) => ValueListenableBuilder<String>(
                valueListenable: doctor,
                builder: (_, dr, __) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(cl, style: const TextStyle(fontSize: 18)),
                      Text('${doc ? 'واجهة الطبيب' : 'واجهة التمريض'}${dr.isNotEmpty ? ' • $dr' : ''}', style: const TextStyle(fontSize: 12)),
                    ]))),
        actions: [
          IconButton(icon: const Icon(Icons.lock), onPressed: () => unlocked.value = false),
          IconButton(icon: const Icon(Icons.settings), onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const SettingsPage()))),
        ],
      ),
      body: tabs[i],
      floatingActionButton: doc
          ? null
          : i <= 1
              ? FloatingActionButton(onPressed: () => addAppt(c), child: const Icon(Icons.add))
              : i == 2
                  ? FloatingActionButton(onPressed: () => addPatient(c), child: const Icon(Icons.person_add))
                  : null,
      bottomNavigationBar: NavigationBar(selectedIndex: i, onDestinationSelected: (v) => setState(() => i = v), destinations: dests),
    );
  }
}

Future<List<String>?> form(BuildContext c, String t, List<String> ls, {List<String>? init}) {
  final cs = [for (var i = 0; i < ls.length; i++) TextEditingController(text: init?[i] ?? '')];
  return showDialog<List<String>>(
      context: c,
      builder: (ctx) => AlertDialog(
            title: Text(t),
            content: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (var i = 0; i < ls.length; i++)
                TextField(controller: cs[i], decoration: InputDecoration(labelText: ls[i], suffixIcon: micOk(ls[i]) ? MicButton(cs[i]) : null))
            ])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
              FilledButton(onPressed: () => Navigator.pop(ctx, [for (final x in cs) x.text]), child: const Text('حفظ'))
            ],
          ));
}

Future<void> addPatient(BuildContext c) async {
  final v = await form(c, 'مريض جديد', ['الاسم', 'الهاتف', 'السن', 'ملاحظات']);
  if (v == null || v[0].trim().isEmpty) return;
  await db.insert('patients', {'name': v[0].trim(), 'phone': v[1].trim(), 'age': int.tryParse(v[2]), 'notes': v[3], 'uid': newUid(), 'upd': nowMs(), 'del': 0});
  syncSoon();
  refresh();
}

Future<void> addAppt(BuildContext c) => apptForm(c);

Future<void> apptForm(BuildContext c, {DbRow? old}) async {
  final ps = await q('SELECT id,name FROM patients WHERE del=0 ORDER BY name');
  if (!c.mounted) return;
  if (ps.isEmpty) return toast(c, 'أضف مريضًا أولًا');
  int pid = (old?['pid'] as int?) ?? ps.first['id'] as int;
  var dt = old == null ? DateTime.now() : fmt.parse(old['dt'] as String);
  final rc = TextEditingController(text: '${old?['reason'] ?? ''}');
  await showDialog(
      context: c,
      builder: (_) => StatefulBuilder(
          builder: (ctx, set) => AlertDialog(
                title: Text(old == null ? 'موعد جديد' : 'تعديل الموعد'),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  DropdownButton<int>(
                      isExpanded: true,
                      value: pid,
                      items: [for (final e in ps) DropdownMenuItem(value: e['id'] as int, child: Text('${e['name']}'))],
                      onChanged: (v) => set(() => pid = v!)),
                  ListTile(
                      title: Text(fmt.format(dt)),
                      trailing: const Icon(Icons.event),
                      onTap: () async {
                        final x = await showDatePicker(context: ctx, initialDate: dt, firstDate: DateTime(2020), lastDate: DateTime(2100));
                        if (x == null || !ctx.mounted) return;
                        final t = await showTimePicker(context: ctx, initialTime: TimeOfDay.fromDateTime(dt));
                        if (t == null) return;
                        set(() => dt = DateTime(x.year, x.month, x.day, t.hour, t.minute));
                      }),
                  TextField(controller: rc, decoration: InputDecoration(labelText: 'سبب الزيارة', suffixIcon: MicButton(rc))),
                ]),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
                  FilledButton(
                      onPressed: () async {
                        final lo = fmt.format(dt.subtract(const Duration(minutes: 14)));
                        final hi = fmt.format(dt.add(const Duration(minutes: 14)));
                        final clash = await q("SELECT a.dt,p.name FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt BETWEEN ? AND ? AND a.status!='ألغي' AND a.id!=?", [lo, hi, old?['id'] ?? -1]);
                        if (clash.isNotEmpty) {
                          if (!ctx.mounted) return;
                          final go = await confirm(ctx, 'يوجد موعد في نفس الوقت تقريبًا: ${clash.first['name']} (${clash.first['dt']}). هل تريد الحجز رغم ذلك؟');
                          if (!go) return;
                        }
                        final vals = {'pid': pid, 'dt': fmt.format(dt), 'reason': rc.text};
                        if (old == null) {
                          final pu = await q('SELECT uid FROM patients WHERE id=?', [pid]);
                          await db.insert('appts', {...vals, 'status': 'محجوز', 'uid': newUid(), 'puid': pu.first['uid'], 'fee': defFee.value, 'paid': 0, 'upd': nowMs(), 'del': 0});
                          syncSoon();
                        } else {
                          final pu = await q('SELECT uid FROM patients WHERE id=?', [pid]);
                          await touch('appts', {...vals, 'puid': pu.first['uid']}, old['id'] as int);
                          if (old['dt'] != vals['dt']) await db.delete('msgs', where: 'k=?', whereArgs: ['r${old['id']}']);
                        }
                        refresh();
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                      child: const Text('حفظ'))
                ],
              )));
}

Widget apptTile(BuildContext c, DbRow a) => Card(
        child: ListTile(
      title: Text('${a['name']}'),
      subtitle: Text('${a['dt']} • ${a['reason'] ?? ''}\n${a['paid'] == 1 ? '✓ مسدد' : 'لم يسدد'} • ${money((a['fee'] as num?) ?? 0)}'),
      isThreeLine: true,
      trailing: PopupMenuButton<String>(
          onSelected: (v) async {
            await touch('appts', {'status': v}, a['id'] as int);
            refresh();
            if (v == 'انتهى' && role.value == 'nurse') await callNext(c, finished: '${a['name']}');
          },
          itemBuilder: (_) => [for (final s in sts) PopupMenuItem(value: s, child: Text(s))],
          child: Chip(label: Text('${a['status']}'))),
      onTap: () => apptForm(c, old: a),
      onLongPress: () async {
        if (!await confirm(c, 'حذف هذا الموعد؟')) return;
        await touch('appts', {'del': 1}, a['id'] as int);
        refresh();
      },
    ));

class TodayTab extends StatelessWidget {
  const TodayTab({super.key});
  @override
  Widget build(BuildContext c) => Live(() async {
        final r = await q('SELECT a.*,p.name,p.phone FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? ORDER BY a.dt', ['${day(DateTime.now())}%']);
        if (r.isEmpty) return const Center(child: Text('لا مواعيد اليوم'));
        return ListView(children: [
          if (role.value == 'nurse')
            Padding(
              padding: const EdgeInsets.all(8),
              child: FilledButton.icon(icon: const Icon(Icons.campaign), label: const Text('نداء المريض التالي'), onPressed: () => callNext(c))),
          for (final a in r) apptTile(c, a)
        ]);
      });
}

class ApptsTab extends StatelessWidget {
  const ApptsTab({super.key});
  @override
  Widget build(BuildContext c) => Live(() async {
        final r = await q('SELECT a.*,p.name,p.phone FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt >= ? ORDER BY a.dt', [day(DateTime.now())]);
        if (r.isEmpty) return const Center(child: Text('لا مواعيد قادمة'));
        return ListView(children: [for (final a in r) apptTile(c, a)]);
      });
}

class PatientsTab extends StatefulWidget {
  const PatientsTab({super.key});
  @override
  State<PatientsTab> createState() => _PatientsTabState();
}

class _PatientsTabState extends State<PatientsTab> {
  String s = '';
  final sc = TextEditingController();
  @override
  void initState() {
    super.initState();
    sc.addListener(() => setState(() => s = sc.text));
  }

  @override
  Widget build(BuildContext c) => Column(children: [
        Padding(
            padding: const EdgeInsets.all(8),
            child: TextField(
                controller: sc,
                decoration: InputDecoration(prefixIcon: const Icon(Icons.search), suffixIcon: MicButton(sc), hintText: 'بحث بالاسم أو الهاتف', border: const OutlineInputBorder()))),
        Expanded(
            child: Live(() async {
          final r = await q('SELECT * FROM patients WHERE del=0 AND (name LIKE ? OR phone LIKE ?) ORDER BY name', ['%$s%', '%$s%']);
          return ListView(children: [
            for (final p in r)
              ListTile(
                  leading: const CircleAvatar(child: Icon(Icons.person)),
                  title: Text('${p['name']}'),
                  subtitle: Text('${p['phone']}'),
                  onTap: () => Navigator.push(c, MaterialPageRoute(builder: (_) => PatientPage(p))))
          ]);
        }))
      ]);
}

class PatientPage extends StatelessWidget {
  final DbRow p;
  const PatientPage(this.p, {super.key});
  @override
  Widget build(BuildContext c) => Scaffold(
        appBar: AppBar(title: Text('${p['name']}'), actions: [
          IconButton(
              icon: const Icon(Icons.edit),
              onPressed: () async {
                final v = await form(c, 'تعديل بيانات المريض', ['الاسم', 'الهاتف', 'السن', 'ملاحظات'],
                    init: ['${p['name']}', '${p['phone'] ?? ''}', '${p['age'] ?? ''}', '${p['notes'] ?? ''}']);
                if (v == null || v[0].trim().isEmpty) return;
                await touch('patients', {'name': v[0].trim(), 'phone': v[1].trim(), 'age': int.tryParse(v[2]), 'notes': v[3]}, p['id'] as int);
                refresh();
                if (c.mounted) Navigator.pop(c);
              }),
          if (role.value == 'doctor')
            IconButton(
              icon: const Icon(Icons.delete),
              onPressed: () async {
                if (!await confirm(c, 'حذف المريض وكل مواعيده وسجلاته؟')) return;
                await db.update('appts', {'del': 1, 'upd': nowMs()}, where: 'pid=?', whereArgs: [p['id']]);
                await db.delete('records', where: 'pid=?', whereArgs: [p['id']]);
                await touch('patients', {'del': 1}, p['id'] as int);
                refresh();
                if (c.mounted) Navigator.pop(c);
              }),
        ]),
        floatingActionButton: role.value != 'doctor' ? null : FloatingActionButton.extended(
            icon: const Icon(Icons.receipt_long),
            label: const Text('الروشتة'),
            onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => PrescriptionPage(p)))),
        body: Live(() async {
          final r = await q('SELECT * FROM records WHERE pid=? ORDER BY id DESC', [p['id']]);
          return ListView(children: [
            ListTile(title: Text('${p['phone']} • السن: ${p['age'] ?? '-'}'), subtitle: Text('${p['notes'] ?? ''}')),
            const Divider(),
            if (role.value == 'doctor')
              for (final x in r)
              Card(
                  child: ListTile(
                      title: Text('${x['dt']} — ${x['diagnosis']}'),
                      subtitle: Text('الشكوى: ${x['complaint']}\nالعلاج: ${x['treatment']}'),
                      isThreeLine: true,
                      onTap: () => Navigator.push(c, MaterialPageRoute(builder: (_) => PrescriptionPage(p, rec: x))),
                      onLongPress: () async {
                        if (!await confirm(c, 'حذف هذا السجل؟')) return;
                        await db.delete('records', where: 'id=?', whereArgs: [x['id']]);
                        refresh();
                      }))
          ]);
        }),
      );
}

Future<void> sms(String ph, String body) => launchUrl(Uri.parse('sms:$ph?body=${Uri.encodeComponent(body)}'));
Future<void> wa(String ph, String body) {
  var n = ph.replaceAll(RegExp(r'\D'), '');
  if (n.startsWith('00')) {
    n = n.substring(2);
  } else if (n.startsWith('0')) {
    n = '20${n.substring(1)}';
  }
  return launchUrl(Uri.parse('https://wa.me/$n?text=${Uri.encodeComponent(body)}'), mode: LaunchMode.externalApplication);
}

Future<void> mark(String k) async {
  await db.insert('msgs', {'k': k, 'dt': fmt.format(DateTime.now())}, conflictAlgorithm: ConflictAlgorithm.replace);
  refresh();
}

Widget sendTile(String t, String sub, String ph, String body, String key, bool sent) => Card(
        child: ListTile(
      leading: Icon(sent ? Icons.check_circle : Icons.circle_outlined, color: sent ? Colors.green : null),
      title: Text(t),
      subtitle: Text(sub),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(icon: const Icon(Icons.sms), onPressed: () { mark(key); sms(ph, body); }),
        IconButton(icon: const Icon(Icons.chat), onPressed: () { mark(key); wa(ph, body); }),
      ]),
    ));

class MsgTab extends StatelessWidget {
  final bool followOnly;
  const MsgTab({super.key, this.followOnly = false});
  @override
  Widget build(BuildContext c) => Live(() async {
        final tm = day(DateTime.now().add(const Duration(days: 1)));
        final wk = day(DateTime.now().subtract(const Duration(days: 7)));
        final a = await q("SELECT a.*,p.name,p.phone FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? AND a.status='محجوز' ORDER BY a.dt", ['$tm%']);
        final r = await q('SELECT r.*,p.name,p.phone FROM records r JOIN patients p ON p.id=r.pid WHERE p.del=0 AND r.dt >= ? ORDER BY r.id DESC', [wk]);
        final sent = (await q('SELECT k FROM msgs')).map((e) => e['k']).toSet();
        return ListView(padding: const EdgeInsets.all(8), children: [
          if (!followOnly) ...[
          const Text('تذكير بمواعيد الغد', style: TextStyle(fontWeight: FontWeight.bold)),
          if (a.isEmpty) const ListTile(title: Text('لا مواعيد غدًا')),
          for (final x in a)
            sendTile('${x['name']}', '${x['dt']}', '${x['phone']}',
                'مرحبًا ${x['name']}، نذكّرك بموعدك غدًا الساعة ${(x['dt'] as String).substring(11, 16)} في ${clinic.value}. نرجو الالتزام بالموعد.',
                'r${x['id']}', sent.contains('r${x['id']}')),
          const SizedBox(height: 16),
          ],
          const Text('متابعة الالتزام بالعلاج (آخر 7 أيام)', style: TextStyle(fontWeight: FontWeight.bold)),
          if (r.isEmpty) const ListTile(title: Text('لا كشوفات حديثة')),
          for (final x in r)
            sendTile('${x['name']}', '${x['dt']}${role.value == 'doctor' ? ' — ${x['treatment']}' : ''}', '${x['phone']}',
                'مرحبًا ${x['name']}، نطمئن على حالتك. هل تلتزم بالعلاج الموصوف${role.value == 'doctor' ? ' (${x['treatment']})' : ''}؟ برجاء إبلاغنا بأي أعراض.',
                'f${x['id']}', sent.contains('f${x['id']}')),
        ]);
      });
}

Future<bool> confirm(BuildContext c, String msg) async =>
    await showDialog<bool>(
        context: c,
        builder: (ctx) => AlertDialog(content: Text(msg), actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('تأكيد'))
            ])) ??
    false;

void toast(BuildContext c, String m) {
  if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m)));
}

class LockGate extends StatefulWidget {
  const LockGate({super.key});
  @override
  State<LockGate> createState() => _LockGateState();
}

String hp(String p) => sha256.convert(utf8.encode('clinic-pin|$p')).toString();

class _LockGateState extends State<LockGate> {
  int fails = 0;
  DateTime? until;
  String? pn, pd;
  bool loaded = false;
  String err = '';
  final c = TextEditingController(), c2 = TextEditingController();
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    pn = p.getString('pin_nurse') ?? p.getString('pin');
    pd = p.getString('pin_doctor');
    // ترحيل الأرقام القديمة المخزنة نصًا إلى بصمة مشفرة
    if (pn != null && pn!.length != 64) pn = hp(pn!);
    if (pd != null && pd!.length != 64) pd = hp(pd!);
    if (pn != null) await p.setString('pin_nurse', pn!);
    if (pd != null) await p.setString('pin_doctor', pd!);
    setState(() => loaded = true);
  }

  Future<void> submit() async {
    final p = await SharedPreferences.getInstance();
    if (pn == null || pd == null) {
      if ((pn == null && c.text.length < 4) || (pd == null && c2.text.length < 4)) return setState(() => err = 'كل رقم سري 4 أرقام على الأقل');
      final n = pn ?? hp(c.text), d = pd ?? hp(c2.text);
      if (n == d) return setState(() => err = 'يجب أن يختلف رقم الطبيب عن رقم الممرض');
      await p.setString('pin_nurse', n);
      await p.setString('pin_doctor', d);
      c.clear();
      c2.clear();
      setState(() {
        pn = n;
        pd = d;
        err = '';
      });
      return;
    }
    if (until != null && DateTime.now().isBefore(until!)) return setState(() => err = 'محاولات كثيرة خاطئة، انتظر ${until!.difference(DateTime.now()).inSeconds} ثانية');
    final v = hp(c.text);
    if (v == pd) {
      role.value = 'doctor';
    } else if (v == pn) {
      role.value = 'nurse';
    } else {
      c.clear();
      fails++;
      if (fails >= 5) {
        until = DateTime.now().add(const Duration(seconds: 30));
        fails = 0;
      }
      return setState(() => err = 'رقم سري خاطئ');
    }
    fails = 0;
    c.clear();
    setState(() => err = '');
    unlocked.value = true;
  }

  @override
  Widget build(BuildContext ctx) {
    if (!loaded) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    return ValueListenableBuilder<bool>(valueListenable: unlocked, builder: (_, u, __) => u ? const Home() : lockUi());
  }

  Widget lockUi() {
    final setup = pn == null || pd == null;
    return Scaffold(
        body: Center(
            child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.lock, size: 64),
                  const SizedBox(height: 12),
                  Text(setup ? 'إعداد الأرقام السرية' : 'أدخل الرقم السري'),
                  if (!setup || pn == null)
                    TextField(controller: c, obscureText: true, keyboardType: TextInputType.number, textAlign: TextAlign.center, decoration: InputDecoration(labelText: setup ? 'الرقم السري للممرض' : null), onSubmitted: (_) => submit()),
                  if (setup && pd == null)
                    TextField(controller: c2, obscureText: true, keyboardType: TextInputType.number, textAlign: TextAlign.center, decoration: const InputDecoration(labelText: 'الرقم السري للطبيب'), onSubmitted: (_) => submit()),
                  if (err.isNotEmpty) Text(err, style: const TextStyle(color: Colors.red)),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: submit, child: Text(setup ? 'حفظ' : 'دخول')),
                ]))));
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});
  @override
  Widget build(BuildContext c) {
    final doc = role.value == 'doctor';
    return Scaffold(
        appBar: AppBar(title: const Text('الإعدادات')),
        body: ListView(children: [
          ValueListenableBuilder<bool>(
              valueListenable: voiceOn,
              builder: (_, v, __) => SwitchListTile(
                  secondary: const Icon(Icons.volume_up),
                  title: const Text('التنبيهات الصوتية'),
                  subtitle: const Text('نداء المريض التالي وتنبيه المواعيد القريبة'),
                  value: v,
                  onChanged: (x) async {
                    voiceOn.value = x;
                    (await SharedPreferences.getInstance()).setBool('voice_on', x);
                  })),
          ListTile(leading: const Icon(Icons.record_voice_over), title: const Text('تجربة الصوت'), onTap: () => speak('تجربة التنبيه الصوتي. المريض التالي، يرجى الاستعداد')),
          ValueListenableBuilder<String>(
              valueListenable: syncMsg,
              builder: (_, m, __) => ListTile(
                  leading: const Icon(Icons.cloud_sync),
                  title: const Text('حالة المزامنة'),
                  subtitle: Text(m),
                  trailing: IconButton(icon: const Icon(Icons.refresh), onPressed: syncNow))),
          if (doc) ...[
            ListTile(
                leading: const Icon(Icons.lock),
                title: const Text('تغيير الأرقام السرية'),
                onTap: () async {
                  final v = await form(c, 'أرقام سرية جديدة', ['الرقم السري للممرض', 'الرقم السري للطبيب']);
                  if (v == null) return;
                  if (v[0].length < 4 || v[1].length < 4 || v[0] == v[1]) return toast(c, 'أرقام غير صالحة: 4 أرقام على الأقل ومختلفة');
                  final sp = await SharedPreferences.getInstance();
                  await sp.setString('pin_nurse', hp(v[0]));
                  await sp.setString('pin_doctor', hp(v[1]));
                  toast(c, 'تم تغيير الأرقام السرية');
                }),
            ListTile(
                leading: const Icon(Icons.local_hospital),
                title: const Text('اسم العيادة والطبيب'),
                onTap: () async {
                  final v = await form(c, 'بيانات العيادة', ['اسم العيادة', 'اسم الطبيب'], init: [clinic.value, doctor.value]);
                  if (v == null) return;
                  final sp = await SharedPreferences.getInstance();
                  final cn = v[0].trim().isEmpty ? 'العيادة' : v[0].trim();
                  await sp.setString('clinic_name', cn);
                  await sp.setString('doctor_name', v[1].trim());
                  clinic.value = cn;
                  doctor.value = v[1].trim();
                }),
            ListTile(leading: const Icon(Icons.draw), title: const Text('التوقيع الإلكتروني للطبيب'), onTap: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const SignaturePage()))),
            ListTile(
                leading: const Icon(Icons.local_pharmacy),
                title: const Text('بيانات الصيدلية (واتساب)'),
                onTap: () async {
                  final sp = await SharedPreferences.getInstance();
                  if (!c.mounted) return;
                  final v = await form(c, 'الصيدلية', ['اسم الصيدلية', 'رقم واتساب الصيدلية'], init: [sp.getString('pharmacy_name') ?? '', sp.getString('pharmacy_phone') ?? '']);
                  if (v == null) return;
                  await sp.setString('pharmacy_name', v[0].trim());
                  await sp.setString('pharmacy_phone', v[1].trim());
                }),
            ListTile(
                leading: const Icon(Icons.payments),
                title: const Text('سعر الكشف الافتراضي'),
                subtitle: ValueListenableBuilder<double>(valueListenable: defFee, builder: (_, v, __) => Text(money(v))),
                onTap: () async {
                  final v = await form(c, 'سعر الكشف', ['سعر الكشف (جنيه)'], init: [defFee.value.toStringAsFixed(0)]);
                  if (v == null) return;
                  defFee.value = toNum(v[0]) ?? 0;
                  (await SharedPreferences.getInstance()).setDouble('def_fee', defFee.value);
                }),
            ListTile(
                leading: const Icon(Icons.cloud),
                title: const Text('إعداد المزامنة السحابية'),
                onTap: () async {
                  final sp = await SharedPreferences.getInstance();
                  if (!c.mounted) return;
                  final v = await form(c, 'المزامنة (Supabase)', ['رابط المشروع', 'مفتاح anon', 'كود العيادة (16 حرفًا فأكثر)'],
                      init: [sp.getString('sb_url') ?? '', sp.getString('sb_key') ?? '', sp.getString('clinic_code') ?? newUid()]);
                  if (v == null) return;
                  await sp.setString('sb_url', v[0].trim());
                  await sp.setString('sb_key', v[1].trim());
                  await sp.setString('clinic_code', v[2].trim());
                  for (final k in ['pull_patients', 'pull_appts', 'push_patients', 'push_appts']) {
                    await sp.remove(k);
                  }
                  syncNow();
                }),
            ListTile(leading: const Icon(Icons.backup), title: const Text('نسخة احتياطية (مشاركة الملف)'), onTap: () => backup(c)),
            ListTile(leading: const Icon(Icons.restore), title: const Text('استعادة نسخة احتياطية'), onTap: () => restore(c)),
          ],
        ]));
  }
}

Future<void> backup(BuildContext c) async {
  await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
  final tmp = File('${Directory.systemTemp.path}/clinic_backup_${day(DateTime.now())}.db');
  await File(db.path).copy(tmp.path);
  await Share.shareXFiles([XFile(tmp.path)]);
}

Future<void> restore(BuildContext c) async {
  final r = await FilePicker.platform.pickFiles();
  final src = r?.files.single.path;
  if (src == null || !c.mounted) return;
  final h = await File(src).openRead(0, 15).first;
  if (String.fromCharCodes(h) != 'SQLite format 3') return toast(c, 'الملف ليس نسخة صالحة');
  if (!c.mounted || !await confirm(c, 'سيتم استبدال كل البيانات الحالية بالنسخة المختارة. متابعة؟')) return;
  final dest = db.path;
  await db.close();
  for (final e in ['-wal', '-shm', '-journal']) {
    final f = File('$dest$e');
    if (await f.exists()) await f.delete();
  }
  await File(src).copy(dest);
  db = await openDb();
  final sp = await SharedPreferences.getInstance();
  for (final k in ['pull_patients', 'pull_appts', 'push_patients', 'push_appts']) {
    await sp.remove(k);
  }
  refresh();
  toast(c, 'تمت الاستعادة');
}

Future<void> checkUpcoming() async {
  if (!voiceOn.value || role.value != 'nurse') return;
  final now = DateTime.now();
  final r = await q("SELECT a.id,a.dt,p.name FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? AND a.status='محجوز'", ['${day(now)}%']);
  for (final a in r) {
    final id = a['id'] as int;
    if (announced.contains(id)) continue;
    final mins = fmt.parse(a['dt'] as String).difference(now).inMinutes;
    if (mins >= 0 && mins <= 10) {
      announced.add(id);
      await speak(mins == 0 ? 'تنبيه، حان الآن موعد ${a['name']}' : 'تنبيه، موعد ${a['name']} بعد $mins دقائق');
      return;
    }
  }
}

Future<DbRow?> nextPatient() async {
  final r = await q("SELECT a.*,p.name,p.phone FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? AND a.status IN ('وصل','محجوز') ORDER BY CASE a.status WHEN 'وصل' THEN 0 ELSE 1 END, a.dt LIMIT 1", ['${day(DateTime.now())}%']);
  return r.isEmpty ? null : r.first;
}

Future<void> callNext(BuildContext c, {String? finished}) async {
  final n = await nextPatient();
  if (!c.mounted) return;
  final done = finished == null ? '' : 'انتهى الكشف على $finished. ';
  if (n == null) {
    if (finished != null && voiceOn.value) speak('${done}لا يوجد مرضى آخرون في الانتظار');
    return toast(c, 'لا يوجد مريض تالٍ');
  }
  final text = '${done}المريض التالي ${n['name']}. يرجى الاستعداد للدخول.';
  final msg = 'مرحبًا ${n['name']}، دورك قريب في ${clinic.value}. برجاء الاستعداد للدخول.';
  final ph = '${n['phone']}';
  if (voiceOn.value) speak(text);
  await showModalBottomSheet(
      context: c,
      builder: (ctx) => Padding(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('المريض التالي'),
            Text('${n['name']}', style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
            Text('${n['dt']} • ${n['status']}'),
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
              FilledButton.icon(icon: const Icon(Icons.volume_up), label: const Text('نداء صوتي'), onPressed: () => speak(text)),
              OutlinedButton.icon(icon: const Icon(Icons.call), label: const Text('اتصال'), onPressed: () => launchUrl(Uri.parse('tel:$ph'))),
              OutlinedButton.icon(icon: const Icon(Icons.sms), label: const Text('SMS'), onPressed: () => sms(ph, msg)),
              OutlinedButton.icon(icon: const Icon(Icons.chat), label: const Text('واتساب'), onPressed: () => wa(ph, msg)),
              FilledButton.tonalIcon(
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('بدء الكشف'),
                  onPressed: () async {
                    await touch('appts', {'status': 'داخل الكشف'}, n['id'] as int);
                    refresh();
                    if (ctx.mounted) Navigator.pop(ctx);
                  }),
            ])
          ])));
}

// ================= الأدوار والمزامنة =================
final unlocked = ValueNotifier<bool>(false);
final role = ValueNotifier<String>('nurse');
final navKey = GlobalKey<NavigatorState>();
final defFee = ValueNotifier<double>(0);
final syncMsg = ValueNotifier<String>('المزامنة غير مفعلة');
bool syncing = false;
Timer? syncDebounce;

int nowMs() => DateTime.now().millisecondsSinceEpoch;
String newUid() {
  final r = Random.secure();
  return List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join();
}

Future<void> touch(String t, Map<String, Object?> v, int id) async {
  await db.update(t, {...v, 'upd': nowMs()}, where: 'id=?', whereArgs: [id]);
  syncSoon();
}

double? toNum(String s) {
  const a = '٠١٢٣٤٥٦٧٨٩';
  var t = s;
  for (var i = 0; i < 10; i++) {
    t = t.replaceAll(a[i], '$i');
  }
  return double.tryParse(t.trim());
}

String money(num v) => '${v.toStringAsFixed(0)} جنيه';

Future<Map<String, String>?> syncCfg() async {
  final p = await SharedPreferences.getInstance();
  final u = (p.getString('sb_url') ?? '').trim(), k = (p.getString('sb_key') ?? '').trim(), c = (p.getString('clinic_code') ?? '').trim();
  if (u.isEmpty || k.isEmpty || c.length < 16) return null;
  return {'u': u.endsWith('/') ? u.substring(0, u.length - 1) : u, 'k': k, 'c': c};
}

void syncSoon() {
  syncDebounce?.cancel();
  syncDebounce = Timer(const Duration(seconds: 2), syncNow);
}

Map<String, Object?> cols(String t, DbRow r) => {
      for (final k in (t == 'patients' ? ['uid', 'name', 'phone', 'age', 'notes', 'upd', 'del'] : ['uid', 'puid', 'dt', 'status', 'reason', 'fee', 'paid', 'upd', 'del'])) k: r[k]
    };

Future<bool> applyRemote(String t, Map<String, dynamic> m, List<String> finished) async {
  final ex = await db.query(t, where: 'uid=?', whereArgs: [m['uid']]);
  if (ex.isNotEmpty && (ex.first['upd'] as int) >= (m['upd'] as int)) return true;
  if (t == 'patients') {
    final v = {'name': m['name'], 'phone': m['phone'], 'age': m['age'], 'notes': m['notes'], 'upd': m['upd'], 'del': m['del'] ?? 0};
    if (ex.isEmpty) {
      await db.insert(t, {...v, 'uid': m['uid']});
    } else {
      await db.update(t, v, where: 'uid=?', whereArgs: [m['uid']]);
    }
    return true;
  }
  final pr = await db.query('patients', columns: ['id', 'name'], where: 'uid=?', whereArgs: [m['puid']]);
  if (pr.isEmpty) return false; // المريض لم يصل بعد: لا نتقدم بعلامة المزامنة
  final v = {
    'pid': pr.first['id'],
    'puid': m['puid'],
    'dt': m['dt'],
    'status': m['status'],
    'reason': m['reason'],
    'fee': (m['fee'] as num?)?.toDouble() ?? 0,
    'paid': m['paid'] ?? 0,
    'upd': m['upd'],
    'del': m['del'] ?? 0
  };
  final oldStatus = ex.isEmpty ? null : ex.first['status'];
  if (ex.isEmpty) {
    await db.insert(t, {...v, 'uid': m['uid']});
  } else {
    await db.update(t, v, where: 'uid=?', whereArgs: [m['uid']]);
    if (m['status'] == 'انتهى' && oldStatus != 'انتهى' && (m['del'] ?? 0) == 0 && '${m['dt']}'.startsWith(day(DateTime.now()))) {
      finished.add('${pr.first['name']}');
    }
  }
  return true;
}

Future<void> syncNow() async {
  if (syncing) return;
  final cfg = await syncCfg();
  if (cfg == null) {
    syncMsg.value = 'المزامنة غير مفعلة';
    return;
  }
  syncing = true;
  try {
    final p = await SharedPreferences.getInstance();
    // المفاتيح الجديدة sb_publishable_ ليست JWT فلا تُرسل في Authorization؛ المفتاح القديم eyJ يُرسل فيه
    final h = {'apikey': cfg['k']!, if (cfg['k']!.startsWith('eyJ')) 'Authorization': 'Bearer ${cfg['k']}', 'x-clinic': cfg['c']!, 'Content-Type': 'application/json'};
    final base = '${cfg['u']}/rest/v1';
    final finished = <String>[];
    var changed = false;
    for (final t in ['patients', 'appts']) {
      var lp = p.getInt('pull_$t') ?? 0;
      while (true) {
        final res = await http.get(Uri.parse('$base/$t?clinic=eq.${cfg['c']}&srv=gt.$lp&order=srv.asc&limit=500'), headers: h).timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) throw 'HTTP ${res.statusCode}';
        final rows = jsonDecode(res.body) as List;
        var safe = lp, blocked = false;
        for (final r in rows) {
          final m = r as Map<String, dynamic>;
          final ok = await applyRemote(t, m, finished);
          if (!ok) blocked = true;
          if (!blocked) safe = m['srv'] as int;
          changed = true;
        }
        await p.setInt('pull_$t', safe);
        if (blocked || rows.length < 500 || safe == lp) break;
        lp = safe;
      }
    }
    for (final t in ['patients', 'appts']) {
      final lp = p.getInt('push_$t') ?? 0;
      final rows = await db.query(t, where: 'upd > ?', whereArgs: [lp], orderBy: 'upd ASC');
      if (rows.isEmpty) continue;
      final body = [for (final r in rows) {...cols(t, r), 'clinic': cfg['c']}];
      final res = await http
          .post(Uri.parse('$base/$t?on_conflict=clinic,uid'), headers: {...h, 'Prefer': 'resolution=merge-duplicates,return=minimal'}, body: jsonEncode(body))
          .timeout(const Duration(seconds: 30));
      if (res.statusCode >= 300) throw 'HTTP ${res.statusCode}';
      await p.setInt('push_$t', rows.last['upd'] as int);
    }
    syncMsg.value = 'آخر مزامنة: ${DateFormat('HH:mm:ss').format(DateTime.now())}';
    if (changed) refresh();
    if (role.value == 'nurse' && finished.isNotEmpty) {
      final c = navKey.currentContext;
      if (c != null && c.mounted) await callNext(c, finished: finished.last);
    }
  } catch (e) {
    syncMsg.value = 'تعذرت المزامنة (ستُعاد المحاولة): $e';
  } finally {
    syncing = false;
  }
}

// ================= الحسابات =================
Widget summary(List<DbRow> r) {
  double ps = 0, ds = 0;
  int pc = 0, dc = 0;
  for (final a in r) {
    final f = ((a['fee'] as num?) ?? 0).toDouble();
    if (a['paid'] == 1) {
      ps += f;
      pc++;
    } else {
      ds += f;
      dc++;
    }
  }
  Widget col(String t, int n, double v, Color k) => Expanded(
      child: Column(children: [
        Text(t),
        Text(money(v), style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: k)),
        Text('$n كشف', style: const TextStyle(fontSize: 12))
      ]));
  return Card(
      child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(children: [
            Text('الإجمالي: ${money(ps + ds)}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Row(children: [col('المسدد', pc, ps, Colors.green), col('غير المسدد', dc, ds, Colors.red)]),
          ])));
}

Widget accountTile(BuildContext c, DbRow a, bool edit) {
  final paid = a['paid'] == 1;
  return Card(
      child: ListTile(
    title: Text('${a['name']}'),
    subtitle: Text('${(a['dt'] as String).substring(11, 16)} • ${a['status']}'),
    trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
      Text(money((a['fee'] as num?) ?? 0), style: const TextStyle(fontWeight: FontWeight.bold)),
      Text(paid ? 'مسدد ✓' : 'لم يسدد', style: TextStyle(color: paid ? Colors.green : Colors.red)),
    ]),
    onTap: edit ? () => feeForm(c, a) : null,
  ));
}

Future<void> feeForm(BuildContext c, DbRow a) async {
  final fc = TextEditingController(text: ((a['fee'] as num?) ?? 0).toStringAsFixed(0));
  var paid = a['paid'] == 1;
  await showDialog(
      context: c,
      builder: (_) => StatefulBuilder(
          builder: (ctx, set) => AlertDialog(
                title: Text('${a['name']}'),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  TextField(controller: fc, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'المبلغ (جنيه)')),
                  SwitchListTile(title: const Text('تم السداد'), value: paid, onChanged: (v) => set(() => paid = v)),
                ]),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
                  FilledButton(
                      onPressed: () async {
                        await touch('appts', {'fee': toNum(fc.text) ?? 0, 'paid': paid ? 1 : 0}, a['id'] as int);
                        refresh();
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                      child: const Text('حفظ'))
                ],
              )));
}

class AccountsTab extends StatefulWidget {
  const AccountsTab({super.key});
  @override
  State<AccountsTab> createState() => _AccountsTabState();
}

class _AccountsTabState extends State<AccountsTab> {
  DateTime d = DateTime.now();
  @override
  Widget build(BuildContext c) => Live(() async {
        final r = await q("SELECT a.*,p.name FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? AND a.status!='ألغي' ORDER BY a.dt", ['${day(d)}%']);
        return ListView(padding: const EdgeInsets.all(8), children: [
          ListTile(
              title: Text('حسابات يوم ${day(d)}'),
              trailing: const Icon(Icons.calendar_month),
              onTap: () async {
                final x = await showDatePicker(context: c, initialDate: d, firstDate: DateTime(2020), lastDate: DateTime(2100));
                if (x != null) setState(() => d = x);
              }),
          summary(r),
          Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: FilledButton.tonalIcon(icon: const Icon(Icons.picture_as_pdf), label: const Text('تقرير الحسابات PDF'), onPressed: () => accountsPdf(c, d))),
          if (r.isEmpty) const ListTile(title: Text('لا كشوفات في هذا اليوم')),
          for (final a in r) accountTile(c, a, true),
        ]);
      });
}

Widget stat(String t, int v, Color col) => Expanded(
    child: Card(
        child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(children: [
              Text('$v', style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: col)),
              Text(t, style: const TextStyle(fontSize: 12), textAlign: TextAlign.center),
            ]))));

class MonitorTab extends StatelessWidget {
  const MonitorTab({super.key});
  @override
  Widget build(BuildContext c) => Live(() async {
        final r = await q("SELECT a.*,p.name FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? ORDER BY a.dt", ['${day(DateTime.now())}%']);
        int n(String s) => r.where((a) => a['status'] == s).length;
        final live = r.where((a) => a['status'] != 'ألغي').toList();
        return ListView(padding: const EdgeInsets.all(8), children: [
          ValueListenableBuilder<String>(
              valueListenable: syncMsg,
              builder: (_, m, __) => ListTile(dense: true, leading: const Icon(Icons.cloud_sync), title: Text(m), trailing: IconButton(icon: const Icon(Icons.refresh), onPressed: syncNow))),
          Row(children: [
            stat('في الانتظار', n('وصل'), Colors.orange),
            stat('لم يصلوا بعد', n('محجوز'), Colors.blueGrey),
            stat('داخل الكشف', n('داخل الكشف'), Colors.teal),
            stat('انتهوا', n('انتهى'), Colors.green),
          ]),
          summary(live),
          Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: FilledButton.tonalIcon(icon: const Icon(Icons.picture_as_pdf), label: const Text('تقرير اليوم PDF'), onPressed: () => accountsPdf(c, DateTime.now()))),
          const Padding(padding: EdgeInsets.all(8), child: Text('كشوفات اليوم', style: TextStyle(fontWeight: FontWeight.bold))),
          for (final a in live) accountTile(c, a, false),
        ]);
      });
}

// ================= تقرير الحسابات PDF =================
Future<void> accountsPdf(BuildContext c, DateTime d) async {
  final r = await q("SELECT a.*,p.name FROM appts a JOIN patients p ON p.id=a.pid WHERE a.del=0 AND p.del=0 AND a.dt LIKE ? ORDER BY a.dt", ['${day(d)}%']);
  final live = r.where((a) => a['status'] != 'ألغي').toList();
  final cancelled = r.length - live.length;
  double ps = 0, ds = 0;
  int pc = 0, dc = 0;
  for (final a in live) {
    final f = ((a['fee'] as num?) ?? 0).toDouble();
    if (a['paid'] == 1) {
      ps += f;
      pc++;
    } else {
      ds += f;
      dc++;
    }
  }
  final reg = pw.Font.ttf(await rootBundle.load('assets/DejaVuSans.ttf'));
  final bold = pw.Font.ttf(await rootBundle.load('assets/DejaVuSans-Bold.ttf'));
  pw.Widget cell(String t, int flex, {bool b = false, PdfColor? color}) => pw.Expanded(
      flex: flex,
      child: pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 5, horizontal: 3),
          child: pw.Text(t, textAlign: pw.TextAlign.center, style: pw.TextStyle(fontWeight: b ? pw.FontWeight.bold : pw.FontWeight.normal, color: color, fontSize: 11))));
  pw.Widget line(List<pw.Widget> cs, {PdfColor? bg}) => pw.Container(
      decoration: pw.BoxDecoration(color: bg, border: const pw.Border(bottom: pw.BorderSide(width: 0.5, color: PdfColors.grey500))),
      child: pw.Row(children: cs));
  pw.Widget kv(String k, String v, {PdfColor? color}) => pw.Padding(
      padding: const pw.EdgeInsets.symmetric(vertical: 2),
      child: pw.Row(children: [pw.Expanded(child: pw.Text(k)), pw.Text(v, style: pw.TextStyle(fontWeight: pw.FontWeight.bold, color: color))]));
  final doc = pw.Document();
  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.all(28),
    theme: pw.ThemeData.withFont(base: reg, bold: bold),
    textDirection: pw.TextDirection.rtl,
    footer: (ctx) => pw.Center(child: pw.Text('صفحة ${ctx.pageNumber} من ${ctx.pagesCount}', style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700))),
    build: (_) => [
      pw.Center(child: pw.Text(clinic.value, style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold))),
      if (doctor.value.isNotEmpty) pw.Center(child: pw.Text(doctor.value)),
      pw.SizedBox(height: 6),
      pw.Center(child: pw.Text('تقرير الحسابات اليومي — ${day(d)}', style: pw.TextStyle(fontSize: 15, fontWeight: pw.FontWeight.bold))),
      pw.SizedBox(height: 12),
      pw.Container(
          padding: const pw.EdgeInsets.all(10),
          decoration: pw.BoxDecoration(border: pw.Border.all(width: 0.8), borderRadius: pw.BorderRadius.circular(4)),
          child: pw.Column(children: [
            kv('عدد الكشوفات', '${live.length}'),
            kv('المسدد (${pc} كشف)', money(ps), color: PdfColors.green800),
            kv('غير المسدد (${dc} كشف)', money(ds), color: PdfColors.red800),
            pw.Divider(),
            kv('إجمالي الكشوفات', money(ps + ds)),
            kv('المحصّل فعليًا', money(ps), color: PdfColors.green800),
            if (cancelled > 0) kv('كشوفات ملغاة', '$cancelled'),
          ])),
      pw.SizedBox(height: 14),
      line([cell('م', 1, b: true), cell('اسم المريض', 5, b: true), cell('الوقت', 2, b: true), cell('الحالة', 3, b: true), cell('المبلغ', 3, b: true), cell('السداد', 3, b: true)], bg: PdfColors.grey300),
      for (var i = 0; i < live.length; i++)
        line([
          cell('${i + 1}', 1),
          cell('${live[i]['name']}', 5),
          cell((live[i]['dt'] as String).substring(11, 16), 2),
          cell('${live[i]['status']}', 3),
          cell(money((live[i]['fee'] as num?) ?? 0), 3),
          cell(live[i]['paid'] == 1 ? 'مسدد' : 'لم يسدد', 3, b: true, color: live[i]['paid'] == 1 ? PdfColors.green800 : PdfColors.red800),
        ]),
      if (live.isEmpty) pw.Padding(padding: const pw.EdgeInsets.all(12), child: pw.Center(child: pw.Text('لا توجد كشوفات في هذا اليوم'))),
      pw.SizedBox(height: 24),
      pw.Text('توقيع المسؤول: ....................................'),
      pw.SizedBox(height: 6),
      pw.Text('تاريخ الطباعة: ${fmt.format(DateTime.now())}', style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
    ],
  ));
  final bytes = await doc.save();
  await Printing.layoutPdf(name: 'accounts_${day(d)}.pdf', onLayout: (_) async => bytes);
}

// ================= الهوية الثابتة (شريط علوي في كل الصفحات) =================
class IdentityBar extends StatelessWidget {
  const IdentityBar({super.key});
  @override
  Widget build(BuildContext c) => Material(
      color: const Color(0xFF004D40),
      child: SafeArea(
          bottom: false,
          child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(children: [
                ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.asset('assets/logo.png', width: 34, height: 34)),
                const SizedBox(width: 8),
                const Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text('ملاذ للبرمجيات', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
                  Text('تطوير وإعداد: $ownerName', style: TextStyle(color: Colors.white70, fontSize: 11), overflow: TextOverflow.ellipsis),
                ])),
                const Icon(Icons.phone, size: 15, color: Colors.white70),
                const SizedBox(width: 4),
                const Text('01027488896', style: TextStyle(color: Colors.white, fontSize: 13)),
              ]))));
}

// ================= التوقيع الإلكتروني =================
class _SigPainter extends CustomPainter {
  final List<List<Offset>> s;
  _SigPainter(this.s);
  @override
  void paint(Canvas c, Size size) {
    final p = Paint()
      ..color = Colors.black
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    for (final st in s) {
      if (st.length == 1) {
        c.drawPoints(ui.PointMode.points, st, p);
      } else {
        final path = Path()..moveTo(st.first.dx, st.first.dy);
        for (final o in st.skip(1)) {
          path.lineTo(o.dx, o.dy);
        }
        c.drawPath(path, p);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SigPainter old) => true;
}

class SignaturePage extends StatefulWidget {
  const SignaturePage({super.key});
  @override
  State<SignaturePage> createState() => _SigState();
}

class _SigState extends State<SignaturePage> {
  final strokes = <List<Offset>>[];

  Future<void> save() async {
    final pts = [for (final s in strokes) ...s];
    if (pts.isEmpty) return toast(context, 'ارسم التوقيع أولًا');
    var minX = pts.first.dx, maxX = minX, minY = pts.first.dy, maxY = minY;
    for (final o in pts) {
      minX = min(minX, o.dx);
      maxX = max(maxX, o.dx);
      minY = min(minY, o.dy);
      maxY = max(maxY, o.dy);
    }
    const pad = 8.0;
    final w = (maxX - minX + pad * 2).ceil(), h = (maxY - minY + pad * 2).ceil();
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    canvas.translate(-minX + pad, -minY + pad);
    _SigPainter(strokes).paint(canvas, Size(w.toDouble(), h.toDouble()));
    final img = await rec.endRecording().toImage(w, h);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    if (bd == null) return;
    await (await SharedPreferences.getInstance()).setString('signature_png', base64Encode(bd.buffer.asUint8List()));
    if (!mounted) return;
    toast(context, 'تم حفظ التوقيع');
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      appBar: AppBar(title: const Text('التوقيع الإلكتروني')),
      body: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            const Text('وقّع بإصبعك داخل المربع ثم اضغط حفظ. سيُرفق التوقيع تلقائيًا بكل روشتة.'),
            const SizedBox(height: 12),
            Expanded(
                child: Container(
                    decoration: BoxDecoration(border: Border.all(color: Colors.teal, width: 2), borderRadius: BorderRadius.circular(8), color: Colors.white),
                    child: ClipRect(
                        child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onPanStart: (d) => setState(() => strokes.add([d.localPosition])),
                            onPanUpdate: (d) => setState(() => strokes.last.add(d.localPosition)),
                            child: CustomPaint(painter: _SigPainter(strokes), size: Size.infinite))))),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(child: OutlinedButton(onPressed: () => setState(strokes.clear), child: const Text('مسح'))),
              const SizedBox(width: 8),
              Expanded(child: FilledButton(onPressed: save, child: const Text('حفظ التوقيع'))),
            ]),
            TextButton(
                onPressed: () async {
                  await (await SharedPreferences.getInstance()).remove('signature_png');
                  if (c.mounted) toast(c, 'تم حذف التوقيع المحفوظ');
                },
                child: const Text('حذف التوقيع المحفوظ')),
          ])));
}

// ================= الروشتة الإلكترونية =================
Widget medName(TextEditingController c) => TextField(
    controller: c,
    textDirection: ui.TextDirection.ltr,
    textAlign: TextAlign.left,
    autocorrect: false,
    style: const TextStyle(fontFamily: 'Hand', fontSize: 19),
    decoration: InputDecoration(
        hintText: 'Drug name',
        isDense: true,
        border: const OutlineInputBorder(),
        suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        suffixIcon: MicButton(c, en: true)));

Widget medDose(TextEditingController c) => TextField(
    controller: c,
    style: const TextStyle(fontSize: 16),
    decoration: InputDecoration(
        hintText: 'الجرعة',
        isDense: true,
        border: const OutlineInputBorder(),
        suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        suffixIcon: MicButton(c)));

class PrescriptionPage extends StatefulWidget {
  final DbRow p;
  final DbRow? rec;
  const PrescriptionPage(this.p, {this.rec, super.key});
  @override
  State<PrescriptionPage> createState() => _RxState();
}

class _RxState extends State<PrescriptionPage> {
  final complaint = TextEditingController(), diagnosis = TextEditingController(), notes = TextEditingController();
  final meds = <List<TextEditingController>>[];
  Uint8List? sig;
  int? recId;
  String date = day(DateTime.now());

  @override
  void initState() {
    super.initState();
    final r = widget.rec;
    if (r != null) {
      recId = r['id'] as int;
      complaint.text = '${r['complaint'] ?? ''}';
      diagnosis.text = '${r['diagnosis'] ?? ''}';
      date = '${r['dt']}';
      final raw = '${r['meds'] ?? ''}';
      if (raw.isNotEmpty && raw != 'null') {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        for (final it in (m['items'] as List)) {
          meds.add([TextEditingController(text: '${it['n']}'), TextEditingController(text: '${it['d']}')]);
        }
        notes.text = '${m['notes'] ?? ''}';
      } else if ('${r['treatment'] ?? ''}'.trim().isNotEmpty) {
        meds.add([TextEditingController(text: '${r['treatment']}'), TextEditingController()]);
      }
    }
    if (meds.isEmpty) meds.add([TextEditingController(), TextEditingController()]);
    loadSig();
  }

  Future<void> loadSig() async {
    final s = (await SharedPreferences.getInstance()).getString('signature_png');
    if (mounted) setState(() => sig = s == null ? null : base64Decode(s));
  }

  List<Map<String, String>> items() => [
        for (final m in meds)
          if (m[0].text.trim().isNotEmpty) {'n': m[0].text.trim(), 'd': m[1].text.trim()}
      ];

  Map<String, Object?> data() => {'items': items(), 'notes': notes.text.trim(), 'date': date};

  Future<void> save() async {
    final it = items();
    final vals = {
      'pid': widget.p['id'],
      'dt': date,
      'complaint': complaint.text.trim(),
      'diagnosis': diagnosis.text.trim(),
      'treatment': it.map((e) => e['n']).join('، '),
      'meds': jsonEncode({'items': it, 'notes': notes.text.trim()})
    };
    if (recId == null) {
      recId = await db.insert('records', vals);
    } else {
      await db.update('records', vals, where: 'id=?', whereArgs: [recId]);
    }
    refresh();
  }

  bool needMeds() {
    if (items().isNotEmpty) return false;
    toast(context, 'أضف دواءً واحدًا على الأقل');
    return true;
  }

  Future<void> printRx() async {
    if (needMeds()) return;
    await save();
    final b = await rxPdf(widget.p, data(), sig);
    await Printing.layoutPdf(name: 'prescription_$date.pdf', onLayout: (_) async => b);
  }

  Future<void> shareRx() async {
    if (needMeds()) return;
    await save();
    final b = await rxPdf(widget.p, data(), sig);
    await Printing.sharePdf(bytes: b, filename: 'prescription_$date.pdf');
  }

  Future<void> toPharmacy() async {
    if (needMeds()) return;
    final sp = await SharedPreferences.getInstance();
    final ph = (sp.getString('pharmacy_phone') ?? '').trim();
    final pn = (sp.getString('pharmacy_name') ?? '').trim();
    if (!mounted) return;
    if (ph.isEmpty) return toast(context, 'اضبط رقم الصيدلية من الإعدادات أولًا');
    if (!await confirm(context, 'سيتم إرسال اسم المريض والأدوية إلى ${pn.isEmpty ? 'الصيدلية' : pn} عبر واتساب. متابعة؟')) return;
    await save();
    final it = items();
    final age = widget.p['age'] == null ? '' : ' (${widget.p['age']} سنة)';
    final txt = 'روشتة إلكترونية — ${clinic.value}\nالطبيب: ${doctor.value}\nالمريض: ${widget.p['name']}$age\nالتاريخ: $date\n\nالأدوية:\n'
        '${[for (var i = 0; i < it.length; i++) '${i + 1}) ${it[i]['n']}${it[i]['d']!.isEmpty ? '' : ' — ${it[i]['d']}'}'].join('\n')}'
        '${notes.text.trim().isEmpty ? '' : '\n\nملاحظات: ${notes.text.trim()}'}';
    await wa(ph, txt);
  }

  Future<void> finishAndCall() async {
    await save();
    final r = await q("SELECT id FROM appts WHERE del=0 AND pid=? AND dt LIKE ? AND status NOT IN ('ألغي','انتهى') ORDER BY CASE status WHEN 'داخل الكشف' THEN 0 WHEN 'وصل' THEN 1 ELSE 2 END, dt LIMIT 1", [widget.p['id'], '${day(DateTime.now())}%']);
    if (!mounted) return;
    if (r.isEmpty) return toast(context, 'لا يوجد كشف مفتوح لهذا المريض اليوم');
    await touch('appts', {'status': 'انتهى'}, r.first['id'] as int);
    syncNow();
    refresh();
    if (mounted) toast(context, 'تم إنهاء الكشف وإشعار الممرض لاستدعاء المريض التالي');
  }

  @override
  Widget build(BuildContext c) {
    final p = widget.p;
    Widget cell(String t, String v, int flex) => Expanded(
        flex: flex,
        child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Column(children: [
              Text(t, style: const TextStyle(fontSize: 11, color: Colors.black54)),
              const SizedBox(height: 2),
              Text(v.isEmpty ? '-' : v, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
            ])));
    return Scaffold(
      appBar: AppBar(title: Text('روشتة  •  $date')),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Colors.deepOrange, visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)), textStyle: const TextStyle(fontSize: 13)),
                icon: const Icon(Icons.campaign, size: 18),
                label: const Text('استدعاء المريض التالي'),
                onPressed: finishAndCall)),
        const SizedBox(height: 6),
        Card(
            child: IntrinsicHeight(
                child: Row(children: [
          cell('الاسم', '${p['name']}', 3),
          const VerticalDivider(width: 1),
          cell('السن', '${p['age'] ?? ''}', 1),
          const VerticalDivider(width: 1),
          cell('رقم التليفون', '${p['phone'] ?? ''}', 2),
        ]))),
        const SizedBox(height: 8),
        TextField(controller: complaint, maxLines: null, decoration: InputDecoration(labelText: 'الشكوى', suffixIcon: MicButton(complaint), border: const OutlineInputBorder())),
        const SizedBox(height: 8),
        TextField(controller: diagnosis, maxLines: null, decoration: InputDecoration(labelText: 'التشخيص', suffixIcon: MicButton(diagnosis), border: const OutlineInputBorder())),
        const SizedBox(height: 12),
        const Text('الأدوية (Rx)  —  اسم الدواء بالإنجليزية والجرعة بالعربية، والمايك للإدخال الصوتي', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        for (var i = 0; i < meds.length; i++)
          Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(flex: 5, child: medName(meds[i][0])),
                const SizedBox(width: 6),
                Expanded(flex: 5, child: medDose(meds[i][1])),
                if (meds.length > 1) IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.delete, color: Colors.red), onPressed: () => setState(() => meds.removeAt(i))),
              ])),
        Center(
            child: FilledButton.tonalIcon(
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)), textStyle: const TextStyle(fontSize: 13)),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('إضافة دواء'),
                onPressed: () => setState(() => meds.add([TextEditingController(), TextEditingController()])))),
        const SizedBox(height: 10),
        TextField(controller: notes, maxLines: null, decoration: InputDecoration(labelText: 'ملاحظات وتعليمات للمريض', suffixIcon: MicButton(notes), border: const OutlineInputBorder())),
        const SizedBox(height: 10),
        Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)), textStyle: const TextStyle(fontSize: 13)),
                icon: const Icon(Icons.psychology, size: 18),
                label: const Text('اقتراح خطة علاجية'),
                onPressed: () => showDialog(
                    context: c,
                    builder: (ctx) => AlertDialog(
                          title: const Text('مساعد الذكاء الاصطناعي'),
                          content: const Text('ستتاح هذه الميزة في مرحلة لاحقة. سيقترح المساعد خيارات للتشخيص والعلاج، والقرار النهائي دائمًا للطبيب.'),
                          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('حسنًا'))],
                        )))),
        const SizedBox(height: 6),
        Card(
            child: ListTile(
                leading: sig == null ? const Icon(Icons.draw) : null,
                title: sig == null ? const Text('لم يُضبط التوقيع الإلكتروني بعد') : Image.memory(sig!, height: 60, alignment: Alignment.centerRight),
                subtitle: Text(sig == null ? 'اضغط لإضافته مرة واحدة' : 'يُرفق تلقائيًا بكل روشتة'),
                onTap: () async {
                  await Navigator.push(c, MaterialPageRoute(builder: (_) => const SignaturePage()));
                  loadSig();
                })),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton.icon(
              icon: const Icon(Icons.save),
              label: const Text('حفظ'),
              onPressed: () async {
                await save();
                if (c.mounted) toast(c, 'تم حفظ الروشتة');
              }),
          FilledButton.icon(icon: const Icon(Icons.print), label: const Text('طباعة'), onPressed: printRx),
          OutlinedButton.icon(icon: const Icon(Icons.picture_as_pdf), label: const Text('مشاركة PDF'), onPressed: shareRx),
          OutlinedButton.icon(icon: const Icon(Icons.local_pharmacy), label: const Text('إرسال للصيدلية'), onPressed: toPharmacy),
        ]),
        const SizedBox(height: 24),
      ]),
    );
  }
}

Future<Uint8List> rxPdf(DbRow p, Map<String, Object?> d, Uint8List? sig) async {
  final reg = pw.Font.ttf(await rootBundle.load('assets/DejaVuSans.ttf'));
  final bold = pw.Font.ttf(await rootBundle.load('assets/DejaVuSans-Bold.ttf'));
  final hand = pw.Font.ttf(await rootBundle.load('assets/hand.ttf'));
  final items = [for (final e in (d['items'] as List)) Map<String, String>.from(e as Map)];
  final notes = '${d['notes'] ?? ''}';
  final doc = pw.Document();
  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a5,
    margin: const pw.EdgeInsets.all(26),
    theme: pw.ThemeData.withFont(base: reg, bold: bold),
    textDirection: pw.TextDirection.rtl,
    build: (_) => [
      pw.Center(child: pw.Text(clinic.value, style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold))),
      if (doctor.value.isNotEmpty) pw.Center(child: pw.Text(doctor.value, style: const pw.TextStyle(fontSize: 12))),
      pw.Divider(),
      pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
        pw.Text('المريض: ${p['name']}${p['age'] == null ? '' : ' (${p['age']} سنة)'}'),
        pw.Text('التاريخ: ${d['date']}'),
      ]),
      pw.SizedBox(height: 10),
      pw.Directionality(
          textDirection: pw.TextDirection.ltr,
          child: pw.Align(alignment: pw.Alignment.centerLeft, child: pw.Text('Rx', style: pw.TextStyle(font: hand, fontSize: 34)))),
      pw.SizedBox(height: 6),
      for (var i = 0; i < items.length; i++)
        pw.Directionality(
            textDirection: pw.TextDirection.ltr,
            child: pw.Row(children: [
              pw.Expanded(
                  child: pw.Padding(
                      padding: const pw.EdgeInsets.only(bottom: 10),
                      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
                        pw.Text('${i + 1}. ${items[i]['n']}', style: pw.TextStyle(font: hasAr(items[i]['n'] ?? '') ? reg : hand, fontSize: 17)),
                        if ((items[i]['d'] ?? '').isNotEmpty)
                          pw.Padding(
                              padding: const pw.EdgeInsets.only(left: 18, top: 2),
                              child: hasAr(items[i]['d']!)
                                  ? pw.Directionality(textDirection: pw.TextDirection.rtl, child: pw.Text(items[i]['d']!, style: pw.TextStyle(font: reg, fontSize: 12)))
                                  : pw.Text(items[i]['d']!, style: pw.TextStyle(font: hand, fontSize: 14, color: PdfColors.grey800))),
                      ]))),
            ])),
      if (notes.isNotEmpty) pw.Padding(padding: const pw.EdgeInsets.only(top: 6), child: pw.Text('ملاحظات: $notes', style: const pw.TextStyle(fontSize: 11))),
      pw.SizedBox(height: 24),
      pw.Align(
          alignment: pw.Alignment.centerLeft,
          child: pw.Column(children: [
            if (sig != null) pw.Image(pw.MemoryImage(sig), height: 50) else pw.SizedBox(height: 40),
            pw.Container(width: 130, height: 0.8, color: PdfColors.grey700),
            pw.Text('توقيع الطبيب', style: const pw.TextStyle(fontSize: 10)),
          ])),
    ],
  ));
  return doc.save();
}

bool hasAr(String s) => RegExp('[\u0600-\u06FF]').hasMatch(s);
