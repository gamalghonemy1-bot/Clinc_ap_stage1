import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart';
import 'license.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle, Clipboard, ClipboardData;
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

bool micOk(String l) => !['الهاتف', 'السن', 'الرقم', 'رقم', 'رابط', 'مفتاح', 'كود', 'سعر', 'البريد', 'كلمة'].any(l.startsWith);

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
const accSql = 'CREATE TABLE IF NOT EXISTS accounts(id INTEGER PRIMARY KEY AUTOINCREMENT,email TEXT UNIQUE,role TEXT,salt TEXT,hash TEXT,active INTEGER DEFAULT 1,created INTEGER)';
const devSql = 'CREATE TABLE IF NOT EXISTS devices(did TEXT PRIMARY KEY,account_id INTEGER,key TEXT,label TEXT,last_seen INTEGER,revoked INTEGER DEFAULT 0)';
Future<Database> openDb() async => openDatabase(pth.join(await getDatabasesPath(), 'clinic.db'),
    version: 6,
    onCreate: (d, v) async {
      await d.execute('CREATE TABLE patients(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT,phone TEXT,age INTEGER,notes TEXT,uid TEXT,upd INTEGER DEFAULT 0,del INTEGER DEFAULT 0,dirty INTEGER DEFAULT 0,rev INTEGER DEFAULT 0)');
      await d.execute('CREATE TABLE appts(id INTEGER PRIMARY KEY AUTOINCREMENT,pid INTEGER,dt TEXT,status TEXT,reason TEXT,uid TEXT,puid TEXT,fee REAL DEFAULT 0,paid INTEGER DEFAULT 0,upd INTEGER DEFAULT 0,del INTEGER DEFAULT 0,dirty INTEGER DEFAULT 0,rev INTEGER DEFAULT 0)');
      await d.execute('CREATE TABLE records(id INTEGER PRIMARY KEY AUTOINCREMENT,pid INTEGER,dt TEXT,complaint TEXT,diagnosis TEXT,treatment TEXT,meds TEXT,uid TEXT,puid TEXT,upd INTEGER DEFAULT 0,del INTEGER DEFAULT 0,dirty INTEGER DEFAULT 0,rev INTEGER DEFAULT 0)');
      await d.execute(msgsSql);
      await d.execute(accSql);
      await d.execute(devSql);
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
      if (o < 6) {
        await d.execute(accSql);
        await d.execute(devSql);
        await d.execute('UPDATE patients SET upd = IFNULL(upd,0) + id');
        await d.execute('UPDATE appts SET upd = IFNULL(upd,0) + id');
      }
      if (o < 5) {
        for (final s in [
          'ALTER TABLE patients ADD COLUMN dirty INTEGER DEFAULT 0',
          'ALTER TABLE patients ADD COLUMN rev INTEGER DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN dirty INTEGER DEFAULT 0',
          'ALTER TABLE appts ADD COLUMN rev INTEGER DEFAULT 0',
          'ALTER TABLE records ADD COLUMN uid TEXT',
          'ALTER TABLE records ADD COLUMN puid TEXT',
          'ALTER TABLE records ADD COLUMN upd INTEGER DEFAULT 0',
          'ALTER TABLE records ADD COLUMN del INTEGER DEFAULT 0',
          'ALTER TABLE records ADD COLUMN dirty INTEGER DEFAULT 0',
          'ALTER TABLE records ADD COLUMN rev INTEGER DEFAULT 0'
        ]) {
          await d.execute(s);
        }
        final now = nowMs();
        // معرّفات ثابتة مشتقة من المعرّف القديم: نفس السجل يأخذ نفس UUID على كل الأجهزة (بلا تكرار)
        for (final t in ['patients', 'appts']) {
          for (final r in await d.query(t, columns: ['id', 'uid'])) {
            await d.update(t, {'uid': uuidFrom('${r['uid']}'), 'upd': now, 'dirty': 1, 'rev': 0}, where: 'id=?', whereArgs: [r['id']]);
          }
        }
        await d.execute('UPDATE appts SET puid=(SELECT uid FROM patients WHERE patients.id=appts.pid)');
        for (final r in await d.query('records', columns: ['id'])) {
          await d.update('records', {'uid': newUid(), 'upd': now, 'dirty': 1}, where: 'id=?', whereArgs: [r['id']]);
        }
        await d.execute('UPDATE records SET puid=(SELECT uid FROM patients WHERE patients.id=records.pid)');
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
  Timer? tm, st, bk;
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
    bk = Timer.periodic(const Duration(minutes: 30), (_) => autoBackup());
    syncNow();
    autoBackup();
  }

  @override
  void dispose() {
    bk?.cancel();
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
                TextField(controller: cs[i], obscureText: ls[i].startsWith('كلمة'), decoration: InputDecoration(labelText: ls[i], suffixIcon: micOk(ls[i]) ? MicButton(cs[i]) : null))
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
  await db.insert('patients', {'name': v[0].trim(), 'phone': v[1].trim(), 'age': int.tryParse(v[2]), 'notes': v[3], 'uid': newUid(), 'upd': nowMs(), 'del': 0, 'dirty': isHost ? 0 : 1, 'rev': isHost ? 1 : 0});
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
                          await db.insert('appts', {...vals, 'status': 'محجوز', 'uid': newUid(), 'puid': pu.first['uid'], 'fee': defFee.value, 'paid': 0, 'upd': nowMs(), 'del': 0, 'dirty': isHost ? 0 : 1, 'rev': isHost ? 1 : 0});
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
                for (final a in await db.query('appts', columns: ['id'], where: 'pid=?', whereArgs: [p['id']])) {
                  await touch('appts', {'del': 1}, a['id'] as int);
                }
                await db.update('records', {'del': 1, 'upd': nowMs(), 'dirty': 1}, where: 'pid=?', whereArgs: [p['id']]);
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
          final r = await q('SELECT * FROM records WHERE pid=? AND del=0 ORDER BY id DESC', [p['id']]);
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
                        await touch('records', {'del': 1}, x['id'] as int);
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
        final r = await q('SELECT r.*,p.name,p.phone FROM records r JOIN patients p ON p.id=r.pid WHERE p.del=0 AND r.del=0 AND r.dt >= ? ORDER BY r.id DESC', [wk]);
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

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});
  @override
  Widget build(BuildContext c) {
    final doc = isHost;
    return Scaffold(
        appBar: AppBar(title: const Text('الإعدادات')),
        body: ListView(children: [
          ListTile(leading: const Icon(Icons.badge), title: Text(doc ? 'جهاز الطبيب (المخزن الرئيسي)' : 'جهاز الممرض'), subtitle: Text(clinic.value)),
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
                  leading: const Icon(Icons.wifi),
                  title: Text(doc ? 'حالة الخادم (ربط الممرضين)' : 'حالة المزامنة مع جهاز الطبيب'),
                  subtitle: Text(m),
                  trailing: doc ? null : IconButton(icon: const Icon(Icons.refresh), onPressed: syncNow))),
          if (doc) ...[
            ListTile(leading: const Icon(Icons.groups), title: const Text('الممرضون وربط الأجهزة'), onTap: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const NursesPage()))),
            ListTile(leading: const Icon(Icons.backup), title: const Text('النسخ الاحتياطي والتصدير والاستيراد'), onTap: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const BackupPage()))),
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
            ListTile(
                leading: const Icon(Icons.password),
                title: const Text('تغيير كلمة مرور الطبيب'),
                onTap: () async {
                  final v = await form(c, 'تغيير كلمة المرور', ['كلمة المرور الحالية', 'كلمة المرور الجديدة']);
                  if (v == null) return;
                  if (!await verifyPassword(v[0]) || v[1].length < 6) return toast(c, 'كلمة المرور الحالية خاطئة أو الجديدة أقل من 6 أحرف');
                  final a = await db.query('accounts', where: "role='doctor'", limit: 1);
                  final salt = rnd(8);
                  await db.update('accounts', {'salt': salt, 'hash': accHash(preHash('${a.first['email']}', v[1]), salt)}, where: 'id=?', whereArgs: [a.first['id']]);
                  if (c.mounted) toast(c, 'تم تغيير كلمة المرور');
                }),
          ] else
            ListTile(
                leading: const Icon(Icons.link_off, color: Colors.red),
                title: const Text('فصل هذا الجهاز عن العيادة'),
                subtitle: const Text('يمسح بيانات هذا الجهاز (تبقى محفوظة عند الطبيب)'),
                onTap: () async {
                  final n = await pendingCount();
                  if (!c.mounted) return;
                  if (!await confirm(c, n > 0 ? 'يوجد $n تغيير لم يصل لجهاز الطبيب وسيضيع. هل تريد الفصل؟' : 'سيتم مسح بيانات هذا الجهاز وفصله. متابعة؟')) return;
                  if (!c.mounted) return;
                  Navigator.of(c).popUntil((r) => r.isFirst);
                  await resetDevice('');
                }),
        ]));
  }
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

int lastUpdMs = 0;
// وقت تصاعدي صارم (لا يتكرر ولا يتراجع) ليُستخدم كمؤشر سحب آمن بين الأجهزة
int nowMs() {
  final n = DateTime.now().millisecondsSinceEpoch;
  lastUpdMs = n > lastUpdMs ? n : lastUpdMs + 1;
  return lastUpdMs;
}
Future<void> touch(String t, Map<String, Object?> v, int id) async {
  final cols = {...v, 'upd': nowMs()};
  if (isHost) {
    await db.rawUpdate('UPDATE $t SET ${cols.keys.map((k) => '$k=?').join(',')}, rev=COALESCE(rev,0)+1 WHERE id=?', [...cols.values, id]);
  } else {
    await db.update(t, {...cols, 'dirty': 1}, where: 'id=?', whereArgs: [id]);
  }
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

// ================= الربط المحلي بين جهاز الطبيب والممرض (Wi-Fi) — بدون سيرفر خارجي =================
// جهاز الطبيب = المخزن الرئيسي والخادم. جهاز الممرض = نسخة عمل محلية تتزامن معه عبر الشبكة المحلية.
const lanPort = 8765;
const discPort = 45455;
const statusRank = {'محجوز': 0, 'وصل': 1, 'داخل الكشف': 2, 'انتهى': 3, 'ألغي': 4};

final devRole = ValueNotifier<String?>(null);
bool get isHost => role.value == 'doctor';
String hostId = '', epoch = '', nDid = '', nKey = '';
HttpServer? lanServer;
RawDatagramSocket? discSock;
final pairCodes = <String, Map<String, Object>>{};
final pairFails = <String, List<int>>{};

String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
String rnd(int nBytes) {
  final r = Random.secure();
  return hex(List<int>.generate(nBytes, (_) => r.nextInt(256)));
}

String rndCode(int n) {
  const a = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final r = Random.secure();
  return List.generate(n, (_) => a[r.nextInt(a.length)]).join();
}

String fmtUuid(List<int> b) {
  final s = hex(b);
  return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20)}';
}

String newUid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  return fmtUuid(b);
}

String uuidFrom(String s) {
  final b = sha256.convert(utf8.encode('clinic-uid|$s')).bytes.sublist(0, 16).toList();
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  return fmtUuid(b);
}

String sh(dynamic s, int n) {
  final t = '$s';
  return t.length <= n ? t : t.substring(0, n);
}

String arErr(String m) {
  final l = m.toLowerCase();
  if (l.contains('socketexception') || l.contains('clientexception') || l.contains('timeout') || l.contains('failed host')) return 'لا يوجد اتصال';
  return m;
}

// ---------- تشفير بسيط موثّق من مكتبة crypto فقط: HMAC-CTR + HMAC-SHA256 (Encrypt-then-MAC) ----------
List<int> hmacB(List<int> key, List<int> data) => Hmac(sha256, key).convert(data).bytes;

Uint8List pbkdf2(String secret, String salt, int iters) {
  final h = Hmac(sha256, utf8.encode(secret));
  var u = h.convert([...utf8.encode(salt), 0, 0, 0, 1]).bytes;
  final acc = List<int>.from(u);
  for (var i = 1; i < iters; i++) {
    u = h.convert(u).bytes;
    for (var j = 0; j < 32; j++) {
      acc[j] ^= u[j];
    }
  }
  return Uint8List.fromList(acc);
}

Uint8List _keystream(List<int> kEnc, List<int> nonce, int len) {
  final out = Uint8List(len);
  final h = Hmac(sha256, kEnc);
  var off = 0, ctr = 0;
  while (off < len) {
    final blk = h.convert([...nonce, (ctr >> 24) & 255, (ctr >> 16) & 255, (ctr >> 8) & 255, ctr & 255]).bytes;
    for (var i = 0; i < 32 && off < len; i++) {
      out[off++] = blk[i];
    }
    ctr++;
  }
  return out;
}

String seal(List<int> key, String text) {
  final kEnc = hmacB(key, utf8.encode('enc')), kMac = hmacB(key, utf8.encode('mac'));
  final r = Random.secure();
  final nonce = List<int>.generate(16, (_) => r.nextInt(256));
  final pt = utf8.encode(text);
  final ks = _keystream(kEnc, nonce, pt.length);
  final ct = Uint8List(pt.length);
  for (var i = 0; i < pt.length; i++) {
    ct[i] = pt[i] ^ ks[i];
  }
  final tag = hmacB(kMac, [...nonce, ...ct]);
  return base64Encode([...nonce, ...ct, ...tag]);
}

String? openSealed(List<int> key, String b64) {
  try {
    final all = base64Decode(b64.trim());
    if (all.length < 48) return null;
    final nonce = all.sublist(0, 16), tag = all.sublist(all.length - 32), ct = all.sublist(16, all.length - 32);
    final kEnc = hmacB(key, utf8.encode('enc')), kMac = hmacB(key, utf8.encode('mac'));
    final exp = hmacB(kMac, [...nonce, ...ct]);
    var diff = 0;
    for (var i = 0; i < 32; i++) {
      diff |= exp[i] ^ tag[i];
    }
    if (diff != 0) return null;
    final ks = _keystream(kEnc, nonce, ct.length);
    final pt = Uint8List(ct.length);
    for (var i = 0; i < ct.length; i++) {
      pt[i] = ct[i] ^ ks[i];
    }
    return utf8.decode(pt);
  } catch (_) {
    return null;
  }
}

// ---------- الحسابات المحلية ----------
String preHash(String email, String pw) => hex(pbkdf2(pw, 'clinic-pre|${email.trim().toLowerCase()}', 4000));
String accHash(String pre, String salt) => hex(pbkdf2(pre, salt, 4000));

Future<bool> verifyPassword(String pw) async {
  final p = await SharedPreferences.getInstance();
  if (isHost) {
    final a = await db.query('accounts', where: "role='doctor'", limit: 1);
    if (a.isEmpty) return false;
    return accHash(preHash('${a.first['email']}', pw), '${a.first['salt']}') == '${a.first['hash']}';
  }
  final e = p.getString('acct_email') ?? '';
  return accHash(preHash(e, pw), p.getString('acct_salt') ?? '') == (p.getString('acct_hash') ?? '');
}

Future<String> accountEmail() async {
  if (isHost) {
    final a = await db.query('accounts', where: "role='doctor'", limit: 1);
    return a.isEmpty ? '' : '${a.first['email']}';
  }
  return (await SharedPreferences.getInstance()).getString('acct_email') ?? '';
}

Future<List<String>> localIps() async {
  final out = <String>[];
  try {
    for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in ni.addresses) {
        if (!a.isLoopback) out.add(a.address);
      }
    }
  } catch (_) {}
  return out;
}

Map<String, Object?> toWire(String t, DbRow r) => {
      for (final k in (t == 'patients' ? ['uid', 'name', 'phone', 'age', 'notes', 'del', 'rev', 'upd'] : ['uid', 'puid', 'dt', 'status', 'reason', 'fee', 'paid', 'del', 'rev', 'upd'])) k: r[k]
    };

void syncSoon() {
  syncDebounce?.cancel();
  syncDebounce = Timer(const Duration(seconds: 2), syncNow);
}

Future<void> wipeData() async {
  for (final t in ['patients', 'appts', 'records', 'msgs']) {
    await db.delete(t);
  }
  final p = await SharedPreferences.getInstance();
  for (final k in ['lan_since_patients', 'lan_since_appts', 'n_epoch']) {
    await p.remove(k);
  }
  refresh();
}

Future<int> pendingCount() async => Sqflite.firstIntValue(await db.rawQuery('SELECT (SELECT COUNT(*) FROM patients WHERE dirty=1)+(SELECT COUNT(*) FROM appts WHERE dirty=1)')) ?? 0;

// ================= الخادم (جهاز الطبيب) =================
Future<void> initUpdClock() async {
  final r = await db.rawQuery('SELECT MAX(m) AS m FROM (SELECT MAX(upd) AS m FROM patients UNION ALL SELECT MAX(upd) AS m FROM appts)');
  final v = (r.first['m'] as int?) ?? 0;
  if (v > lastUpdMs) lastUpdMs = v;
}

Future<void> startHost() async {
  if (lanServer != null) return;
  try {
    await initUpdClock();
    lanServer = await HttpServer.bind(InternetAddress.anyIPv4, lanPort, shared: true);
    lanServer!.listen(handleReq, onError: (_) {});
    final ds = await RawDatagramSocket.bind(InternetAddress.anyIPv4, discPort, reuseAddress: true);
    discSock = ds;
    ds.listen((ev) {
      if (ev == RawSocketEvent.read) {
        final d = ds.receive();
        if (d != null && utf8.decode(d.data, allowMalformed: true).startsWith('CLINIC?')) {
          ds.send(utf8.encode('CLINIC!|$hostId|$lanPort|${clinic.value}'), d.address, d.port);
        }
      }
    });
    final ips = await localIps();
    syncMsg.value = 'الخادم يعمل — ${ips.isEmpty ? 'لا توجد شبكة' : '${ips.first}:$lanPort'}';
  } catch (e) {
    syncMsg.value = 'تعذر تشغيل الخادم: $e';
    lanServer = null;
  }
}

Future<void> handleReq(HttpRequest rq) async {
  Future<void> send(int s, ContentType ct, String txt) async {
    rq.response.statusCode = s;
    rq.response.headers.contentType = ct;
    rq.response.write(txt);
    await rq.response.close();
  }

  try {
    final path = rq.uri.path;
    if (rq.method == 'GET' && path == '/ping') {
      return send(200, ContentType.json, jsonEncode({'app': 'clinic', 'hostId': hostId, 'name': clinic.value}));
    }
    if (rq.method == 'POST' && rq.contentLength <= 8000000) {
      final body = await utf8.decoder.bind(rq).join();
      if (path == '/pair') return hostPair(rq, body, send);
      if (path == '/sync') return hostSync(rq, body, send);
    }
    return send(404, ContentType.text, 'not found');
  } catch (_) {
    try {
      rq.response.statusCode = 500;
      await rq.response.close();
    } catch (_) {}
  }
}

Future<void> hostPair(HttpRequest rq, String body, Future<void> Function(int, ContentType, String) send) async {
  final who = rq.connectionInfo?.remoteAddress.address ?? '?';
  final fails = (pairFails[who] ?? []).where((t) => nowMs() - t < 300000).toList();
  if (fails.length >= 6) return send(429, ContentType.json, jsonEncode({'err': 'محاولات كثيرة، انتظر 5 دقائق'}));
  Future<void> deny(String msg) {
    fails.add(nowMs());
    pairFails[who] = fails;
    return send(403, ContentType.json, jsonEncode({'err': msg}));
  }

  final m = jsonDecode(body) as Map<String, dynamic>;
  final code = '${m['code']}'.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  final info = pairCodes[code];
  if (info == null || (info['exp'] as int) < nowMs()) return deny('كود الربط غير صحيح أو انتهت صلاحيته');
  final acc = await db.query('accounts', where: 'id=? AND active=1', whereArgs: [info['acc']]);
  if (acc.isEmpty) return deny('الحساب غير موجود أو موقوف');
  final a = acc.first;
  if ('${a['email']}' != '${m['email']}'.trim().toLowerCase() || accHash('${m['pre']}', '${a['salt']}') != '${a['hash']}') {
    return deny('البريد أو كلمة المرور غير صحيحة');
  }
  pairCodes.remove(code);
  final did = rnd(8), key = rnd(32);
  await db.insert('devices', {'did': did, 'account_id': a['id'], 'key': key, 'label': a['email'], 'last_seen': nowMs(), 'revoked': 0});
  final kc = pbkdf2(code, 'clinic-pair|$hostId', 2000);
  final payload = jsonEncode({
    'did': did,
    'key': key,
    'hostId': hostId,
    'clinic': clinic.value,
    'doctor': doctor.value,
    'fee': defFee.value,
    'email': a['email'],
    'salt': a['salt'],
    'hash': a['hash'],
    'epoch': epoch
  });
  return send(200, ContentType.json, jsonEncode({'sealed': seal(kc, payload)}));
}

Future<Map<String, Object?>?> hostApply(String t, Map<String, dynamic> r) async {
  final uid = '${r['uid']}';
  if (uid.length < 30) return null;
  final ex = await db.query(t, where: 'uid=?', whereArgs: [uid]);
  final now = nowMs();
  final conflict = ex.isNotEmpty && ((r['rev'] as num?)?.toInt() ?? 0) != ((ex.first['rev'] as int?) ?? 0);
  Map<String, Object?> v;
  if (t == 'patients') {
    v = {'name': r['name'], 'phone': r['phone'], 'age': r['age'], 'notes': r['notes'], 'del': r['del'] == 1 ? 1 : 0};
  } else {
    final pr = await db.query('patients', columns: ['id'], where: 'uid=?', whereArgs: [r['puid']]);
    if (pr.isEmpty) return null;
    var status = '${r['status']}';
    if (conflict) {
      final hs = '${ex.first['status']}';
      if ((statusRank[hs] ?? 0) > (statusRank[status] ?? 0)) status = hs; // عند التعارض: الحالة لا تتراجع
    }
    v = {'pid': pr.first['id'], 'puid': r['puid'], 'dt': r['dt'], 'status': status, 'reason': r['reason'], 'fee': (r['fee'] as num?)?.toDouble() ?? 0, 'paid': r['paid'] == 1 ? 1 : 0, 'del': r['del'] == 1 ? 1 : 0};
  }
  if (ex.isEmpty) {
    await db.insert(t, {...v, 'uid': uid, 'upd': now, 'rev': 1, 'dirty': 0});
    return {'uid': uid, 'rev': 1};
  }
  final rev = ((ex.first['rev'] as int?) ?? 0) + 1;
  await db.update(t, {...v, 'upd': now, 'rev': rev, 'dirty': 0}, where: 'uid=?', whereArgs: [uid]);
  return {'uid': uid, 'rev': rev};
}

Future<void> hostSync(HttpRequest rq, String body, Future<void> Function(int, ContentType, String) send) async {
  final did = rq.headers.value('x-dev') ?? '';
  final dv = await db.query('devices', where: 'did=?', whereArgs: [did]);
  if (dv.isEmpty) return send(401, ContentType.text, 'unknown');
  final d = dv.first;
  final acc = await db.query('accounts', where: 'id=?', whereArgs: [d['account_id']]);
  if (d['revoked'] == 1 || acc.isEmpty || acc.first['active'] != 1) return send(403, ContentType.text, 'revoked');
  final key = utf8.encode('${d['key']}');
  final plain = openSealed(key, body);
  if (plain == null) return send(401, ContentType.text, 'bad-tag');
  final req = jsonDecode(plain) as Map<String, dynamic>;
  final changes = (req['changes'] as Map?) ?? {};
  final acks = <Map<String, Object?>>[];
  for (final t in ['patients', 'appts']) {
    for (final r in ((changes[t] as List?) ?? [])) {
      final ack = await hostApply(t, r as Map<String, dynamic>);
      if (ack != null) acks.add({'t': t, ...ack});
    }
  }
  final sinceReq = (req['since'] as Map?) ?? {};
  final same = '${req['epoch'] ?? ''}' == epoch;
  final rows = <String, List<Map<String, Object?>>>{};
  final since = <String, int>{};
  for (final t in ['patients', 'appts']) {
    final s0 = same ? ((sinceReq[t] as num?)?.toInt() ?? 0) : 0;
    final l = await db.query(t, where: 'upd > ?', whereArgs: [s0], orderBy: 'upd ASC', limit: 800);
    rows[t] = [for (final r in l) toWire(t, r)];
    since[t] = l.isEmpty ? s0 : (l.last['upd'] as int);
  }
  await db.update('devices', {'last_seen': nowMs()}, where: 'did=?', whereArgs: [did]);
  if (acks.isNotEmpty) refresh();
  final out = {
    'epoch': epoch,
    'acks': acks,
    'rows': rows,
    'since': since,
    'clinic': clinic.value,
    'doctor': doctor.value,
    'fee': defFee.value,
    'email': acc.first['email'],
    'salt': acc.first['salt'],
    'hash': acc.first['hash']
  };
  return send(200, ContentType.text, seal(key, jsonEncode(out)));
}

// ================= العميل (جهاز الممرض) =================
class LanRes {
  final int status;
  final String body;
  LanRes(this.status, this.body);
}

Future<LanRes> lanReq(String method, String ip, int port, String path, {String? body, Map<String, String>? headers, ContentType? type}) async {
  final cl = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    final uri = Uri.parse('http://$ip:$port$path');
    final rq = await (method == 'GET' ? cl.getUrl(uri) : cl.postUrl(uri)).timeout(const Duration(seconds: 6));
    for (final e in (headers ?? <String, String>{}).entries) {
      rq.headers.set(e.key, e.value);
    }
    if (body != null) {
      rq.headers.contentType = type ?? ContentType.text;
      rq.write(body);
    }
    final rs = await rq.close().timeout(const Duration(seconds: 30));
    return LanRes(rs.statusCode, await utf8.decoder.bind(rs).join());
  } finally {
    cl.close(force: true);
  }
}

Future<Map<String, String>?> pingHost(String ip, int port) async {
  try {
    final r = await lanReq('GET', ip, port, '/ping');
    final m = jsonDecode(r.body) as Map<String, dynamic>;
    if (m['app'] != 'clinic') return null;
    return {'ip': ip, 'port': '$port', 'hostId': '${m['hostId']}', 'name': '${m['name']}'};
  } catch (_) {
    return null;
  }
}

Future<List<Map<String, String>>> discoverHosts({int ms = 2200}) async {
  final found = <Map<String, String>>[];
  RawDatagramSocket? sock;
  try {
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    sock = s;
    s.broadcastEnabled = true;
    final targets = <String>{'255.255.255.255', '192.168.43.1', '192.168.137.1'};
    for (final ip in await localIps()) {
      final o = ip.split('.');
      if (o.length == 4) targets.add('${o[0]}.${o[1]}.${o[2]}.255');
    }
    s.listen((ev) {
      if (ev == RawSocketEvent.read) {
        final d = s.receive();
        if (d == null) return;
        final t = utf8.decode(d.data, allowMalformed: true).split('|');
        if (t.length >= 4 && t[0] == 'CLINIC!' && !found.any((f) => f['hostId'] == t[1] && f['ip'] == d.address.address)) {
          found.add({'hostId': t[1], 'port': t[2], 'name': t.sublist(3).join('|'), 'ip': d.address.address});
        }
      }
    });
    final msg = utf8.encode('CLINIC?');
    for (var i = 0; i < 2; i++) {
      for (final t in targets) {
        try {
          s.send(msg, InternetAddress(t), discPort);
        } catch (_) {}
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    await Future.delayed(Duration(milliseconds: ms));
  } catch (_) {
  } finally {
    sock?.close();
  }
  return found;
}

Future<String?> findHost() async {
  final p = await SharedPreferences.getInstance();
  final ip = p.getString('n_ip'), port = p.getInt('n_port') ?? lanPort, hid = p.getString('n_hostid') ?? '';
  if (ip != null) {
    final r = await pingHost(ip, port);
    if (r != null && r['hostId'] == hid) return ip;
  }
  for (final h in await discoverHosts()) {
    if (h['hostId'] == hid) {
      await p.setString('n_ip', h['ip']!);
      await p.setInt('n_port', int.tryParse(h['port'] ?? '') ?? lanPort);
      return h['ip'];
    }
  }
  return null;
}

Future<bool> applyWire(String t, Map<String, dynamic> m, List<String> finished) async {
  final uid = '${m['uid']}';
  final ex = await db.query(t, where: 'uid=?', whereArgs: [uid]);
  final srvRev = (m['rev'] as num?)?.toInt() ?? 0;
  if (ex.isNotEmpty && ex.first['dirty'] == 1) {
    final u = <String, Object?>{'rev': srvRev};
    if (t == 'appts' && (statusRank['${m['status']}'] ?? 0) > (statusRank['${ex.first['status']}'] ?? 0)) u['status'] = '${m['status']}';
    await db.update(t, u, where: 'uid=?', whereArgs: [uid]);
    return true;
  }
  if (ex.isNotEmpty && ((ex.first['rev'] as int?) ?? 0) == srvRev) return true;
  Map<String, Object?> v;
  if (t == 'patients') {
    v = {'name': m['name'], 'phone': m['phone'], 'age': m['age'], 'notes': m['notes']};
  } else {
    final pr = await db.query('patients', columns: ['id', 'name'], where: 'uid=?', whereArgs: [m['puid']]);
    if (pr.isEmpty) return false;
    v = {'pid': pr.first['id'], 'puid': m['puid'], 'dt': m['dt'], 'status': m['status'], 'reason': m['reason'], 'fee': (m['fee'] as num?)?.toDouble() ?? 0, 'paid': m['paid'] == 1 ? 1 : 0};
    if (ex.isNotEmpty && m['status'] == 'انتهى' && ex.first['status'] != 'انتهى' && m['del'] != 1 && '${m['dt']}'.startsWith(day(DateTime.now()))) {
      finished.add('${pr.first['name']}');
    }
  }
  v = {...v, 'del': m['del'] == 1 ? 1 : 0, 'rev': srvRev, 'upd': (m['upd'] as num?)?.toInt() ?? nowMs(), 'dirty': 0};
  if (ex.isEmpty) {
    await db.insert(t, {...v, 'uid': uid});
  } else {
    await db.update(t, v, where: 'uid=?', whereArgs: [uid]);
  }
  return true;
}

Future<void> resetDevice(String msg) async {
  await wipeData();
  final p = await SharedPreferences.getInstance();
  for (final k in ['device_role', 'n_did', 'n_key', 'n_ip', 'n_port', 'n_hostid', 'acct_email', 'acct_salt', 'acct_hash']) {
    await p.remove(k);
  }
  nDid = '';
  nKey = '';
  authNotice.value = msg;
  unlocked.value = false;
  devRole.value = null;
}

final authNotice = ValueNotifier<String>('');

Future<void> syncNow() async {
  if (isHost || syncing || nKey.isEmpty) return;
  syncing = true;
  try {
    final p = await SharedPreferences.getInstance();
    final ip = await findHost();
    if (ip == null) {
      final n = await pendingCount();
      syncMsg.value = 'جهاز الطبيب غير متاح الآن — تعمل محليًا${n > 0 ? ' (بانتظار الإرسال: $n)' : ''} وتتم المزامنة عند الاتصال';
      return;
    }
    final port = p.getInt('n_port') ?? lanPort;
    final changes = <String, Object?>{};
    final sentUpd = <String, int>{};
    for (final t in ['patients', 'appts']) {
      final rows = await db.query(t, where: 'dirty=1', orderBy: 'upd ASC', limit: 300);
      for (final r in rows) {
        sentUpd['$t|${r['uid']}'] = (r['upd'] as int?) ?? 0;
      }
      changes[t] = [for (final r in rows) toWire(t, r)];
    }
    final req = {
      'epoch': p.getString('n_epoch') ?? '',
      'since': {'patients': p.getInt('lan_since_patients') ?? 0, 'appts': p.getInt('lan_since_appts') ?? 0},
      'changes': changes
    };
    final key = utf8.encode(nKey);
    final res = await lanReq('POST', ip, port, '/sync', body: seal(key, jsonEncode(req)), headers: {'x-dev': nDid});
    if (res.status == 403) {
      await resetDevice('تم إيقاف هذا الجهاز أو حساب الممرض من جهاز الطبيب');
      return;
    }
    if (res.status == 401) {
      syncMsg.value = 'انتهى الربط مع جهاز الطبيب — اطلب كود ربط جديدًا (الإعدادات ← فصل الجهاز ثم ربط من جديد)';
      return;
    }
    if (res.status != 200) throw 'HTTP ${res.status}';
    final plain = openSealed(key, res.body);
    if (plain == null) throw 'رد غير صالح من جهاز الطبيب';
    final m = jsonDecode(plain) as Map<String, dynamic>;
    for (final a in (m['acks'] as List)) {
      final t = '${a['t']}', uid = '${a['uid']}';
      await db.rawUpdate('UPDATE $t SET rev=?, dirty=CASE WHEN upd=? THEN 0 ELSE 1 END WHERE uid=?', [a['rev'], sentUpd['$t|$uid'] ?? -1, uid]);
    }
    final finished = <String>[];
    var changed = (m['acks'] as List).isNotEmpty;
    final rows = m['rows'] as Map<String, dynamic>;
    final since = m['since'] as Map<String, dynamic>;
    for (final t in ['patients', 'appts']) {
      var blocked = false;
      for (final r in (rows[t] as List)) {
        if (!await applyWire(t, r as Map<String, dynamic>, finished)) blocked = true;
        changed = true;
      }
      if (!blocked) await p.setInt('lan_since_$t', (since[t] as num).toInt());
    }
    await p.setString('n_epoch', '${m['epoch']}');
    clinic.value = '${m['clinic']}';
    doctor.value = '${m['doctor']}';
    defFee.value = (m['fee'] as num?)?.toDouble() ?? 0;
    await p.setString('clinic_name', clinic.value);
    await p.setString('doctor_name', doctor.value);
    await p.setDouble('def_fee', defFee.value);
    await p.setString('acct_salt', '${m['salt']}');
    await p.setString('acct_hash', '${m['hash']}');
    final pend = await pendingCount();
    syncMsg.value = 'آخر مزامنة مع جهاز الطبيب: ${DateFormat('HH:mm:ss').format(DateTime.now())}${pend > 0 ? ' • بانتظار الإرسال: $pend' : ''}';
    if (changed) refresh();
    if (finished.isNotEmpty) {
      final c = navKey.currentContext;
      if (c != null && c.mounted) await callNext(c, finished: finished.last);
    }
  } catch (e) {
    final s = '$e';
    syncMsg.value = (s.contains('SocketException') || s.contains('ClientException') || s.contains('TimeoutException'))
        ? 'جهاز الطبيب غير متاح الآن — تعمل محليًا وتتم المزامنة عند الاتصال'
        : 'تعذرت المزامنة: $s';
  } finally {
    syncing = false;
  }
}


// ================= شاشات الإعداد والدخول =================
class AuthGate extends StatefulWidget {
  const AuthGate({super.key});
  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  bool ready = false;
  @override
  void initState() {
    super.initState();
    init();
  }

  Future<void> init() async {
    final p = await SharedPreferences.getInstance();
    final dr = p.getString('device_role');
    hostId = p.getString('host_id') ?? '';
    epoch = p.getString('epoch') ?? '';
    nDid = p.getString('n_did') ?? '';
    nKey = p.getString('n_key') ?? '';
    if (dr == 'doctor') {
      role.value = 'doctor';
      startHost();
    } else if (dr == 'nurse') {
      role.value = 'nurse';
    }
    devRole.value = dr;
    if (mounted) setState(() => ready = true);
  }

  @override
  Widget build(BuildContext c) {
    if (!ready) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    return ValueListenableBuilder<String?>(
        valueListenable: devRole,
        builder: (_, dr, __) => dr == null ? const SetupPage() : ValueListenableBuilder<bool>(valueListenable: unlocked, builder: (_, u, __) => u ? const Home() : const UnlockPage()));
  }
}

class SetupPage extends StatelessWidget {
  const SetupPage({super.key});
  @override
  Widget build(BuildContext c) => Scaffold(
      body: SafeArea(
          child: Center(
              child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 440),
                      child: Column(children: [
                        const Icon(Icons.local_hospital, size: 56, color: Colors.teal),
                        const SizedBox(height: 6),
                        const Text('العيادة الذكية', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        const Text('اختر دور هذا الجهاز', style: TextStyle(color: Colors.black54)),
                        ValueListenableBuilder<String>(
                            valueListenable: authNotice,
                            builder: (_, n, __) => n.isEmpty ? const SizedBox() : Padding(padding: const EdgeInsets.only(top: 10), child: Text(n, style: const TextStyle(color: Colors.deepOrange)))),
                        const SizedBox(height: 18),
                        SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(icon: const Icon(Icons.medical_services), label: const Text('أنا الطبيب — إعداد جهاز جديد'), onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const DoctorSetupPage())))),
                        const SizedBox(height: 10),
                        SizedBox(
                            width: double.infinity,
                            child: FilledButton.tonalIcon(icon: const Icon(Icons.link), label: const Text('أنا الممرض — الربط بجهاز الطبيب'), onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => const NursePairPage())))),
                        const SizedBox(height: 10),
                        SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(icon: const Icon(Icons.restore), label: const Text('استعادة من نسخة احتياطية (الطبيب)'), onPressed: () => importBackupFlow(c))),
                      ]))))));
}

class DoctorSetupPage extends StatefulWidget {
  const DoctorSetupPage({super.key});
  @override
  State<DoctorSetupPage> createState() => _DocSetupState();
}

class _DocSetupState extends State<DoctorSetupPage> {
  final email = TextEditingController(), pw = TextEditingController(), pw2 = TextEditingController(), clinicC = TextEditingController(), docC = TextEditingController(), bpw = TextEditingController();
  String err = '';
  bool busy = false;

  Future<void> create() async {
    final e = email.text.trim().toLowerCase();
    if (!e.contains('@') || !e.contains('.')) return setState(() => err = 'اكتب بريدًا إلكترونيًا صحيحًا');
    if (pw.text.length < 6) return setState(() => err = 'كلمة المرور 6 أحرف على الأقل');
    if (pw.text != pw2.text) return setState(() => err = 'كلمتا المرور غير متطابقتين');
    if (clinicC.text.trim().isEmpty) return setState(() => err = 'اكتب اسم العيادة');
    if (bpw.text.length < 6) return setState(() => err = 'كلمة سر النسخ الاحتياطي 6 أحرف على الأقل');
    setState(() {
      busy = true;
      err = '';
    });
    try {
      final p = await SharedPreferences.getInstance();
      final salt = rnd(8);
      await db.delete('accounts');
      await db.delete('devices');
      await db.insert('accounts', {'email': e, 'role': 'doctor', 'salt': salt, 'hash': accHash(preHash(e, pw.text), salt), 'active': 1, 'created': nowMs()});
      final rec = rndCode(12);
      hostId = rnd(6);
      epoch = rnd(6);
      final bs = rnd(8);
      await p.setString('host_id', hostId);
      await p.setString('epoch', epoch);
      await p.setString('device_role', 'doctor');
      await p.setString('clinic_name', clinicC.text.trim());
      await p.setString('doctor_name', docC.text.trim());
      await p.setString('recovery_hash', hex(pbkdf2(rec, 'clinic-rec', 4000)));
      await p.setString('bk_salt', bs);
      await p.setString('bk_key', hex(pbkdf2(bpw.text, bs, 15000)));
      clinic.value = clinicC.text.trim();
      doctor.value = docC.text.trim();
      role.value = 'doctor';
      if (!mounted) return;
      await showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
                title: const Text('كود استرداد كلمة المرور'),
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  SelectableText('${rec.substring(0, 4)}-${rec.substring(4, 8)}-${rec.substring(8)}', style: const TextStyle(fontSize: 26, letterSpacing: 2, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 10),
                  const Text('احفظه في مكان آمن (ورقة أو صورة). هو الطريقة الوحيدة لاستعادة حسابك لو نسيت كلمة المرور، ولن يظهر مرة أخرى.'),
                ]),
                actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('حفظته'))],
              ));
      startHost();
      devRole.value = 'doctor';
      unlocked.value = true;
      if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
    } catch (ex) {
      if (mounted) setState(() => err = 'تعذر الإعداد: $ex');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      appBar: AppBar(title: const Text('إعداد جهاز الطبيب')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('هذا الجهاز سيكون المخزن الرئيسي لبيانات عيادتك، ولا تُرفع البيانات لأي سيرفر.'),
        const SizedBox(height: 12),
        TextField(controller: email, keyboardType: TextInputType.emailAddress, textDirection: ui.TextDirection.ltr, decoration: const InputDecoration(labelText: 'بريد الطبيب الإلكتروني (اسم الدخول)', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: pw, obscureText: true, decoration: const InputDecoration(labelText: 'كلمة المرور', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: pw2, obscureText: true, decoration: const InputDecoration(labelText: 'تأكيد كلمة المرور', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: clinicC, decoration: const InputDecoration(labelText: 'اسم العيادة', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: docC, decoration: const InputDecoration(labelText: 'اسم الطبيب', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: bpw, obscureText: true, decoration: const InputDecoration(labelText: 'كلمة سر النسخ الاحتياطي (احفظها)', helperText: 'بدونها لا يمكن فتح ملفات النسخ الاحتياطي', border: OutlineInputBorder())),
        if (err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(err, style: const TextStyle(color: Colors.red, fontWeight: FontWeight.bold))),
        const SizedBox(height: 14),
        FilledButton(onPressed: busy ? null : create, child: Text(busy ? 'جارٍ الإعداد...' : 'إنشاء الحساب')),
      ]));
}

class NursePairPage extends StatefulWidget {
  const NursePairPage({super.key});
  @override
  State<NursePairPage> createState() => _NursePairState();
}

class _NursePairState extends State<NursePairPage> {
  final email = TextEditingController(), pw = TextEditingController(), codeC = TextEditingController(), ipC = TextEditingController();
  String err = '', info = '';
  bool busy = false;

  Future<void> pair() async {
    final e = email.text.trim().toLowerCase();
    final code = codeC.text.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (!e.contains('@') || pw.text.isEmpty || code.length < 8) return setState(() => err = 'اكتب البريد وكلمة المرور وكود الربط');
    setState(() {
      busy = true;
      err = '';
      info = 'جارٍ البحث عن جهاز الطبيب على الشبكة...';
    });
    try {
      final hosts = <Map<String, String>>[];
      final manual = ipC.text.trim();
      if (manual.isNotEmpty) {
        final r = await pingHost(manual, lanPort);
        if (r != null) hosts.add(r);
      } else {
        hosts.addAll(await discoverHosts());
      }
      if (hosts.isEmpty) {
        setState(() {
          err = 'لم يتم العثور على جهاز الطبيب. تأكد أن الجهازين على نفس شبكة الواي فاي وأن تطبيق الطبيب مفتوح، أو اكتب عنوان جهاز الطبيب يدويًا.';
          info = '';
        });
        return;
      }
      var lastErr = 'تعذر الربط';
      for (final h in hosts) {
        final res = await lanReq('POST', h['ip']!, int.tryParse(h['port'] ?? '') ?? lanPort, '/pair', body: jsonEncode({'code': code, 'email': e, 'pre': preHash(e, pw.text)}), type: ContentType.json);
        if (res.status == 200) {
          final plain = openSealed(pbkdf2(code, 'clinic-pair|${h['hostId']}', 2000), '${(jsonDecode(res.body) as Map)['sealed']}');
          if (plain == null) {
            lastErr = 'تعذر فك تشفير رد الطبيب';
            continue;
          }
          final m = jsonDecode(plain) as Map<String, dynamic>;
          await wipeData();
          final p = await SharedPreferences.getInstance();
          await p.setString('device_role', 'nurse');
          await p.setString('n_did', '${m['did']}');
          await p.setString('n_key', '${m['key']}');
          await p.setString('n_ip', h['ip']!);
          await p.setInt('n_port', int.tryParse(h['port'] ?? '') ?? lanPort);
          await p.setString('n_hostid', '${m['hostId']}');
          await p.setString('n_epoch', '${m['epoch']}');
          await p.setString('acct_email', '${m['email']}');
          await p.setString('acct_salt', '${m['salt']}');
          await p.setString('acct_hash', '${m['hash']}');
          await p.setString('clinic_name', '${m['clinic']}');
          await p.setString('doctor_name', '${m['doctor']}');
          await p.setDouble('def_fee', (m['fee'] as num?)?.toDouble() ?? 0);
          clinic.value = '${m['clinic']}';
          doctor.value = '${m['doctor']}';
          defFee.value = (m['fee'] as num?)?.toDouble() ?? 0;
          nDid = '${m['did']}';
          nKey = '${m['key']}';
          role.value = 'nurse';
          devRole.value = 'nurse';
          unlocked.value = true;
          syncNow();
          if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
          return;
        }
        try {
          lastErr = '${(jsonDecode(res.body) as Map)['err']}';
        } catch (_) {}
      }
      setState(() {
        err = lastErr;
        info = '';
      });
    } catch (ex) {
      if (mounted) {
        setState(() {
          err = arErr('$ex');
          info = '';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      appBar: AppBar(title: const Text('ربط جهاز الممرض')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('اطلب من الطبيب: الإعدادات ← الممرضون ← (إنشاء حسابك ثم «كود ربط جهاز»). الجهازان لازم يكونان على نفس شبكة الواي فاي.'),
        const SizedBox(height: 12),
        TextField(controller: email, keyboardType: TextInputType.emailAddress, textDirection: ui.TextDirection.ltr, decoration: const InputDecoration(labelText: 'بريدك الإلكتروني (الذي سجله الطبيب)', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: pw, obscureText: true, decoration: const InputDecoration(labelText: 'كلمة المرور', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: codeC, textCapitalization: TextCapitalization.characters, textDirection: ui.TextDirection.ltr, decoration: const InputDecoration(labelText: 'كود الربط (من جهاز الطبيب)', border: OutlineInputBorder())),
        const SizedBox(height: 10),
        TextField(controller: ipC, keyboardType: TextInputType.number, textDirection: ui.TextDirection.ltr, decoration: const InputDecoration(labelText: 'عنوان جهاز الطبيب (اختياري، مثل 192.168.1.20)', border: OutlineInputBorder())),
        if (err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(err, style: const TextStyle(color: Colors.red, fontWeight: FontWeight.bold))),
        if (info.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(info, style: const TextStyle(color: Colors.teal))),
        const SizedBox(height: 14),
        FilledButton(onPressed: busy ? null : pair, child: Text(busy ? 'جارٍ الربط...' : 'ربط الجهاز')),
        const SizedBox(height: 8),
        const Text('تنبيه: سيتم استبدال بيانات هذا الجهاز ببيانات عيادة الطبيب.', style: TextStyle(fontSize: 12, color: Colors.black54)),
      ]));
}

class UnlockPage extends StatefulWidget {
  const UnlockPage({super.key});
  @override
  State<UnlockPage> createState() => _UnlockState();
}

class _UnlockState extends State<UnlockPage> {
  final pw = TextEditingController();
  String email = '', err = '';
  bool hide = true, busy = false;
  int fails = 0;
  DateTime? until;

  @override
  void initState() {
    super.initState();
    accountEmail().then((e) {
      if (mounted) setState(() => email = e);
    });
  }

  Future<void> go() async {
    if (until != null && DateTime.now().isBefore(until!)) {
      return setState(() => err = 'محاولات كثيرة خاطئة، انتظر ${until!.difference(DateTime.now()).inSeconds} ثانية');
    }
    setState(() {
      busy = true;
      err = '';
    });
    final ok = await verifyPassword(pw.text);
    if (!mounted) return;
    if (ok) {
      fails = 0;
      unlocked.value = true;
    } else {
      fails++;
      if (fails >= 5) {
        until = DateTime.now().add(const Duration(seconds: 30));
        fails = 0;
      }
      pw.clear();
      setState(() {
        busy = false;
        err = 'كلمة المرور غير صحيحة';
      });
    }
  }

  Future<void> forgot() async {
    if (!isHost) {
      toast(context, 'اطلب من الطبيب إعادة تعيين كلمة مرورك: الإعدادات ← الممرضون');
      return;
    }
    final v = await form(context, 'استعادة كلمة المرور', ['كود الاسترداد', 'كلمة المرور الجديدة']);
    if (v == null || !mounted) return;
    final p = await SharedPreferences.getInstance();
    final code = v[0].toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (hex(pbkdf2(code, 'clinic-rec', 4000)) != (p.getString('recovery_hash') ?? '') || v[1].length < 6) {
      return toast(context, 'كود الاسترداد غير صحيح أو كلمة المرور أقل من 6 أحرف');
    }
    final a = await db.query('accounts', where: "role='doctor'", limit: 1);
    final salt = rnd(8);
    await db.update('accounts', {'salt': salt, 'hash': accHash(preHash('${a.first['email']}', v[1]), salt)}, where: 'id=?', whereArgs: [a.first['id']]);
    if (mounted) toast(context, 'تم تغيير كلمة المرور، سجّل الدخول بها');
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      body: SafeArea(
          child: Center(
              child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: Column(children: [
                        const Icon(Icons.lock, size: 56),
                        const SizedBox(height: 8),
                        Text(isHost ? 'دخول الطبيب' : 'دخول الممرض', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text(email, textDirection: ui.TextDirection.ltr, style: const TextStyle(color: Colors.black54)),
                        ValueListenableBuilder<String>(
                            valueListenable: authNotice,
                            builder: (_, n, __) => n.isEmpty ? const SizedBox() : Padding(padding: const EdgeInsets.only(top: 8), child: Text(n, style: const TextStyle(color: Colors.deepOrange)))),
                        const SizedBox(height: 14),
                        TextField(
                            controller: pw,
                            obscureText: hide,
                            onSubmitted: (_) => go(),
                            decoration: InputDecoration(labelText: 'كلمة المرور', border: const OutlineInputBorder(), suffixIcon: IconButton(icon: Icon(hide ? Icons.visibility : Icons.visibility_off), onPressed: () => setState(() => hide = !hide)))),
                        if (err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(err, style: const TextStyle(color: Colors.red))),
                        const SizedBox(height: 12),
                        SizedBox(width: double.infinity, child: FilledButton(onPressed: busy ? null : go, child: const Text('دخول'))),
                        TextButton(onPressed: forgot, child: const Text('نسيت كلمة المرور؟')),
                      ]))))));
}

// ================= الممرضون وربط الأجهزة (جهاز الطبيب) =================
class NursesPage extends StatefulWidget {
  const NursesPage({super.key});
  @override
  State<NursesPage> createState() => _NursesState();
}

class _NursesState extends State<NursesPage> {
  Future<List<DbRow>> load() => db.rawQuery("SELECT a.*, (SELECT COUNT(*) FROM devices d WHERE d.account_id=a.id AND d.revoked=0) AS devs, (SELECT MAX(last_seen) FROM devices d WHERE d.account_id=a.id) AS seen FROM accounts a WHERE a.role='nurse' ORDER BY a.id");

  Future<void> addNurse() async {
    final v = await form(context, 'إضافة ممرض', ['البريد الإلكتروني للممرض', 'كلمة المرور']);
    if (v == null) return;
    final e = v[0].trim().toLowerCase();
    if (!e.contains('@') || v[1].length < 6) return toast(context, 'بريد غير صحيح أو كلمة مرور أقل من 6 أحرف');
    try {
      final salt = rnd(8);
      await db.insert('accounts', {'email': e, 'role': 'nurse', 'salt': salt, 'hash': accHash(preHash(e, v[1]), salt), 'active': 1, 'created': nowMs()});
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) toast(context, 'هذا البريد مسجّل بالفعل');
    }
  }

  Future<void> pairCode(DbRow a) async {
    final code = rndCode(10);
    pairCodes[code] = {'acc': a['id'] as int, 'exp': nowMs() + 600000};
    final ips = await localIps();
    if (!mounted) return;
    await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text('ربط جهاز: ${a['email']}'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                SelectableText('${code.substring(0, 5)}-${code.substring(5)}', style: const TextStyle(fontSize: 28, letterSpacing: 3, fontWeight: FontWeight.bold)),
                const SizedBox(height: 10),
                const Text('صالح 10 دقائق ولاستخدام واحد.\nعلى جهاز الممرض: «أنا الممرض»، ثم اكتب بريده وكلمة مروره وهذا الكود.'),
                const SizedBox(height: 8),
                Text('عنوان هذا الجهاز: ${ips.isEmpty ? 'لا توجد شبكة واي فاي' : ips.map((e) => '$e:$lanPort').join(' / ')}', style: const TextStyle(fontSize: 12)),
              ]),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إغلاق'))],
            ));
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      appBar: AppBar(title: const Text('الممرضون وربط الأجهزة')),
      floatingActionButton: FloatingActionButton.extended(onPressed: addNurse, icon: const Icon(Icons.person_add), label: const Text('إضافة ممرض')),
      body: FutureBuilder<List<DbRow>>(
          future: load(),
          builder: (_, s) {
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final l = s.data!;
            if (l.isEmpty) return const Center(child: Padding(padding: EdgeInsets.all(20), child: Text('لا يوجد ممرضون بعد. اضغط «إضافة ممرض» ثم «كود ربط جهاز».', textAlign: TextAlign.center)));
            return ListView(children: [
              for (final a in l)
                Card(
                    child: ListTile(
                  leading: Icon(a['active'] == 1 ? Icons.person : Icons.person_off, color: a['active'] == 1 ? Colors.teal : Colors.grey),
                  title: Text('${a['email']}', textDirection: ui.TextDirection.ltr),
                  subtitle: Text('أجهزة مربوطة: ${a['devs']}${a['seen'] == null ? '' : ' • آخر اتصال: ${DateFormat('MM-dd HH:mm').format(DateTime.fromMillisecondsSinceEpoch(a['seen'] as int))}'}${a['active'] == 1 ? '' : ' • موقوف'}'),
                  trailing: PopupMenuButton<String>(
                      onSelected: (v) async {
                        final id = a['id'] as int;
                        if (v == 'code') await pairCode(a);
                        if (v == 'pw') {
                          final r = await form(context, 'كلمة مرور جديدة', ['كلمة المرور الجديدة']);
                          if (r != null && r[0].length >= 6) {
                            final salt = rnd(8);
                            await db.update('accounts', {'salt': salt, 'hash': accHash(preHash('${a['email']}', r[0]), salt)}, where: 'id=?', whereArgs: [id]);
                            if (mounted) toast(context, 'تم تغيير كلمة المرور، تصل للممرض عند أول مزامنة');
                          }
                        }
                        if (v == 'toggle') {
                          await db.update('accounts', {'active': a['active'] == 1 ? 0 : 1}, where: 'id=?', whereArgs: [id]);
                        }
                        if (v == 'del' && await confirm(context, 'حذف حساب الممرض وفصل أجهزته؟ سيُمسح محليًا من هاتفه عند أول اتصال.')) {
                          await db.delete('devices', where: 'account_id=?', whereArgs: [id]);
                          await db.delete('accounts', where: 'id=?', whereArgs: [id]);
                        }
                        if (mounted) setState(() {});
                      },
                      itemBuilder: (_) => [
                            const PopupMenuItem(value: 'code', child: Text('كود ربط جهاز جديد')),
                            const PopupMenuItem(value: 'pw', child: Text('تغيير كلمة المرور')),
                            PopupMenuItem(value: 'toggle', child: Text(a['active'] == 1 ? 'إيقاف الحساب' : 'تفعيل الحساب')),
                            const PopupMenuItem(value: 'del', child: Text('حذف')),
                          ]),
                ))
            ]);
          }));
}


// ================= النسخ الاحتياطي والتصدير والاستيراد (جهاز الطبيب) =================
const dbSchemaV = 6;
const bkTables = ['patients', 'appts', 'records', 'accounts', 'devices', 'msgs'];

Future<String> backupDir() async {
  final d = Directory('${await getDatabasesPath()}/backups');
  if (!await d.exists()) await d.create(recursive: true);
  return d.path;
}

Future<List<File>> backupFiles() async {
  final l = (await Directory(await backupDir()).list().toList()).whereType<File>().toList();
  l.sort((a, b) => a.path.compareTo(b.path));
  return l;
}

Future<String?> buildBackup() async {
  final p = await SharedPreferences.getInstance();
  final salt = p.getString('bk_salt'), keyHex = p.getString('bk_key');
  if (salt == null || keyHex == null) return null;
  final tables = <String, Object?>{};
  for (final t in bkTables) {
    tables[t] = await db.query(t);
  }
  final prefs = <String, Object?>{};
  for (final k in ['clinic_name', 'doctor_name', 'def_fee', 'host_id', 'pharmacy_name', 'pharmacy_phone', 'signature_png', 'recovery_hash']) {
    prefs[k] = p.get(k);
  }
  final plain = jsonEncode({'v': 1, 'dbv': dbSchemaV, 'created': DateTime.now().toIso8601String(), 'tables': tables, 'prefs': prefs});
  return jsonEncode({'clinicbak': 1, 'salt': salt, 'data': seal(utf8.encode(keyHex), plain)});
}

Future<File?> saveLocalBackup() async {
  final txt = await buildBackup();
  if (txt == null) return null;
  final f = File('${await backupDir()}/clinic_backup_${DateFormat('yyyyMMdd_HHmm').format(DateTime.now())}.clinicbak');
  await f.writeAsString(txt);
  final files = await backupFiles();
  while (files.length > 7) {
    await files.removeAt(0).delete();
  }
  await (await SharedPreferences.getInstance()).setInt('bk_last', nowMs());
  return f;
}

Future<String?> uploadWebDav(String name, String text) async {
  final p = await SharedPreferences.getInstance();
  var url = (p.getString('dav_url') ?? '').trim();
  if (url.isEmpty) return 'لم تُضبط السحابة';
  if (!url.endsWith('/')) url += '/';
  final auth = base64Encode(utf8.encode('${p.getString('dav_user') ?? ''}:${p.getString('dav_pass') ?? ''}'));
  try {
    for (final n in [name, 'clinic_backup_latest.clinicbak']) {
      final r = await http.put(Uri.parse('$url$n'), headers: {'Authorization': 'Basic $auth', 'Content-Type': 'application/octet-stream'}, body: text).timeout(const Duration(seconds: 90));
      if (r.statusCode >= 300) return 'رفض السيرفر (${r.statusCode})';
    }
    return null;
  } catch (e) {
    return arErr('$e');
  }
}

/// نسخة يومية محلية (آخر 7) + رفع يومي للسحابة الخاصة بالطبيب إن كانت مضبوطة
Future<void> autoBackup() async {
  if (!isHost) return;
  final p = await SharedPreferences.getInstance();
  if (p.getString('bk_key') == null) return;
  if (nowMs() - (p.getInt('bk_last') ?? 0) > 20 * 3600 * 1000) await saveLocalBackup();
  final today = day(DateTime.now());
  if ((p.getString('dav_url') ?? '').isNotEmpty && p.getString('bk_cloud_day') != today) {
    final files = await backupFiles();
    if (files.isEmpty) return;
    final f = files.last;
    final err = await uploadWebDav(f.uri.pathSegments.last, await f.readAsString());
    if (err == null) {
      await p.setString('bk_cloud_day', today);
      await p.setInt('bk_cloud_last', nowMs());
      await p.setString('bk_cloud_msg', 'تم الرفع');
    } else {
      await p.setString('bk_cloud_msg', err);
    }
  }
}

Future<void> shareBackup(BuildContext c) async {
  final f = await saveLocalBackup();
  if (f == null) {
    if (c.mounted) toast(c, 'اضبط كلمة سر النسخ الاحتياطي أولًا');
    return;
  }
  final tmp = File('${Directory.systemTemp.path}/${f.uri.pathSegments.last}');
  await f.copy(tmp.path);
  await Share.shareXFiles([XFile(tmp.path)]);
}

Future<String?> restoreBackup(String text, String password) async {
  try {
    final o = jsonDecode(text) as Map<String, dynamic>;
    if (o['clinicbak'] != 1) return 'الملف ليس نسخة احتياطية للعيادة';
    final salt = '${o['salt']}';
    final keyHex = hex(pbkdf2(password, salt, 15000));
    final plain = openSealed(utf8.encode(keyHex), '${o['data']}');
    if (plain == null) return 'كلمة السر خاطئة أو الملف تالف';
    final m = jsonDecode(plain) as Map<String, dynamic>;
    if (((m['dbv'] as num?)?.toInt() ?? 0) > dbSchemaV) return 'النسخة أحدث من هذا التطبيق، حدّث التطبيق أولًا';
    final tables = m['tables'] as Map<String, dynamic>;
    await db.transaction((txn) async {
      for (final t in bkTables) {
        await txn.delete(t);
        for (final r in ((tables[t] as List?) ?? [])) {
          await txn.insert(t, Map<String, Object?>.from(r as Map));
        }
      }
    });
    final p = await SharedPreferences.getInstance();
    for (final e in (m['prefs'] as Map<String, dynamic>).entries) {
      final v = e.value;
      if (v == null) continue;
      if (e.key == 'def_fee') {
        await p.setDouble('def_fee', (v as num).toDouble());
      } else if (v is String) {
        await p.setString(e.key, v);
      }
    }
    await p.setString('bk_salt', salt);
    await p.setString('bk_key', keyHex);
    epoch = rnd(6);
    await p.setString('epoch', epoch);
    hostId = p.getString('host_id') ?? rnd(6);
    await p.setString('host_id', hostId);
    await p.setString('device_role', 'doctor');
    clinic.value = p.getString('clinic_name') ?? 'العيادة';
    doctor.value = p.getString('doctor_name') ?? '';
    defFee.value = p.getDouble('def_fee') ?? 0;
    role.value = 'doctor';
    devRole.value = 'doctor';
    unlocked.value = false;
    startHost();
    refresh();
    return null;
  } catch (e) {
    return 'تعذرت الاستعادة: $e';
  }
}

Future<void> importBackupFlow(BuildContext c) async {
  final r = await FilePicker.platform.pickFiles();
  final path = r?.files.single.path;
  if (path == null || !c.mounted) return;
  final v = await form(c, 'استيراد نسخة احتياطية', ['كلمة سر النسخ الاحتياطي']);
  if (v == null || !c.mounted) return;
  if (!await confirm(c, 'سيتم استبدال كل بيانات هذا الجهاز بمحتوى النسخة الاحتياطية. متابعة؟')) return;
  final err = await restoreBackup(await File(path).readAsString(), v[0]);
  if (!c.mounted) return;
  if (err != null) {
    toast(c, err);
  } else {
    Navigator.of(c).popUntil((r) => r.isFirst);
    toast(c, 'تمت الاستعادة، سجّل الدخول بحساب الطبيب');
  }
}

class BackupPage extends StatefulWidget {
  const BackupPage({super.key});
  @override
  State<BackupPage> createState() => _BackupState();
}

class _BackupState extends State<BackupPage> {
  Future<Map<String, String>> status() async {
    final p = await SharedPreferences.getInstance();
    String t(int? ms) => ms == null || ms == 0 ? 'لم يحدث بعد' : DateFormat('yyyy-MM-dd HH:mm').format(DateTime.fromMillisecondsSinceEpoch(ms));
    return {
      'local': t(p.getInt('bk_last')),
      'count': '${(await backupFiles()).length}',
      'cloud': (p.getString('dav_url') ?? '').isEmpty ? 'غير مضبوطة' : '${t(p.getInt('bk_cloud_last'))} — ${p.getString('bk_cloud_msg') ?? ''}',
      'hasKey': p.getString('bk_key') == null ? '0' : '1',
    };
  }

  @override
  Widget build(BuildContext c) => Scaffold(
      appBar: AppBar(title: const Text('النسخ الاحتياطي والتصدير')),
      body: FutureBuilder<Map<String, String>>(
          future: status(),
          builder: (_, s) {
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final m = s.data!;
            return ListView(children: [
              if (m['hasKey'] == '0') const ListTile(leading: Icon(Icons.warning, color: Colors.orange), title: Text('لم تُضبط كلمة سر النسخ الاحتياطي بعد')),
              ListTile(leading: const Icon(Icons.history), title: const Text('آخر نسخة محلية'), subtitle: Text('${m['local']} • عدد النسخ المحفوظة على الجهاز: ${m['count']} (آخر 7 أيام)')),
              ListTile(leading: const Icon(Icons.cloud_done), title: const Text('آخر رفع للسحابة الخاصة'), subtitle: Text('${m['cloud']}')),
              const Divider(),
              ListTile(
                  leading: const Icon(Icons.backup),
                  title: const Text('نسخ احتياطي الآن'),
                  onTap: () async {
                    final f = await saveLocalBackup();
                    if (c.mounted) toast(c, f == null ? 'اضبط كلمة سر النسخ الاحتياطي أولًا' : 'تم حفظ النسخة على الجهاز');
                    setState(() {});
                  }),
              ListTile(leading: const Icon(Icons.ios_share), title: const Text('تصدير ومشاركة ملف النسخة'), subtitle: const Text('أرسلها لـ Google Drive أو واتساب أو بريدك أو فلاشة'), onTap: () => shareBackup(c)),
              ListTile(leading: const Icon(Icons.file_download), title: const Text('استيراد نسخة احتياطية'), onTap: () => importBackupFlow(c)),
              const Divider(),
              ListTile(
                  leading: const Icon(Icons.cloud_upload),
                  title: const Text('إعداد السحابة الخاصة (WebDAV)'),
                  subtitle: const Text('Nextcloud وpCloud وBox وغيرها — رفع تلقائي يوميًا'),
                  onTap: () async {
                    final p = await SharedPreferences.getInstance();
                    if (!c.mounted) return;
                    final v = await form(c, 'السحابة الخاصة (WebDAV)', ['رابط المجلد (https://...)', 'اسم المستخدم', 'كلمة المرور أو مفتاح التطبيق'], init: [p.getString('dav_url') ?? '', p.getString('dav_user') ?? '', p.getString('dav_pass') ?? '']);
                    if (v == null) return;
                    await p.setString('dav_url', v[0].trim());
                    await p.setString('dav_user', v[1].trim());
                    await p.setString('dav_pass', v[2]);
                    await p.remove('bk_cloud_day');
                    autoBackup();
                    if (c.mounted) toast(c, 'تم الحفظ، سيبدأ الرفع تلقائيًا');
                    setState(() {});
                  }),
              ListTile(
                  leading: const Icon(Icons.cloud_sync),
                  title: const Text('رفع آخر نسخة للسحابة الآن'),
                  onTap: () async {
                    final p = await SharedPreferences.getInstance();
                    await p.remove('bk_cloud_day');
                    await saveLocalBackup();
                    await autoBackup();
                    if (c.mounted) toast(c, p.getString('bk_cloud_msg') ?? '');
                    setState(() {});
                  }),
              ListTile(
                  leading: const Icon(Icons.key),
                  title: const Text('تغيير كلمة سر النسخ الاحتياطي'),
                  subtitle: const Text('النسخ القديمة تبقى بكلمة سرها القديمة'),
                  onTap: () async {
                    final v = await form(c, 'كلمة سر جديدة', ['كلمة سر النسخ الاحتياطي الجديدة']);
                    if (v == null) return;
                    if (v[0].length < 6) return toast(c, 'كلمة السر 6 أحرف على الأقل');
                    final p = await SharedPreferences.getInstance();
                    final bs = rnd(8);
                    await p.setString('bk_salt', bs);
                    await p.setString('bk_key', hex(pbkdf2(v[0], bs, 15000)));
                    if (c.mounted) toast(c, 'تم التغيير');
                    setState(() {});
                  }),
            ]);
          }));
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
    final pu = await q('SELECT uid FROM patients WHERE id=?', [widget.p['id']]);
    final vals = {
      'pid': widget.p['id'],
      'puid': pu.first['uid'],
      'upd': nowMs(),
      'dirty': 1,
      'dt': date,
      'complaint': complaint.text.trim(),
      'diagnosis': diagnosis.text.trim(),
      'treatment': it.map((e) => e['n']).join('، '),
      'meds': jsonEncode({'items': it, 'notes': notes.text.trim()})
    };
    if (recId == null) {
      recId = await db.insert('records', {...vals, 'uid': newUid(), 'del': 0, 'rev': 0});
    } else {
      await db.update('records', vals, where: 'id=?', whereArgs: [recId]);
    }
    refresh();
    syncSoon();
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
