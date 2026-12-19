import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A2R PAD — دراع لعب بلايستيشن على الموبايل، بيبعت حالته UDP 47820 لـ A2R PC
// على نفس شبكة الواي فاي، والكمبيوتر بيعرّف دراع Xbox افتراضي تشوفه بيس.
// الربط من غير كود: طلب للكمبيوتر وموافقة مرة واحدة عليه، وبعدها التوكن
// بيتحفظ وبيتربط لوحده كل مرة.

const kPadPort = 47820;
const kDiscoverPort = 47801;
const kHttpPort = 47800;
const kVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0+1');
// قناة أصلية بسيطة (من غير مكتبات): FLAG_KEEP_SCREEN_ON + اهتزاز بأمبليتيود
const kNative = MethodChannel('a2r_pad/native');

// ملف لوج زي Home: خطوات الاكتشاف والربط والاتصال والأخطاء بتتكتب في
// a2r-pad.log (آخر ~256KB) ويتفتح ويتبعت من الإعدادات. من غير توكنات.
class PadLog {
  static final List<String> lines = [];
  static String? _path;
  static Future<void> _chain = Future.value();

  static Future<String> path() async {
    if (_path != null) return _path!;
    try {
      _path = await kNative.invokeMethod<String>('logPath');
    } catch (_) {}
    _path ??= '${Directory.systemTemp.path}/a2r-pad.log';
    return _path!;
  }

  static void log(String msg) {
    final now = DateTime.now();
    final ts = '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    final line = '$ts ${padLogSanitize(msg)}';
    lines.add(line);
    if (lines.length > 400) lines.removeRange(0, lines.length - 400);
    _chain = _chain.then((_) async {
      try {
        final f = File(await path());
        await f.parent.create(recursive: true);
        await f.writeAsString('$line\n', mode: FileMode.append, flush: true);
        if (await f.length() > 256 * 1024) {
          final txt = await f.readAsString();
          await f.writeAsString(txt.substring(txt.length - 128 * 1024));
        }
      } catch (_) {}
    });
  }

  static Future<String> readAll() async {
    await _chain;
    try {
      final f = File(await path());
      if (await f.exists()) return await f.readAsString();
    } catch (_) {}
    return lines.join('\n');
  }
}

void padLog(String msg) => PadLog.log(msg);

// ترتيب البتات — لازم يطابق PAD_BITS في pc_agent.py
const bSquare = 0, bCross = 1, bCircle = 2, bTriangle = 3;
const bL1 = 4, bR1 = 5, bL2 = 6, bR2 = 7;
const bSelect = 8, bStart = 9, bL3 = 10, bR3 = 11;
const bUp = 12, bDown = 13, bLeft = 14, bRight = 15, bPs = 16;

// أسماء الأزرار القابلة للتخصيص (الزرار اللي على الشاشة -> وظيفته)
const kBtnNames = <int, String>{
  bSquare: 'مربع □', bCross: 'إكس ✕', bCircle: 'دايرة ○', bTriangle: 'مثلث △',
  bL1: 'L1', bR1: 'R1', bL2: 'L2', bR2: 'R2',
  bSelect: 'SELECT', bStart: 'START', bL3: 'L3', bR3: 'R3',
  bUp: 'سهم فوق', bDown: 'سهم تحت', bLeft: 'سهم شمال', bRight: 'سهم يمين',
};

// === PURE START === (منطق صافي من غير Flutter — عليه اختبارات في _tests)
// منطق صافي (عليه اختبارات) — تبديل حقيقي: الوظيفة المطلوبة لو مستخدمة يتبدلوا
Map<int, int> remapSwap(Map<int, int> remap, int phys, int newFunc) {
  final out = Map<int, int>.from(remap);
  final oldFunc = out[phys] ?? phys;
  if (oldFunc == newFunc) return out;
  for (final k in out.keys.toList()) {
    if (k != phys && out[k] == newFunc) out[k] = oldFunc;
  }
  out[phys] = newFunc;
  return out;
}

int maskFrom(Set<int> heldPhys, Map<int, int> remap, Set<int> lockedPhys) {
  var m = 0;
  for (final phys in {...heldPhys, ...lockedPhys}) {
    m |= 1 << (remap[phys] ?? phys);
  }
  return m;
}

// حساسية العصاية: منطقة ميتة بتتشال وبيتعاد تدرّج الباقي، وبعدين منحنى حساسية
// (حساسية أعلى = يوصل للآخر بحركة أقل). sens من 0.5 لـ2، deadzone من 0 لـ0.3.
double shapeAxis(double v, double sens, double deadzone) {
  final dz = deadzone.clamp(0.0, 0.3).toDouble();
  final a = v.abs().clamp(0.0, 1.0).toDouble();
  if (a <= dz) return 0;
  final scaled = (a - dz) / (1 - dz);
  final s = sens.clamp(0.5, 2.0).toDouble();
  final curved = math.pow(scaled, 1 / s).toDouble();
  return (v < 0 ? -curved : curved).clamp(-1.0, 1.0).toDouble();
}

// شدة اهتزاز اللعبة من موتورين ViGEm (0..255) -> 0..1 (الكبير هو الأساس)
double rumbleIntensity(int large, int small) {
  final l = large.clamp(0, 255) / 255.0;
  final s = small.clamp(0, 255) / 255.0;
  return math.max(l, s * 0.7).clamp(0.0, 1.0).toDouble();
}

// بروفايل لعبة: تظبيط أزرار + قفل سرعة + حساسية، منفصل لكل بروفايل
class PadProfile {
  String name;
  Map<int, int> remap;
  bool lockR1, lockR2;
  double sens, deadzone;
  PadProfile(this.name,
      {Map<int, int>? remap,
      this.lockR1 = false,
      this.lockR2 = false,
      this.sens = 1.0,
      this.deadzone = 0.12})
      : remap = remap ?? {for (final b in kBtnNames.keys) b: b};

  Map<String, dynamic> toJson() => {
        'name': name,
        'remap': {for (final e in remap.entries) '${e.key}': e.value},
        'lockR1': lockR1,
        'lockR2': lockR2,
        'sens': sens,
        'deadzone': deadzone,
      };

  static PadProfile fromJson(Map<String, dynamic> d, String fallbackName) {
    Map<int, int> remap = {for (final b in kBtnNames.keys) b: b};
    try {
      final raw = d['remap'] as Map;
      remap = {
        for (final b in kBtnNames.keys)
          b: (raw['$b'] is int && kBtnNames.containsKey(raw['$b']))
              ? raw['$b'] as int
              : b
      };
      if (remap.values.toSet().length != remap.length) {
        remap = {for (final b in kBtnNames.keys) b: b};
      }
    } catch (_) {}
    double numOr(dynamic v, double def, double lo, double hi) =>
        v is num ? v.toDouble().clamp(lo, hi).toDouble() : def;
    final name = (d['name'] ?? '').toString().trim();
    return PadProfile(name.isEmpty ? fallbackName : name,
        remap: remap,
        lockR1: d['lockR1'] == true,
        lockR2: d['lockR2'] == true,
        sens: numOr(d['sens'], 1.0, 0.5, 2.0),
        deadzone: numOr(d['deadzone'], 0.12, 0.0, 0.3));
  }
}

List<PadProfile> defaultProfiles() => [
      PadProfile('بيس'),
      PadProfile('عام'),
      PadProfile('لعبة تانية'),
    ];

String encodeProfiles(List<PadProfile> profiles, int active) => jsonEncode({
      'active': active,
      'list': [for (final p in profiles) p.toJson()],
    });

// فك البروفايلات المحفوظة — أي بايظ يرجع للافتراضي من غير ما يوقع التطبيق
({List<PadProfile> profiles, int active}) decodeProfiles(String? raw) {
  try {
    final d = jsonDecode(raw ?? '') as Map<String, dynamic>;
    final list = (d['list'] as List)
        .whereType<Map>()
        .map((e) => PadProfile.fromJson(
            Map<String, dynamic>.from(e), 'بروفايل'))
        .take(6)
        .toList();
    if (list.isEmpty) throw const FormatException('empty');
    var active = d['active'] is int ? d['active'] as int : 0;
    if (active < 0 || active >= list.length) active = 0;
    return (profiles: list, active: active);
  } catch (_) {
    return (profiles: defaultProfiles(), active: 0);
  }
}
// ---- عجلة القيادة: ميل الموبايل (accelerometer) -> عصاية شمال أفقي ----
// ax بالمتر/ث² على محور الجهاز القصير؛ الميل الكامل ~9.81. بنقسم على 7 علشان
// ميل معقول (~45°) يوصل للآخر، والحساسية/المنطقة الميتة من shapeAxis.
double tiltAxis(double ax, double sens, double deadzone, {bool invert = false}) {
  final raw = (ax / 7.0).clamp(-1.0, 1.0).toDouble();
  final v = shapeAxis(raw, sens, deadzone);
  return invert ? -v : v;
}

// ---- تصويب بالحركة: جيروسكوب (راديان/ث) بيحرّك العصاية اليمين ----
// بنجمّع الدوران على قيمة العصاية وبنرجّعها للصفر تدريجيًا (decay) علشان
// اللفة السريعة تصوّب وبعدين ترجع للوسط لوحدها.
double gyroAxisStep(double cur, double rate, double dtSec, double sens,
    {bool invert = false}) {
  final dt = dtSec.clamp(0.0, 0.1).toDouble();
  final decayed = cur * math.max(0.0, 1 - dt * 2.2);
  final delta = rate * dt * sens.clamp(0.2, 3.0).toDouble() * 1.6;
  return (decayed + (invert ? -delta : delta)).clamp(-1.0, 1.0).toDouble();
}

// ---- كومبو: سلسلة أزرار، كل خطوة زرار + مدة ضغطه بالمللي ثانية ----
class ComboStep {
  int bit;
  int ms;
  ComboStep(this.bit, this.ms);
  Map<String, dynamic> toJson() => {'bit': bit, 'ms': ms};
}

const kComboMaxSteps = 12;

List<ComboStep> sanitizeCombo(List<ComboStep> steps) => [
      for (final s in steps.take(kComboMaxSteps))
        if (kBtnNames.containsKey(s.bit) || s.bit == bPs)
          ComboStep(s.bit, s.ms.clamp(30, 2000).toInt())
    ];

String encodeCombo(List<ComboStep> steps) =>
    jsonEncode([for (final s in sanitizeCombo(steps)) s.toJson()]);

List<ComboStep> decodeCombo(String? raw) {
  try {
    final list = jsonDecode(raw ?? '[]') as List;
    return sanitizeCombo([
      for (final e in list.whereType<Map>())
        if (e['bit'] is int)
          ComboStep(e['bit'] as int, e['ms'] is int ? e['ms'] as int : 150)
    ]);
  } catch (_) {
    return [];
  }
}

int comboTotalMs(List<ComboStep> steps) =>
    steps.fold(0, (a, s) => a + s.ms);

/// الزرار المضغوط في الكومبو بعد elapsedMs من بدايته، أو -1 لو خلص/لسه
int comboBitAt(List<ComboStep> steps, int elapsedMs) {
  if (elapsedMs < 0) return -1;
  var t = 0;
  for (final s in steps) {
    if (elapsedMs < t + s.ms) return s.bit;
    t += s.ms;
  }
  return -1;
}

// ---- اختصارات PES: زرار واحد يعمل حركة جاهزة (تحكم قياسي بلايستيشن) ----
// ضغط = إكس + مربع طول ما صباعك دايس (ضغط + ضغط زميل)، تتبع = R2 احتواء
// وانت بتحرك العصاية الشمال، بينية = مثلث طول ما صباعك دايس (قوتها بمدة
// الدوسة)، تسديدة قوية = مربع 450ms ويتفك لوحده. الأزرار فيزيائية فبتعدي
// على تخصيص الأزرار (remap) زي أي ضغطة عادية.
class PesShortcut {
  final String id, label, hint;
  final Set<int> bits;
  final int autoReleaseMs; // 0 = يفضل شغال طول ما صباعك دايس
  const PesShortcut(this.id, this.label, this.hint, this.bits,
      {this.autoReleaseMs = 0});
}

const kPesShortcuts = <PesShortcut>[
  PesShortcut('press', 'ضغط', 'إكس + مربع: ضغط وضغط زميل مع بعض',
      {bCross, bSquare}),
  PesShortcut('track', 'تتبع', 'R2 احتواء: امسكه وحرّك العصاية الشمال ورا اللاعب',
      {bR2}),
  PesShortcut('through', 'بينية', 'مثلث: تمريرة بينية، قوتها بمدة دوسك',
      {bTriangle}),
  PesShortcut('power', 'تسديدة قوية', 'مربع 450ms ويتفك لوحده: تسديدة بقوة ثابتة',
      {bSquare}, autoReleaseMs: 450),
];

PesShortcut? pesShortcutById(String id) {
  for (final sc in kPesShortcuts) {
    if (sc.id == id) return sc;
  }
  return null;
}

/// الأزرار الفيزيائية اللي الاختصارات الشغالة دلوقتي دايساها
Set<int> pesShortcutBits(Iterable<String> activeIds) => {
      for (final id in activeIds) ...?pesShortcutById(id)?.bits,
    };

// تكبير بصري للزرار المضغوط (الشكل بس، منطقة اللمس زي ما هي)
double pressScale(bool enabled, bool down) => enabled && down ? 1.14 : 1.0;

// ---- ترتيب الأزرار بالسحب: إزاحات (نسبة من الشاشة) لكل شكل لوحده ----
// الشكل: {"0": {"dpad": [dx, dy], ...}, "1": {...}}
const kLayoutIds = ['dpad', 'face', 'lstick', 'rstick', 'center', 'l3', 'r3'];

Map<int, Map<String, List<double>>> decodeLayout(String? raw) {
  final out = <int, Map<String, List<double>>>{0: {}, 1: {}};
  try {
    final d = jsonDecode(raw ?? '{}') as Map;
    for (final shape in [0, 1]) {
      final m = d['$shape'];
      if (m is! Map) continue;
      for (final id in kLayoutIds) {
        final v = m[id];
        if (v is List && v.length == 2 && v[0] is num && v[1] is num) {
          out[shape]![id] = [
            (v[0] as num).toDouble().clamp(-0.4, 0.4).toDouble(),
            (v[1] as num).toDouble().clamp(-0.4, 0.4).toDouble(),
          ];
        }
      }
    }
  } catch (_) {}
  return out;
}

String encodeLayout(Map<int, Map<String, List<double>>> layout) =>
    jsonEncode({
      for (final shape in [0, 1])
        '$shape': {
          for (final e in (layout[shape] ?? {}).entries)
            if (kLayoutIds.contains(e.key) && e.value.length == 2)
              e.key: [
                e.value[0].clamp(-0.4, 0.4).toDouble(),
                e.value[1].clamp(-0.4, 0.4).toDouble(),
              ]
        }
    });

// ---- إخفاء أزرار ----
String encodeHidden(Set<int> hidden) => jsonEncode(hidden.toList()..sort());

Set<int> decodeHidden(String? raw) {
  try {
    final list = jsonDecode(raw ?? '[]') as List;
    return {
      for (final v in list)
        if (v is int && (kBtnNames.containsKey(v) || v == bPs)) v
    };
  } catch (_) {
    return {};
  }
}

// ---- لاعبين: عرض رقم اللاعب اللي الكمبيوتر خصصه (لحد ٤) ----
String playerLabel(int player, int maxPlayers) {
  if (player <= 0) return '';
  return maxPlayers > 0 ? 'لاعب $player من $maxPlayers' : 'لاعب $player';
}

// ---- وضع توفير البطارية: معدل إرسال أبطأ ونبضة أطول ----
int sendIntervalMs(bool batterySaver) => batterySaver ? 33 : 0; // 0 = فورًا (لحد ~60/ث)
int heartbeatMs(bool batterySaver) => batterySaver ? 1000 : 250;

// ---- بروتوكول الماوس والكيبورد (نفس بورت الدراع 47820) ----
// btn: -1 = حركة/سكرول بس، 0 = شمال، 1 = يمين، 2 = وسط (زي الكمبيوتر)
Map<String, dynamic> padMousePacket(String tok,
        {double dx = 0, double dy = 0, int btn = -1, bool down = false,
        double wheel = 0}) =>
    {'t': 'padmouse', 'tok': tok, 'dx': dx, 'dy': dy, 'btn': btn,
     'down': down, 'wheel': wheel};

Map<String, dynamic> padKeyPacket(String tok, String key, bool down) =>
    {'t': 'padkey', 'tok': tok, 'key': key, 'down': down};

Map<String, dynamic> padTextPacket(String tok, String text) =>
    {'t': 'padtext', 'tok': tok, 'text': text};

// المفاتيح الخاصة في شاشة الماوس والكيبورد (الاسم اللي بيتبعت للكمبيوتر)
const kSpecialKeys = <String, String>{
  'enter': 'Enter', 'backspace': '⌫', 'space': 'مسافة', 'esc': 'Esc',
  'tab': 'Tab', 'up': '↑', 'down': '↓', 'left': '←', 'right': '→',
  'ctrl': 'Ctrl', 'alt': 'Alt', 'shift': 'Shift', 'win': 'Win',
};
const kModifierKeys = {'ctrl', 'alt', 'shift', 'win'};
// تنضيف سطر اللوج: مفيش توكنات ولا أسرار في ملف يتبعت للتشخيص
String padLogSanitize(String msg) =>
    msg.replaceAll(RegExp(r'\b[0-9a-fA-F]{32,}\b'), '***');

// === PURE END ===

// مفاتيح تشغيل/إيقاف المميزات — كل ميزة ليها مفتاح واضح في الإعدادات،
// والمقفولة ما تشتغلش ولا تزحم الشاشة. الحالة بتتحفظ كلها.
class FeatureSettings {
  bool steeringOn = false; // عجلة قيادة بالميل
  double steeringSens = 1.0, steeringDz = 0.08;
  bool steeringInvert = false;
  bool gyroOn = false; // تصويب بالحركة
  double gyroSens = 1.0;
  bool gyroInvert = false;
  bool comboOn = false;
  List<ComboStep> combo = [];
  bool pesOn = false; // اختصارات PES في شاشة الدراع
  bool pesVibrate = true; // اهتزاز خفيف عند دوسة الاختصار
  bool pressScaleOn = false; // تكبير الزر المضغوط لحظة دوسه
  bool hideOn = false; // إخفاء أزرار
  Set<int> hidden = {};
  bool mouseOn = false; // شاشة ماوس وكيبورد
  bool relayOn = false; // وسيط للضيف على الهوت سبوت
  bool batterySaver = false;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations(
      [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const PadApp());
}

class PadApp extends StatelessWidget {
  const PadApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'A2R PAD',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF101318),
      ),
      home: const PadPage(),
    );
  }
}

class PcFound {
  final String ip, name;
  PcFound(this.ip, this.name);
}

class PadPage extends StatefulWidget {
  const PadPage({super.key});
  @override
  State<PadPage> createState() => _PadPageState();
}

// عناوين البث لكل شبكة الموبايل عليها (واي فاي البيت أو هوت سبوت الموبايل نفسه):
// كل عنوان محلي يطلع منه بث الشبكة الفرعية بتاعته، فالاكتشاف يشتغل لو الشبكة اتغيرت
Set<String> broadcastTargets(List<String> addresses) {
  final targets = <String>{'255.255.255.255'};
  for (final a in addresses) {
    final parts = a.split('.');
    if (parts.length == 4) targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
  }
  return targets;
}

// عناوين مسح TCP الاحتياطي: كل شبكة فرعية للموبايل /24 — الراوتر/الأكسس
// بوينت عند أحمد بيفلتر بث UDP، فالمسح المباشر هو اللي بيلاقي الكمبيوتر
// (نفس حل A2R Link). من غير عنوان الموبايل نفسه.
List<String> scanTargets(List<String> addresses) {
  final out = <String>{};
  for (final a in addresses) {
    final parts = a.split('.');
    if (parts.length != 4) continue;
    final nums = parts.map(int.tryParse).toList();
    if (nums.any((n) => n == null || n < 0 || n > 255)) continue;
    for (var i = 1; i < 255; i++) {
      final ip = '${parts[0]}.${parts[1]}.${parts[2]}.$i';
      if (ip != a) out.add(ip);
    }
  }
  return out.toList();
}

class _PadPageState extends State<PadPage> with WidgetsBindingObserver {
  // حالة الدراع
  final Map<int, Set<int>> _held = {}; // bit -> pointer ids
  double _lx = 0, _ly = 0, _rx = 0, _ry = 0;
  int _seq = 0;
  String _lastSent = '';
  DateTime _lastSendAt = DateTime.fromMillisecondsSinceEpoch(0);

  // الاتصال
  String _ip = '', _token = '', _pcName = '';
  String _deviceId = '', _deviceName = 'موبايل A2R PAD'; // هوية ثابتة للموافقة مرة واحدة
  DateTime _lastReconnect = DateTime.fromMillisecondsSinceEpoch(0);
  bool _reconnecting = false;
  bool _autoPairing = false;
  Future<String?>? _pairFlight; // طلب ربط واحد بس في نفس الوقت
  String _pairMsg = '';
  bool _driverOk = false;
  String _driverWhy = '';
  bool _seenPc = false; // آخر فحص حالة نجح
  int _player = 0; // أنا لاعب كام (0 = الكمبيوتر لسه ما بلّغش)
  int _players = 0; // كام لاعب متصل دلوقتي
  int _maxPlayers = 0; // أقصى عدد لعيبة عند الكمبيوتر (لحد ٤، 0 = لسه ما بلّغش)
  bool _padFull = false; // اللاعبين اكتملوا (اتنين قبلي)
  int? _rttMs; // زمن رايح جاي مع الكمبيوتر بالمللي ثانية
  bool _testMode = false; // وضع اختبار الأزرار: عرض بس، من غير إرسال للكمبيوتر
  int _lastTestBit = -1;
  RawDatagramSocket? _sock;
  Timer? _sendTimer, _statusTimer, _pingTimer;
  DateTime _lastRumbleAt = DateTime.fromMillisecondsSinceEpoch(0);

  // إعدادات
  double _scale = 1.0, _opacity = 0.92;
  bool _vibrate = true; // اهتزاز خفيف عند الضغط
  bool _gameRumble = true; // اهتزاز اللعبة الراجع من الكمبيوتر
  int _shape = 0; // 0 = الشكل المسطح الأول، 1 = شكل الدراع الحقيقي
  // بروفايلات لكل لعبة — الحقول اللي تحت دي صورة البروفايل الشغال
  List<PadProfile> _profiles = defaultProfiles();
  int _profileIdx = 0;
  Map<int, int> _remap = {for (final b in kBtnNames.keys) b: b};
  bool _lockR1 = false, _lockR2 = false; // قفل سرعة: الزرار شغال على طول
  double _sens = 1.0, _deadzone = 0.12; // حساسية العصاية + المنطقة الميتة

  // مميزات بمفاتيح تشغيل/إيقاف + حالاتها الحية
  final FeatureSettings _feat = FeatureSettings();
  double _tiltX = 0; // عجلة القيادة (بعد التنعيم)
  double _gyroX = 0, _gyroY = 0; // تصويب بالحركة
  int _lastSensorMs = 0;
  String _sensorInfo = ''; // الحساسات موجودة ولا لأ (بيبان في الإعدادات)
  int _comboBit = -1; // زرار الكومبو المضغوط دلوقتي (-1 = مش شغال)
  Timer? _comboTimer;
  DateTime? _comboStartedAt;
  final Map<String, Set<int>> _pesHeld = {}; // اختصار PES -> صوابع دايساه
  Timer? _pesPowerTimer; // فك التسديدة القوية لوحدها بعد 450ms
  Map<int, Map<String, List<double>>> _layout = {0: {}, 1: {}};
  bool _editLayout = false; // وضع ترتيب الأزرار بالسحب
  double _lastW = 1, _lastH = 1;
  bool _mouseMode = false; // شاشة الماوس والكيبورد بدل الدراع
  int _pingCount = 0;
  // حالة لوحة لمس الماوس
  final Map<int, Offset> _mousePointers = {};
  DateTime _mouseDownAt = DateTime.now();
  double _mouseMoved = 0;
  int _mouseMaxPointers = 0;
  final Set<String> _heldModifiers = {};
  final TextEditingController _mouseText = TextEditingController();

  PadProfile get _profile => _profiles[_profileIdx];
  // محاور بعد الحساسية والمنطقة الميتة (دي اللي بتتبعت)
  // عجلة القيادة بتتزود على العصاية الشمال أفقي، والجيروسكوب على اليمين
  double get _slx => (_feat.steeringOn
          ? shapeAxis(_lx, _sens, _deadzone) + _tiltX
          : shapeAxis(_lx, _sens, _deadzone))
      .clamp(-1.0, 1.0)
      .toDouble();
  double get _sly => shapeAxis(_ly, _sens, _deadzone);
  double get _srx => (_feat.gyroOn
          ? shapeAxis(_rx, _sens, _deadzone) + _gyroX
          : shapeAxis(_rx, _sens, _deadzone))
      .clamp(-1.0, 1.0)
      .toDouble();
  double get _sry => (_feat.gyroOn
          ? shapeAxis(_ry, _sens, _deadzone) + _gyroY
          : shapeAxis(_ry, _sens, _deadzone))
      .clamp(-1.0, 1.0)
      .toDouble();
  bool _isHidden(int bit) => _feat.hideOn && _feat.hidden.contains(bit);

  void _applyProfile(int idx) {
    _profileIdx = idx.clamp(0, _profiles.length - 1).toInt();
    final pr = _profile;
    _remap = Map.of(pr.remap);
    _lockR1 = pr.lockR1;
    _lockR2 = pr.lockR2;
    _sens = pr.sens;
    _deadzone = pr.deadzone;
  }

  void _syncProfile() {
    final pr = _profile;
    pr.remap = Map.of(_remap);
    pr.lockR1 = _lockR1;
    pr.lockR2 = _lockR2;
    pr.sens = _sens;
    pr.deadzone = _deadzone;
  }

  Set<int> get _pesBits => _feat.pesOn
      ? pesShortcutBits(
          [for (final e in _pesHeld.entries) if (e.value.isNotEmpty) e.key])
      : const {};

  bool _bitDown(int bit) =>
      ((_held[bit]?.isNotEmpty) ?? false) ||
      (_feat.comboOn && _comboBit == bit) ||
      _pesBits.contains(bit);

  Widget _pressScaled(bool down, Widget child) => AnimatedScale(
        scale: pressScale(_feat.pressScaleOn, down),
        duration: const Duration(milliseconds: 70),
        child: child,
      );

  int get _mask => maskFrom(
        {
          for (final e in _held.entries)
            if (e.value.isNotEmpty) e.key,
          if (_feat.comboOn && _comboBit >= 0) _comboBit,
          ..._pesBits,
        },
        _remap,
        {if (_lockR1) bR1, if (_lockR2) bR2},
      );

  double get _lt => (_mask >> bL2) & 1 == 1 ? 1.0 : 0.0;
  double get _rt => (_mask >> bR2) & 1 == 1 ? 1.0 : 0.0;
  bool get _paired => _ip.isNotEmpty && _token.isNotEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    padLog('A2R PAD فتح v$kVersion');
    _load();
    _sendTimer = Timer.periodic(const Duration(milliseconds: 16), (_) => _tick());
    _statusTimer = Timer.periodic(const Duration(seconds: 2), (_) => _pollStatus());
    _pingTimer = Timer.periodic(const Duration(seconds: 1), (_) => _ping());
    _keepScreenOn(true); // الشاشة ما تقفلش أثناء اللعب
    // قراءات الحساسات (ميل/جيروسكوب) بتيجي من القناة الأصلية
    kNative.setMethodCallHandler((call) async {
      if (call.method == 'sensor' && call.arguments is Map) {
        _onSensor(Map<String, dynamic>.from(call.arguments as Map));
      }
      return null;
    });
    // فحص تحديث بهدوء أول ما يفتح (بانر، مش بيقاطع اللعب)
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => updAutoCheck(context, isIdle: () => mounted));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sendBye();
    _keepScreenOn(false);
    _sendTimer?.cancel();
    _statusTimer?.cancel();
    _pingTimer?.cancel();
    _comboTimer?.cancel();
    _pesPowerTimer?.cancel();
    _mouseText.dispose();
    _sensorsStop();
    _setBrightness(-1);
    _sock?.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      _keepScreenOn(true);
      _sensorsSync();
      _applyBattery();
    }
    if (s != AppLifecycleState.resumed) {
      _keepScreenOn(false);
      _sensorsStop();
      _setBrightness(-1);
      _stopCombo();
      _stopPesShortcuts();
      // التطبيق اتقفل/اتصغّر: صفّر وبلّغ الكمبيوتر علشان مفيش زرار يعلّق
      _held.clear();
      _lx = _ly = _rx = _ry = 0;
      _tiltX = _gyroX = _gyroY = 0;
      _sendBye();
      if (mounted) setState(() {});
    }
  }

  // ---------------------------------------------------------- الحساسات
  void _onSensor(Map<String, dynamic> d) {
    if (!mounted || _mouseMode) return;
    double numOf(String k) => d[k] is num ? (d[k] as num).toDouble() : 0;
    final nowMs = d['t'] is int
        ? d['t'] as int
        : DateTime.now().millisecondsSinceEpoch;
    final dt = _lastSensorMs == 0 ? 0.016 : (nowMs - _lastSensorMs) / 1000.0;
    _lastSensorMs = nowMs;
    var changed = false;
    if (_feat.steeringOn) {
      final target = tiltAxis(numOf('ax'), _feat.steeringSens, _feat.steeringDz,
          invert: _feat.steeringInvert);
      final next = _tiltX + (target - _tiltX) * 0.4; // تنعيم ضد الاهتزاز
      if ((next - _tiltX).abs() > 0.004) changed = true;
      _tiltX = next;
    }
    if (_feat.gyroOn) {
      // في الوضع الأفقي: دوران حول محور الشاشة الرأسي = تصويب يمين/شمال،
      // والميل لفوق/تحت = تصويب فوق/تحت (الاتجاه يتعكس من الإعدادات لو لزم)
      _gyroX = gyroAxisStep(_gyroX, numOf('gz'), dt, _feat.gyroSens,
          invert: _feat.gyroInvert);
      _gyroY = gyroAxisStep(_gyroY, numOf('gy'), dt, _feat.gyroSens,
          invert: _feat.gyroInvert);
      changed = true;
    }
    if (changed && mounted) setState(() {});
  }

  Future<void> _sensorsSync() async {
    final want = (_feat.steeringOn || _feat.gyroOn) && !_mouseMode;
    if (!want) {
      _tiltX = _gyroX = _gyroY = 0;
      await _sensorsStop();
      return;
    }
    try {
      final r = await kNative.invokeMethod<dynamic>('sensorsStart', {
        'accel': _feat.steeringOn,
        'gyro': _feat.gyroOn,
        'intervalMs': _feat.batterySaver ? 33 : 16,
      });
      if (r is Map && mounted) {
        setState(() {
          final a = r['accel'] == true, g = r['gyro'] == true;
          _sensorInfo = 'حساس الميل: ${a ? 'موجود ✓' : 'مش موجود في الموبايل ده'}'
              ' • الجيروسكوب: ${g ? 'موجود ✓' : 'مش موجود في الموبايل ده'}';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _sensorInfo =
            'الحساسات مش متاحة في النسخة دي — حدّث التطبيق');
      }
    }
  }

  Future<void> _sensorsStop() async {
    try {
      await kNative.invokeMethod('sensorsStop');
    } catch (_) {}
  }

  // ---------------------------------------------------------- توفير البطارية
  Future<void> _setBrightness(double v) async {
    try {
      await kNative.invokeMethod('setBrightness', {'value': v});
    } catch (_) {}
  }

  void _applyBattery() {
    // إضاءة أخفت جوه التطبيق بس (بتترجع عند القفل/التصغير)
    _setBrightness(_feat.batterySaver ? 0.25 : -1);
  }

  // ---------------------------------------------------------- الكومبو
  void _toggleCombo() {
    if (_comboTimer != null) {
      _stopCombo();
      return;
    }
    final steps = sanitizeCombo(_feat.combo);
    if (!_feat.comboOn || steps.isEmpty) return;
    if (_vibrate) HapticFeedback.mediumImpact();
    _comboStartedAt = DateTime.now();
    _comboBit = comboBitAt(steps, 0);
    setState(() {});
    _comboTimer = Timer.periodic(const Duration(milliseconds: 10), (_) {
      final elapsed =
          DateTime.now().difference(_comboStartedAt!).inMilliseconds;
      final bit = comboBitAt(steps, elapsed);
      if (bit < 0) {
        _stopCombo();
        return;
      }
      if (bit != _comboBit && mounted) setState(() => _comboBit = bit);
    });
  }

  void _stopCombo() {
    _comboTimer?.cancel();
    _comboTimer = null;
    _comboStartedAt = null;
    if (_comboBit != -1) {
      _comboBit = -1;
      if (mounted) setState(() {});
    }
  }

  // ---------------------------------------------------------- اختصارات PES
  void _pesPress(PesShortcut sc, int pointer, bool down) {
    if (!_feat.pesOn) return;
    final set = _pesHeld.putIfAbsent(sc.id, () => <int>{});
    final was = set.isNotEmpty;
    if (down) {
      set.add(pointer);
      if (!was && _vibrate && _feat.pesVibrate) {
        HapticFeedback.lightImpact();
      }
      if (sc.autoReleaseMs > 0) {
        // تسديدة قوية: مربع بيتفك لوحده بعد مدة ثابتة حتى لو صباعك لسه دايس
        _pesPowerTimer?.cancel();
        _pesPowerTimer = Timer(Duration(milliseconds: sc.autoReleaseMs), () {
          _pesHeld[sc.id]?.remove(pointer);
          if (mounted) setState(() {});
        });
      }
    } else {
      set.remove(pointer);
      if (sc.autoReleaseMs > 0 && set.isEmpty) _pesPowerTimer?.cancel();
    }
    if (mounted) setState(() {});
  }

  void _stopPesShortcuts() {
    _pesPowerTimer?.cancel();
    _pesPowerTimer = null;
    if (_pesHeld.isNotEmpty) {
      _pesHeld.clear();
      if (mounted) setState(() {});
    }
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _ip = p.getString('pc_ip') ?? '';
      _token = p.getString('pc_token') ?? '';
      _pcName = p.getString('pc_name') ?? '';
      _scale = p.getDouble('scale') ?? 1.0;
      _opacity = p.getDouble('opacity') ?? 0.92;
      _vibrate = p.getBool('vibrate') ?? true;
      _gameRumble = p.getBool('game_rumble') ?? true;
      _shape = p.getInt('pad_shape') ?? 0;
      // مفاتيح المميزات (كلها مقفولة افتراضيًا لحد ما أحمد يشغّلها)
      _feat.steeringOn = p.getBool('feat_steering') ?? false;
      _feat.steeringSens = p.getDouble('steering_sens') ?? 1.0;
      _feat.steeringDz = p.getDouble('steering_dz') ?? 0.08;
      _feat.steeringInvert = p.getBool('steering_invert') ?? false;
      _feat.gyroOn = p.getBool('feat_gyro') ?? false;
      _feat.gyroSens = p.getDouble('gyro_sens') ?? 1.0;
      _feat.gyroInvert = p.getBool('gyro_invert') ?? false;
      _feat.comboOn = p.getBool('feat_combo') ?? false;
      _feat.combo = decodeCombo(p.getString('combo_steps'));
      _feat.pesOn = p.getBool('feat_pes') ?? false;
      _feat.pesVibrate = p.getBool('feat_pes_vibrate') ?? true;
      _feat.pressScaleOn = p.getBool('feat_press_scale') ?? false;
      _feat.hideOn = p.getBool('feat_hide') ?? false;
      _feat.hidden = decodeHidden(p.getString('hidden_btns'));
      _feat.mouseOn = p.getBool('feat_mouse') ?? false;
      _feat.relayOn = p.getBool('feat_relay') ?? false;
      _feat.batterySaver = p.getBool('feat_battery') ?? false;
      _layout = decodeLayout(p.getString('layout_offsets'));
      final decoded = decodeProfiles(p.getString('profiles'));
      _profiles = decoded.profiles;
      _applyProfile(decoded.active);
      // ترحيل من الحفظ القديم (قبل البروفايلات): remap/lock لوحدهم
      if (p.getString('profiles') == null && p.getString('remap') != null) {
        try {
          final raw = jsonDecode(p.getString('remap') ?? '{}') as Map;
          _remap = {
            for (final b in kBtnNames.keys)
              b: (raw['$b'] is int && kBtnNames.containsKey(raw['$b']))
                  ? raw['$b'] as int
                  : b
          };
          if (_remap.values.toSet().length != _remap.length) {
            _remap = {for (final b in kBtnNames.keys) b: b};
          }
        } catch (_) {}
        _lockR1 = p.getBool('lock_r1') ?? false;
        _lockR2 = p.getBool('lock_r2') ?? false;
        _syncProfile();
      }
    });
    _deviceId = p.getString('pad_device_id') ?? '';
    if (_deviceId.isEmpty) {
      final r = math.Random.secure();
      _deviceId = List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      await p.setString('pad_device_id', _deviceId);
    }
    try {
      final n = await kNative.invokeMethod<String>('deviceName');
      if (n != null && n.trim().isNotEmpty) _deviceName = n.trim();
    } catch (_) {}
    _sensorsSync();
    _applyBattery();
    _relaySync();
    _pollStatus();
    if (!_paired) {
      _autoPair();
      WidgetsBinding.instance.addPostFrameCallback((_) => _openSetup(first: true));
    }
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('pc_ip', _ip);
    await p.setString('pc_token', _token);
    await p.setString('pc_name', _pcName);
    await p.setDouble('scale', _scale);
    await p.setDouble('opacity', _opacity);
    await p.setBool('vibrate', _vibrate);
    await p.setBool('game_rumble', _gameRumble);
    await p.setInt('pad_shape', _shape);
    await p.setBool('feat_steering', _feat.steeringOn);
    await p.setDouble('steering_sens', _feat.steeringSens);
    await p.setDouble('steering_dz', _feat.steeringDz);
    await p.setBool('steering_invert', _feat.steeringInvert);
    await p.setBool('feat_gyro', _feat.gyroOn);
    await p.setDouble('gyro_sens', _feat.gyroSens);
    await p.setBool('gyro_invert', _feat.gyroInvert);
    await p.setBool('feat_combo', _feat.comboOn);
    await p.setString('combo_steps', encodeCombo(_feat.combo));
    await p.setBool('feat_pes', _feat.pesOn);
    await p.setBool('feat_pes_vibrate', _feat.pesVibrate);
    await p.setBool('feat_press_scale', _feat.pressScaleOn);
    await p.setBool('feat_hide', _feat.hideOn);
    await p.setString('hidden_btns', encodeHidden(_feat.hidden));
    await p.setBool('feat_mouse', _feat.mouseOn);
    await p.setBool('feat_relay', _feat.relayOn);
    await p.setBool('feat_battery', _feat.batterySaver);
    await p.setString('layout_offsets', encodeLayout(_layout));
    _syncProfile();
    await p.setString('profiles', encodeProfiles(_profiles, _profileIdx));
  }

  // ---------------------------------------------------------- إرسال الحالة
  Future<RawDatagramSocket?> _socket() async {
    if (_sock != null) return _sock;
    try {
      _sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _sock!.broadcastEnabled = true;
      // ردود الكمبيوتر على نفس السوكيت: pong (تأخير+رقم لاعب) واهتزاز اللعبة
      _sock!.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = _sock?.receive();
        if (dg == null || dg.address.address != _ip) return;
        try {
          final d = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          _onPcPacket(d);
        } catch (_) {}
      });
    } catch (_) {
      _sock = null;
    }
    return _sock;
  }

  // أقصى عدد لعيبة بييجي من الكمبيوتر بأي اسم من دول (لحد ٤)
  int _maxFrom(Map<String, dynamic> d) {
    for (final k in ['max_players', 'maxPlayers', 'max']) {
      if (d[k] is int && (d[k] as int) > 0) return d[k] as int;
    }
    return _maxPlayers;
  }

  void _onPcPacket(Map<String, dynamic> d) {
    if (!mounted) return;
    switch (d['a2r']) {
      case 'padpong':
        final t = d['t'];
        setState(() {
          if (t is int) {
            _rttMs = DateTime.now().millisecondsSinceEpoch - t;
          }
          _player = d['player'] is int ? d['player'] as int : _player;
          _players = d['players'] is int ? d['players'] as int : _players;
          _maxPlayers = _maxFrom(d);
          _padFull = false;
          _seenPc = true;
          if (d['driver'] is bool) _driverOk = d['driver'] as bool;
        });
      case 'padfull':
        setState(() {
          _padFull = true;
          _player = 0;
          _maxPlayers = _maxFrom(d);
          _players = d['players'] is int
              ? d['players'] as int
              : (_maxPlayers > 0 ? _maxPlayers : 4);
        });
      case 'padrumble':
        final large = d['large'] is int ? d['large'] as int : 0;
        final small = d['small'] is int ? d['small'] as int : 0;
        _gameVibrate(rumbleIntensity(large, small));
    }
  }

  // اهتزاز اللعبة: قوة متدرجة من القناة الأصلية، ولو مش موجودة HapticFeedback
  Future<void> _gameVibrate(double intensity) async {
    if (!_gameRumble) return;
    final now = DateTime.now();
    if (intensity <= 0) {
      try {
        await kNative.invokeMethod('vibrateCancel');
      } catch (_) {}
      return;
    }
    if (now.difference(_lastRumbleAt).inMilliseconds < 90) return;
    _lastRumbleAt = now;
    try {
      await kNative.invokeMethod('vibrate',
          {'ms': 130, 'amp': (40 + intensity * 215).round().clamp(1, 255)});
    } catch (_) {
      if (intensity > 0.66) {
        HapticFeedback.heavyImpact();
      } else if (intensity > 0.33) {
        HapticFeedback.mediumImpact();
      } else {
        HapticFeedback.lightImpact();
      }
    }
  }

  // منع قفل الشاشة أثناء اللعب (FLAG_KEEP_SCREEN_ON من القناة الأصلية، من غير مكتبة)
  Future<void> _keepScreenOn(bool on) async {
    try {
      await kNative.invokeMethod('keepScreenOn', {'on': on});
    } catch (_) {}
  }

  // قياس التأخير: ping UDP كل ثانية، والرد بيجيب رقم اللاعب كمان
  void _ping() {
    if (!_paired || _testMode) return;
    // توفير بطارية: ping كل ٣ ثواني بدل كل ثانية
    if (_feat.batterySaver && (++_pingCount % 3 != 0)) return;
    _socket().then((s) {
      try {
        s?.send(
            utf8.encode(jsonEncode({
              'a2r': 'padping',
              'tok': _token,
              't': DateTime.now().millisecondsSinceEpoch,
            })),
            InternetAddress(_ip),
            kPadPort);
      } catch (_) {}
    });
  }

  Map<String, dynamic> _packet({bool bye = false}) => {
        'a2r': 'pad',
        'tok': _token,
        'seq': ++_seq,
        'b': bye ? 0 : _mask,
        'lx': bye ? 0 : _slx,
        'ly': bye ? 0 : _sly,
        'rx': bye ? 0 : _srx,
        'ry': bye ? 0 : _sry,
        'lt': bye ? 0 : _lt,
        'rt': bye ? 0 : _rt,
        if (bye) 'bye': true,
      };

  void _tick() {
    if (!_paired || _testMode || _mouseMode || _editLayout) return;
    final now = DateTime.now();
    final body = jsonEncode(_packet());
    // ابعت عند أي تغيير فورًا (لحد 60 مرة/ثانية)، ونبضة كل 250ms علشان الكمبيوتر يعرف إننا عايشين
    // توفير البطارية: تغييرات بحد أقصى 30/ثانية ونبضة كل ثانية
    final sinceMs = now.difference(_lastSendAt).inMilliseconds;
    final changed = body != _lastSent;
    if (changed && sinceMs < sendIntervalMs(_feat.batterySaver)) return;
    if (!changed && sinceMs < heartbeatMs(_feat.batterySaver)) return;
    _lastSent = body;
    _lastSendAt = now;
    _socket().then((s) {
      try {
        s?.send(utf8.encode(body), InternetAddress(_ip), kPadPort);
      } catch (_) {}
    });
  }

  void _sendBye() {
    if (!_paired || _sock == null) return;
    try {
      _sock!.send(utf8.encode(jsonEncode(_packet(bye: true))),
          InternetAddress(_ip), kPadPort);
    } catch (_) {}
    _lastSent = '';
  }

  // ---------------------------------------------------------- ماوس وكيبورد
  void _sendUdp(Map<String, dynamic> packet) {
    if (!_paired) return;
    _socket().then((s) {
      try {
        s?.send(utf8.encode(jsonEncode(packet)), InternetAddress(_ip), kPadPort);
      } catch (_) {}
    });
  }

  void _mouseSend({double dx = 0, double dy = 0, int btn = -1,
          bool down = false, double wheel = 0}) =>
      _sendUdp(padMousePacket(_token, dx: dx, dy: dy, btn: btn, down: down, wheel: wheel));

  void _keySend(String key, bool down) =>
      _sendUdp(padKeyPacket(_token, key, down));

  void _textSend(String text) {
    if (text.isEmpty) return;
    _sendUdp(padTextPacket(_token, text));
  }

  void _enterMouseMode() {
    _sendBye(); // الدراع يتصفّر على الكمبيوتر طول ما إحنا في شاشة الماوس
    _stopCombo();
    _stopPesShortcuts();
    _held.clear();
    setState(() => _mouseMode = true);
    _sensorsSync();
  }

  void _exitMouseMode() {
    setState(() => _mouseMode = false);
    _lastSent = '';
    _sensorsSync();
    _ping();
  }

  void _enterEditLayout() {
    _sendBye();
    _stopCombo();
    _stopPesShortcuts();
    _held.clear();
    setState(() => _editLayout = true);
  }

  void _exitEditLayout() {
    setState(() => _editLayout = false);
    _held.clear();
    _lastSent = '';
    _save();
    _ping();
  }

  Future<void> _pollStatus() async {
    if (!_paired) return;
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      final req = await c.getUrl(Uri.parse('http://$_ip:$kHttpPort/pad/status'));
      req.headers.set('X-A2R-Token', _token);
      final res = await req.close().timeout(const Duration(seconds: 3));
      final txt = await res.transform(utf8.decoder).join();
      c.close(force: true);
      if (!mounted) return;
      if (res.statusCode == 200) {
        final d = jsonDecode(txt) as Map<String, dynamic>;
        setState(() {
          _seenPc = true;
          _driverOk = d['driver'] == true;
          _driverWhy = (d['why'] ?? '').toString();
          if (d['player'] is int && (d['player'] as int) > 0) {
            _player = d['player'] as int;
            _padFull = false;
          }
          if (d['players'] is int) _players = d['players'] as int;
          _maxPlayers = _maxFrom(d);
        });
      } else if (res.statusCode == 401) {
        setState(() {
          _seenPc = false;
          _driverWhy = 'الربط اتلغى من الكمبيوتر — اربط تاني من الإعدادات';
        });
      }
    } catch (_) {
      if (mounted && _seenPc) setState(() => _seenPc = false);
      _maybeReconnect(); // الشبكة اتغيرت؟ دوّر على الكمبيوتر من جديد
    }
  }

  // ربط تلقائي من أول فتح التطبيق: يدور ويطلب الموافقة لوحده، ويعيد
  // المحاولة لحد ما يتربط — مش لازم يفتح الإعدادات ولا يدوس حاجة
  Future<void> _autoPair() async {
    if (_paired || _autoPairing) return;
    _autoPairing = true;
    try {
      while (mounted && !_paired) {
        if (mounted) setState(() => _pairMsg = 'بدوّر على الكمبيوتر…');
        final found = await _discover();
        if (!mounted || _paired) break;
        padLog(found.isEmpty
            ? 'اكتشاف: ملقيتش كمبيوتر، هدوّر تاني'
            : 'اكتشاف: لقيت ${found.length} كمبيوتر (${found.map((f) => f.ip).join('، ')})');
        if (found.isEmpty) {
          setState(() => _pairMsg =
              'مش لاقي الكمبيوتر — نفس الواي فاي؟ وA2R PC شغال ومحدّث؟ بدوّر تاني…');
          await Future.delayed(const Duration(seconds: 6));
          continue;
        }
        setState(() => _pairMsg =
            'لقيت الكمبيوتر — مستني موافقتك عليه، دوس «قبول الربط»');
        final err = await _pair(found.first.ip);
        if (!mounted || _paired) break;
        setState(() => _pairMsg = err ?? '');
        await Future.delayed(const Duration(seconds: 6));
      }
    } finally {
      _autoPairing = false;
      if (mounted && _paired) setState(() => _pairMsg = '');
    }
  }

  // إعادة وصل أوتوماتيك لو عنوان الكمبيوتر اتغير (شبكة تانية أو هوت سبوت):
  // اكتشاف من جديد + طلب ربط سريع — الموافقة المحفوظة بترجع التوكن من غير
  // موافقة ولا كود، ولو مش معتمد قبل كده ما بيطلبش موافقة من ورا المستخدم
  Future<void> _maybeReconnect() async {
    if (!_paired || _reconnecting) return;
    if (DateTime.now().difference(_lastReconnect) < const Duration(seconds: 15)) return;
    _lastReconnect = DateTime.now();
    _reconnecting = true;
    try {
      for (final pc in await _discover()) {
        if (pc.ip == _ip) continue;
        if (await _pair(pc.ip, quick: true) == null) break;
      }
    } finally {
      _reconnecting = false;
    }
  }

  // ---------------------------------------------------------- اكتشاف + ربط
  Future<List<PcFound>> _discover() async {
    final found = <String, PcFound>{};
    final myAddrs = <String>[];
    RawDatagramSocket? s;
    try {
      s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      s.broadcastEnabled = true;
      final sub = s.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = s!.receive();
        if (dg == null) return;
        try {
          final d = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          if (d['a2r'] == 'pc') {
            found[dg.address.address] =
                PcFound(dg.address.address, (d['name'] ?? 'كمبيوتر').toString());
          }
        } catch (_) {}
      });
      var targets = <String>{'255.255.255.255'};
      try {
        for (final ni in await NetworkInterface.list(
            type: InternetAddressType.IPv4, includeLoopback: false)) {
          for (final a in ni.addresses) {
            myAddrs.add(a.address);
          }
        }
        targets = broadcastTargets(myAddrs);
      } catch (_) {}
      // طريق تاني: الكمبيوتر بيعلن عن نفسه كل 5 ثواني على 47811 — لو بث
      // الموبايل اتفلتر (هوت سبوت مثلًا) إعلانه هو يوصلنا
      RawDatagramSocket? ann;
      try {
        ann = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 47811);
        ann.listen((e) {
          if (e != RawSocketEvent.read) return;
          final dg = ann!.receive();
          if (dg == null) return;
          try {
            final d = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
            if (d['a2r'] == 'pc') {
              found[dg.address.address] =
                  PcFound(dg.address.address, (d['name'] ?? 'كمبيوتر').toString());
            }
          } catch (_) {}
        });
      } catch (_) {}
      for (var i = 0; i < 3; i++) {
        for (final t in targets) {
          try {
            s.send(utf8.encode('A2R-PC?'), InternetAddress(t), kDiscoverPort);
          } catch (_) {}
        }
        await Future.delayed(const Duration(milliseconds: 700));
      }
      await sub.cancel();
      ann?.close();
    } catch (_) {
    } finally {
      s?.close();
    }
    if (found.isEmpty) {
      // بث UDP اتفلتر (راوتر/أكسس بوينت): مسح TCP مباشر على /hello
      // زي A2R Link بالظبط — دفعات متوازية بمهلة قصيرة
      final ips = scanTargets(myAddrs);
      for (var i = 0; i < ips.length && found.isEmpty; i += 96) {
        await Future.wait(ips.skip(i).take(96).map((ip) async {
          HttpClient? c;
          try {
            c = HttpClient()
              ..connectionTimeout = const Duration(milliseconds: 900);
            final req = await c
                .getUrl(Uri.parse('http://$ip:$kHttpPort/hello'))
                .timeout(const Duration(milliseconds: 1400));
            final res = await req.close().timeout(const Duration(milliseconds: 1400));
            final txt = await res.transform(utf8.decoder).join();
            final d = jsonDecode(txt) as Map<String, dynamic>;
            if (d['a2r'] == 'pc') {
              found[ip] = PcFound(ip, (d['name'] ?? 'كمبيوتر').toString());
            }
          } catch (_) {
          } finally {
            c?.close(force: true);
          }
        }));
      }
    }
    return found.values.toList();
  }

  // ربط من غير كود: طلب للكمبيوتر، موافقة مرة واحدة عليه، وبعدها تلقائي.
  // طلب واحد بس في نفس الوقت: الربط التلقائي والإعدادات كانوا بيطلبوا مع
  // بعض في نفس اللحظة ويخبطوا في بعض.
  Future<String?> _pair(String ip, {bool quick = false}) {
    if (_pairFlight != null) return _pairFlight!;
    final f = _pairInner(ip, quick: quick);
    _pairFlight = f;
    f.whenComplete(() => _pairFlight = null);
    return f;
  }

  Future<String?> _pairInner(String ip, {bool quick = false}) async {
    padLog('ربط: بطلب من $ip${quick ? ' (سريع)' : ' — مستني موافقة الكمبيوتر'}');
    final deadline = DateTime.now().add(Duration(seconds: quick ? 6 : 125));
    var errLogged = false;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
        final req = await c.postUrl(Uri.parse('http://$ip:$kHttpPort/pad/pair'));
        req.headers.contentType = ContentType.json;
        // الطول لازم يتحدد: من غيره الجسم بيتبعت مجزأ (chunked) والكمبيوتر
        // كان بيقراه فاضي فيرفض الطلب من غير ما يظهر عنده أصلًا
        final bytes = utf8.encode(
            jsonEncode({'id': _deviceId, 'name': _deviceName, if (quick) 'quick': true}));
        req.contentLength = bytes.length;
        req.add(bytes);
        final res = await req.close().timeout(const Duration(seconds: 4));
        final txt = await res.transform(utf8.decoder).join();
        c.close(force: true);
        final d = jsonDecode(txt) as Map<String, dynamic>;
        if (d['state'] == 'approved' && d['token'] != null) {
          setState(() {
            _ip = ip;
            _token = d['token'].toString();
            _pcName = (d['name'] ?? '').toString();
          });
          await _save();
          padLog('ربط: اتوافق واتربط بـ $ip ✓');
          _relaySync();
          _pollStatus();
          return null;
        }
        if (quick && d['state'] == 'asking') return 'asking';
        if (d['state'] == 'rejected') {
          padLog('ربط: الكمبيوتر رفض');
          return 'الكمبيوتر رفض الربط — دوس اربط تاني ووافق على الكمبيوتر';
        }
        if (d['state'] != 'asking' && !errLogged) {
          errLogged = true;
          padLog('ربط: الكمبيوتر رد بحالة مش متوقعة (${d['state']}) — هفضل أطلب');
        }
      } catch (e) {
        // اتصال وقع (Broken pipe وغيره) ما يضيّعش الطلب: نكمّل طلب لحد
        // الموافقة أو الرفض أو انتهاء المهلة، واللوج مرة واحدة بس
        if (!errLogged) {
          errLogged = true;
          padLog('ربط: الاتصال وقع مع $ip ($e) — هعيد الطلب لوحدي');
        }
        if (quick) return 'مش عارف أوصل للكمبيوتر';
      }
      await Future.delayed(const Duration(seconds: 2));
    }
    padLog('ربط: مفيش موافقة من $ip لحد ما المهلة خلصت');
    return 'مفيش موافقة من الكمبيوتر — افتح A2R PC ووافق على طلب الربط';
  }

  void _press(int bit, int pointer, bool down) {
    final set = _held.putIfAbsent(bit, () => <int>{});
    final was = set.isNotEmpty;
    if (down) {
      set.add(pointer);
    } else {
      set.remove(pointer);
    }
    if (down && !was && _vibrate) HapticFeedback.lightImpact();
    if (down) _lastTestBit = bit;
    setState(() {});
  }

  void _pulse(int bit) {
    // ضغطة سريعة (L3/R3 من دوسة العصاية)
    _held.putIfAbsent(bit, () => <int>{}).add(-bit - 1);
    if (_vibrate) HapticFeedback.mediumImpact();
    setState(() {});
    Timer(const Duration(milliseconds: 130), () {
      _held[bit]?.remove(-bit - 1);
      if (mounted) setState(() {});
    });
  }

  // ---------------------------------------------------------- الشكل
  // شكلين: 0 مسطح (الأول زي ما هو) و1 حقيقي (جسم دراع مرسوم). في الشكلين
  // L2/L1 في الركن الشمال فوق وR1/R2 في الركن اليمين فوق، ومناطق لمسهم أكبر
  // من رسمهم بكتير وممتدة على الحافة العلوية (السبابة توصل والإبهام على العصاية).
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor:
          _shape == 1 ? const Color(0xFF050607) : const Color(0xFF101318),
      body: LayoutBuilder(builder: (context, box) {
        final w = box.maxWidth, h = box.maxHeight;
        _lastW = w;
        _lastH = h;
        if (_mouseMode && _feat.mouseOn) return _mouseScreen(w, h);
        final u = math.min(w, h) * _scale; // وحدة قياس
        final face = u * 0.17, dpad = u * 0.135, stick = u * 0.34;
        final real = _shape == 1;
        return Stack(children: [
          if (real)
            Positioned.fill(
                child: CustomPaint(painter: _RealPadPainter(_opacity))),
          // مناطق لمس الكتف الكبيرة على الحافة العلوية (الرسم أصغر منها)
          Positioned(left: 0, top: 0, width: w * 0.27, height: h * 0.17,
              child: _isHidden(bL2) ? const SizedBox.shrink() : _shoulderZone('L2', bL2, u, false)),
          Positioned(left: 0, top: h * 0.17, width: w * 0.22, height: h * 0.15,
              child: _isHidden(bL1) ? const SizedBox.shrink() : _shoulderZone('L1', bL1, u, false)),
          Positioned(right: 0, top: 0, width: w * 0.27, height: h * 0.17,
              child: _isHidden(bR2) ? const SizedBox.shrink() : _shoulderZone('R2', bR2, u, true)),
          Positioned(right: 0, top: h * 0.17, width: w * 0.22, height: h * 0.15,
              child: _isHidden(bR1) ? const SizedBox.shrink() : _shoulderZone('R1', bR1, u, true)),
          // قفل السرعة جنب R1 وR2 — دوسة يقفل شغال على طول، ودوسة يفك
          Positioned(right: w * 0.275, top: h * 0.02,
              child: _isHidden(bR2) ? const SizedBox.shrink() : _lockBtn(bR2, _lockR2, u)),
          Positioned(right: w * 0.225, top: h * 0.185,
              child: _isHidden(bR1) ? const SizedBox.shrink() : _lockBtn(bR1, _lockR1, u)),
          // شريط الحالة فوق في النص
          Positioned(
            top: 6, left: w * 0.30, right: w * 0.30,
            child: _statusBar(),
          ),
          // تبديل سريع: الشكل + البروفايل + الإعدادات
          Positioned(
            top: 36, left: w * 0.30, right: w * 0.30,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              _quickChip(real ? 'الشكل: حقيقي' : 'الشكل: مسطح',
                  Icons.sports_esports, () {
                setState(() => _shape = real ? 0 : 1);
                _save();
              }),
              const SizedBox(width: 6),
              _quickChip(_profile.name, Icons.gamepad, () {
                setState(() =>
                    _applyProfile((_profileIdx + 1) % _profiles.length));
                _save();
                if (_vibrate) HapticFeedback.selectionClick();
              }),
              if (_feat.mouseOn) ...[
                const SizedBox(width: 6),
                _quickChip('ماوس وكيبورد', Icons.mouse, _enterMouseMode),
              ],
              GestureDetector(
                onLongPress: _enterEditLayout,
                child: IconButton(
                  icon: const Icon(Icons.settings,
                      color: Colors.white54, size: 22),
                  onPressed: () => _openSetup(),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ]),
          ),
          if (!real) ...[
            // الأسهم شمال
            Positioned(left: w * 0.045, top: h * 0.34, child: _draggable('dpad', 'الأسهم', _dpad(dpad))),
            // أزرار بلايستيشن يمين (معيّن)
            Positioned(right: w * 0.045, top: h * 0.30, child: _draggable('face', 'أزرار بلايستيشن', _faceButtons(face))),
            // العصايتين تحت
            Positioned(left: w * 0.20, bottom: h * 0.045,
                child: _draggable('lstick', 'عصاية شمال', _stick(stick, true))),
            Positioned(right: w * 0.20, bottom: h * 0.045,
                child: _draggable('rstick', 'عصاية يمين', _stick(stick, false))),
            // Select / PS / Start في النص تحت
            Positioned(
              bottom: h * 0.05, left: w * 0.40, right: w * 0.40,
              child: _draggable('center', 'SELECT/PS/START',
                  Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _smallBtn('SELECT', bSelect, u),
                _smallBtn('PS', bPs, u),
                _smallBtn('START', bStart, u),
              ])),
            ),
            // L3 / R3 صغيرين جنب العصايات
            Positioned(left: w * 0.20 + stick + 6, bottom: h * 0.045,
                child: _draggable('l3', 'L3', _smallBtn('L3', bL3, u))),
            Positioned(right: w * 0.20 + stick + 6, bottom: h * 0.045,
                child: _draggable('r3', 'R3', _smallBtn('R3', bR3, u))),
          ] else ...[
            // الشكل الحقيقي: الأماكن الطبيعية على جسم الدراع المرسوم
            Positioned(left: w * 0.085, top: h * 0.335, child: _draggable('dpad', 'الأسهم', _dpad(dpad))),
            Positioned(right: w * 0.085, top: h * 0.30, child: _draggable('face', 'أزرار بلايستيشن', _faceButtons(face))),
            Positioned(left: w * 0.235, bottom: h * 0.075,
                child: _draggable('lstick', 'عصاية شمال', _stick(stick, true))),
            Positioned(right: w * 0.235, bottom: h * 0.075,
                child: _draggable('rstick', 'عصاية يمين', _stick(stick, false))),
            Positioned(
              top: h * 0.36, left: w * 0.40, right: w * 0.40,
              child: _draggable('center', 'SELECT/PS/START',
                  Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _smallBtn('SELECT', bSelect, u),
                _smallBtn('PS', bPs, u),
                _smallBtn('START', bStart, u),
              ])),
            ),
            Positioned(left: w * 0.235 + stick + 6, bottom: h * 0.075,
                child: _draggable('l3', 'L3', _smallBtn('L3', bL3, u))),
            Positioned(right: w * 0.235 + stick + 6, bottom: h * 0.075,
                child: _draggable('r3', 'R3', _smallBtn('R3', bR3, u))),
          ],
          // بانر التحديث فوق في النص (تحت أزرار التبديل السريع)
          Positioned(
            top: 74, left: w * 0.24, right: w * 0.24,
            child: const Directionality(
                textDirection: TextDirection.rtl, child: UpdBannerBar()),
          ),
          // اختصارات PES — أربعة أزرار في النص بين العصايتين
          if (_feat.pesOn && !_editLayout)
            Positioned(
              bottom: h * 0.16,
              left: w * (real ? 0.405 : 0.385),
              right: w * (real ? 0.405 : 0.385),
              child: _pesShortcuts(u),
            ),
          // زرار الكومبو — بيظهر بس لو الميزة شغالة (بيطلع فوق لو PES شغالة)
          if (_feat.comboOn && !_editLayout)
            Positioned(
              bottom: h * (_feat.pesOn ? 0.36 : 0.17),
              left: w * 0.42, right: w * 0.42,
              child: Center(child: _comboBtn(u)),
            ),
          if (_editLayout) _editBanner(w, h),
          if (_testMode) _testOverlay(w, h),
        ]);
      }),
    );
  }

  // مجموعة أزرار قابلة للسحب في وضع الترتيب — الإزاحة نسبة من الشاشة
  // وبتتحفظ لكل شكل لوحده. بره وضع الترتيب بتتطبق الإزاحة بس.
  Widget _draggable(String id, String label, Widget child) {
    final off = _layout[_shape]?[id] ?? const [0.0, 0.0];
    final moved = Transform.translate(
        offset: Offset(off[0] * _lastW, off[1] * _lastH), child: child);
    if (!_editLayout) return moved;
    return Transform.translate(
      offset: Offset(off[0] * _lastW, off[1] * _lastH),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (d) {
          setState(() {
            final cur = _layout[_shape]?[id] ?? [0.0, 0.0];
            _layout[_shape] ??= {};
            _layout[_shape]![id] = [
              (cur[0] + d.delta.dx / _lastW).clamp(-0.4, 0.4).toDouble(),
              (cur[1] + d.delta.dy / _lastH).clamp(-0.4, 0.4).toDouble(),
            ];
          });
        },
        child: Container(
          decoration: BoxDecoration(
            border: Border.all(color: const Color(0xFFA0FF3C), width: 1.6),
            borderRadius: BorderRadius.circular(14),
            color: const Color(0xFFA0FF3C).withValues(alpha: 0.08),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: const BoxDecoration(
                color: Color(0xFFA0FF3C),
                borderRadius: BorderRadius.vertical(bottom: Radius.circular(8)),
              ),
              child: Text('⠿ $label',
                  style: const TextStyle(
                      color: Colors.black87,
                      fontSize: 11,
                      fontWeight: FontWeight.bold)),
            ),
            IgnorePointer(child: child),
          ]),
        ),
      ),
    );
  }

  Widget _editBanner(double w, double h) {
    return Positioned(
      top: 74, left: w * 0.22, right: w * 0.22,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFA0FF3C)),
        ),
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Flexible(
              child: Text('ترتيب الأزرار — اسحب كل مجموعة لمكانها (بيتحفظ للشكل ده)',
                  style: TextStyle(color: Colors.white, fontSize: 12.5)),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: () {
                setState(() => _layout[_shape] = {});
                _save();
              },
              child: const Text('رجوع للأصلي'),
            ),
            const SizedBox(width: 6),
            FilledButton(
              onPressed: _exitEditLayout,
              child: const Text('حفظ وخلصت'),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _comboBtn(double u) {
    final running = _comboTimer != null;
    final empty = _feat.combo.isEmpty;
    return GestureDetector(
      onTap: empty ? () => _openSetup() : _toggleCombo,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: u * 0.045, vertical: u * 0.022),
        decoration: BoxDecoration(
          color: running
              ? const Color(0xFFA0FF3C)
              : Colors.white24.withValues(alpha: _opacity * 0.4),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(
              color: running ? const Color(0xFFA0FF3C) : Colors.white54,
              width: running ? 2.4 : 1.4),
        ),
        child: Text(
          empty
              ? 'كومبو — اعمله من الإعدادات'
              : running
                  ? 'الكومبو شغال… دوس للإيقاف'
                  : 'كومبو ⚡',
          style: TextStyle(
              color: running ? Colors.black87 : Colors.white,
              fontWeight: FontWeight.bold,
              fontSize: u * 0.034),
        ),
      ),
    );
  }

  Widget _pesShortcuts(double u) {
    Widget row(PesShortcut a, PesShortcut b) => Row(children: [
          Expanded(child: _pesBtn(a, u)),
          const SizedBox(width: 6),
          Expanded(child: _pesBtn(b, u)),
        ]);
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        row(kPesShortcuts[0], kPesShortcuts[1]),
        const SizedBox(height: 6),
        row(kPesShortcuts[2], kPesShortcuts[3]),
      ]),
    );
  }

  Widget _pesBtn(PesShortcut sc, double u) {
    final down = _pesHeld[sc.id]?.isNotEmpty ?? false;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _pesPress(sc, e.pointer, true),
      onPointerUp: (e) => _pesPress(sc, e.pointer, false),
      onPointerCancel: (e) => _pesPress(sc, e.pointer, false),
      child: _pressScaled(
        down,
        Container(
          height: u * 0.078,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: down
                ? const Color(0xFFA0FF3C).withValues(alpha: 0.92)
                : Colors.white24.withValues(alpha: _opacity * 0.4),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
                color: down ? const Color(0xFFA0FF3C) : Colors.white54,
                width: down ? 2.4 : 1.4),
          ),
          child: Text(sc.label,
              style: TextStyle(
                  color: down ? Colors.black87 : Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: u * 0.03)),
        ),
      ),
    );
  }

  // ---------------------------------------------------------- شاشة الماوس والكيبورد
  Widget _mouseScreen(double w, double h) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
          child: Row(children: [
            _quickChip('رجوع للدراع', Icons.sports_esports, _exitMouseMode),
            const SizedBox(width: 8),
            Expanded(child: _statusBar()),
          ]),
        ),
        Expanded(
          flex: 5,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) {
                if (_mousePointers.isEmpty) {
                  _mouseDownAt = DateTime.now();
                  _mouseMoved = 0;
                  _mouseMaxPointers = 0;
                }
                _mousePointers[e.pointer] = e.localPosition;
                if (_mousePointers.length > _mouseMaxPointers) {
                  _mouseMaxPointers = _mousePointers.length;
                }
              },
              onPointerMove: (e) {
                final prev = _mousePointers[e.pointer];
                if (prev == null) return;
                final d = e.localPosition - prev;
                _mousePointers[e.pointer] = e.localPosition;
                _mouseMoved += d.distance;
                if (_mousePointers.length >= 2) {
                  // سحب بإصبعين = سكرول
                  if (d.dy.abs() > 0.5) _mouseSend(wheel: -d.dy / 12);
                } else {
                  _mouseSend(dx: d.dx * 1.8, dy: d.dy * 1.8);
                }
              },
              onPointerUp: (e) {
                _mousePointers.remove(e.pointer);
                if (_mousePointers.isNotEmpty) return;
                final quick =
                    DateTime.now().difference(_mouseDownAt).inMilliseconds < 260;
                if (quick && _mouseMoved < 14) {
                  // دوسة = كليك شمال، دوسة بإصبعين = كليك يمين
                  final btn = _mouseMaxPointers >= 2 ? 1 : 0;
                  _mouseSend(btn: btn, down: true);
                  Timer(const Duration(milliseconds: 70),
                      () => _mouseSend(btn: btn, down: false));
                  if (_vibrate) HapticFeedback.lightImpact();
                }
              },
              onPointerCancel: (e) => _mousePointers.remove(e.pointer),
              child: Container(
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.white24),
                ),
                alignment: Alignment.center,
                child: const Text(
                    'لوحة لمس — حرّك صباعك يحرّك مؤشر الكمبيوتر\n'
                    'دوسة = كليك شمال • دوسة بإصبعين = كليك يمين • سحب بإصبعين = سكرول',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white38, fontSize: 13)),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
          child: Row(children: [
            Expanded(child: _mouseHoldBtn('كليك شمال (امسك للسحب)', 0)),
            const SizedBox(width: 8),
            Expanded(child: _mouseHoldBtn('كليك يمين', 1)),
          ]),
        ),
        // مفاتيح خاصة: المعدِّلات (Ctrl/Alt/Shift/Win) بتتثبت بدوسة وتتفك بدوسة
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Wrap(spacing: 6, runSpacing: 6, children: [
            for (final e in kSpecialKeys.entries) _specialKeyBtn(e.key, e.value),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
          child: Row(children: [
            Expanded(
              child: TextField(
                controller: _mouseText,
                decoration: const InputDecoration(
                  labelText: 'اكتب هنا وابعت للكمبيوتر',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                onSubmitted: (v) {
                  _textSend(v);
                  _mouseText.clear();
                },
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () {
                _textSend(_mouseText.text);
                _mouseText.clear();
              },
              child: const Text('ابعت النص'),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _mouseHoldBtn(String label, int btn) {
    return Listener(
      onPointerDown: (_) {
        _mouseSend(btn: btn, down: true);
        if (_vibrate) HapticFeedback.lightImpact();
      },
      onPointerUp: (_) => _mouseSend(btn: btn, down: false),
      onPointerCancel: (_) => _mouseSend(btn: btn, down: false),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white10,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white24),
        ),
        alignment: Alignment.center,
        child: Text(label, style: const TextStyle(color: Colors.white70)),
      ),
    );
  }

  Widget _specialKeyBtn(String key, String label) {
    final held = _heldModifiers.contains(key);
    return GestureDetector(
      onTap: () {
        if (kModifierKeys.contains(key)) {
          setState(() {
            if (held) {
              _heldModifiers.remove(key);
              _keySend(key, false);
            } else {
              _heldModifiers.add(key);
              _keySend(key, true);
            }
          });
        } else {
          _keySend(key, true);
          Timer(const Duration(milliseconds: 90), () => _keySend(key, false));
        }
        if (_vibrate) HapticFeedback.lightImpact();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        decoration: BoxDecoration(
          color: held ? const Color(0xFFA0FF3C) : Colors.white10,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
              color: held ? const Color(0xFFA0FF3C) : Colors.white24),
        ),
        child: Text(label,
            style: TextStyle(
                color: held ? Colors.black87 : Colors.white70,
                fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _quickChip(String label, IconData icon, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white10,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white24),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 14, color: Colors.white70),
          const SizedBox(width: 4),
          Text(label,
              style: const TextStyle(color: Colors.white70, fontSize: 12)),
        ]),
      ),
    );
  }

  // شاشة اختبار الأزرار: عرض لحظي بس — الإرسال للكمبيوتر واقف طول ما هي مفتوحة
  Widget _testOverlay(double w, double h) {
    final held = [
      for (final e in _held.entries)
        if (e.value.isNotEmpty) kBtnNames[e.key] ?? (e.key == bPs ? 'PS' : '${e.key}')
    ];
    String ax(double v) => v.toStringAsFixed(2);
    return Positioned(
      top: h * 0.16, left: w * 0.32, right: w * 0.32,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.82),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFA0FF3C)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('اختبار الأزرار — من غير إرسال للكمبيوتر',
              style: TextStyle(
                  color: Color(0xFFA0FF3C), fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text(
              held.isEmpty ? 'دوس أي زرار أو حرّك عصاية…' : held.join(' + '),
              style: const TextStyle(color: Colors.white, fontSize: 15),
              textAlign: TextAlign.center),
          Text(
              'شمال (${ax(_slx)}, ${ax(_sly)})   يمين (${ax(_srx)}, ${ax(_sry)})',
              style: const TextStyle(color: Colors.white70, fontSize: 12.5)),
          if (_lastTestBit >= 0)
            Text('آخر زرار: ${kBtnNames[_lastTestBit] ?? 'PS'}',
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
          TextButton(
            onPressed: () {
              setState(() => _testMode = false);
              _lastSent = '';
              _ping();
            },
            child: const Text('خلصت الاختبار — ارجع للعب'),
          ),
        ]),
      ),
    );
  }

  Widget _statusBar() {
    final ok = _paired && _seenPc && _driverOk;
    final warn = _paired && _seenPc && !_driverOk;
    final color = ok ? Colors.greenAccent : (warn ? Colors.amber : Colors.redAccent);
    final who = _player > 0 ? ' • ${playerLabel(_player, _maxPlayers)}' : '';
    final lag = _rttMs != null && _seenPc ? ' • ${_rttMs}ms' : '';
    final text = _testMode
        ? 'وضع اختبار الأزرار (من غير إرسال)'
        : !_paired
            ? (_pairMsg.isEmpty ? 'مش مربوط — بدوّر على الكمبيوتر…' : _pairMsg)
            : _padFull
                ? 'اللاعبين اكتملوا على الكمبيوتر${_maxPlayers > 0 ? ' ($_maxPlayers)' : ''} — استنى حد يفصل'
                : !_seenPc
                    ? 'مش شايف الكمبيوتر — نفس الواي فاي؟'
                    : !_driverOk
                        ? 'الكمبيوتر شايفك بس تعريف الدراع ناقص$who$lag'
                        : 'متصل بـ ${_pcName.isEmpty ? _ip : _pcName} ✓$who$lag';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white10,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 9, height: 9,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 7),
        Flexible(child: Text(text,
            style: const TextStyle(color: Colors.white70, fontSize: 12.5),
            overflow: TextOverflow.ellipsis)),
      ]),
    );
  }

  Widget _btn(int bit, double size, Widget child,
      {Color? ring, bool round = true, double? width}) {
    final down = _bitDown(bit);
    final real = _shape == 1;
    return Listener(
      onPointerDown: (e) => _press(bit, e.pointer, true),
      onPointerUp: (e) => _press(bit, e.pointer, false),
      onPointerCancel: (e) => _press(bit, e.pointer, false),
      child: _pressScaled(down, Container(
        width: width ?? size,
        height: size,
        decoration: BoxDecoration(
          color: real
              ? (down
                  ? const Color(0xFFA0FF3C).withValues(alpha: 0.85)
                  : const Color(0xFF14181D).withValues(alpha: _opacity))
              : (down ? Colors.white : Colors.white24)
                  .withValues(alpha: down ? 0.85 : _opacity * 0.35),
          shape: round ? BoxShape.circle : BoxShape.rectangle,
          borderRadius: round ? null : BorderRadius.circular(size * 0.28),
          border: Border.all(
              color: (ring ??
                      (real ? const Color(0xFFA0FF3C) : Colors.white54))
                  .withValues(alpha: _opacity),
              width: down ? 3 : 1.6),
          boxShadow: real
              ? [
                  BoxShadow(
                      color: const Color(0xFFA0FF3C)
                          .withValues(alpha: down ? 0.55 : 0.18),
                      blurRadius: down ? 16 : 7)
                ]
              : null,
        ),
        alignment: Alignment.center,
        child: child,
      )),
    );
  }

  Widget _lockBtn(int bit, bool locked, double u) {
    return GestureDetector(
      onTap: () {
        setState(() {
          if (bit == bR1) _lockR1 = !_lockR1;
          if (bit == bR2) _lockR2 = !_lockR2;
        });
        if (_vibrate) HapticFeedback.mediumImpact();
        _save();
      },
      child: Container(
        width: u * 0.085, height: u * 0.085,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: locked
              ? const Color(0xFFA0FF3C).withValues(alpha: 0.9)
              : Colors.white24.withValues(alpha: _opacity * 0.35),
          border: Border.all(
              color: locked ? const Color(0xFFA0FF3C) : Colors.white54,
              width: locked ? 2.4 : 1.4),
        ),
        alignment: Alignment.center,
        child: Icon(locked ? Icons.lock : Icons.lock_open,
            size: u * 0.045,
            color: locked ? Colors.black87 : Colors.white70),
      ),
    );
  }

  // منطقة لمس كتف كبيرة ممتدة على الحافة، والزرار المرسوم أصغر منها ومحاذي للركن
  Widget _shoulderZone(String label, int bit, double u, bool rightSide) {
    final locked = (bit == bR1 && _lockR1) || (bit == bR2 && _lockR2);
    final down = _bitDown(bit) || locked;
    final real = _shape == 1;
    final pillH = u * 0.095;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _press(bit, e.pointer, true),
      onPointerUp: (e) => _press(bit, e.pointer, false),
      onPointerCancel: (e) => _press(bit, e.pointer, false),
      child: Container(
        color: Colors.transparent,
        alignment: rightSide ? Alignment.topRight : Alignment.topLeft,
        padding: EdgeInsets.only(
            top: 6, left: rightSide ? 0 : 8, right: rightSide ? 8 : 0),
        child: _pressScaled(down, Container(
          width: u * 0.30,
          height: pillH,
          decoration: BoxDecoration(
            color: real
                ? (down
                    ? const Color(0xFFA0FF3C).withValues(alpha: 0.9)
                    : const Color(0xFF14181D).withValues(alpha: _opacity))
                : (down ? Colors.white : Colors.white24)
                    .withValues(alpha: down ? 0.85 : _opacity * 0.35),
            borderRadius: BorderRadius.circular(pillH * 0.35),
            border: Border.all(
                color: (real ? const Color(0xFFA0FF3C) : Colors.white54)
                    .withValues(alpha: _opacity),
                width: 1.6),
            boxShadow: real
                ? [
                    BoxShadow(
                        color: const Color(0xFFA0FF3C)
                            .withValues(alpha: down ? 0.55 : 0.18),
                        blurRadius: down ? 16 : 7)
                  ]
                : null,
          ),
          alignment: Alignment.center,
          child: Text(locked ? '$label 🔒' : label,
              style: TextStyle(
                  color: down
                      ? Colors.black87
                      : (real ? const Color(0xFFC6FF7A) : Colors.white),
                  fontWeight: FontWeight.bold,
                  fontSize: pillH * 0.42)),
        )),
      ),
    );
  }

  Widget _smallBtn(String label, int bit, double u) {
    if (_isHidden(bit)) return SizedBox(width: u * 0.09, height: u * 0.05);
    final down = _bitDown(bit);
    return Listener(
      onPointerDown: (e) => _press(bit, e.pointer, true),
      onPointerUp: (e) => _press(bit, e.pointer, false),
      onPointerCancel: (e) => _press(bit, e.pointer, false),
      child: _pressScaled(down, Container(
        padding: EdgeInsets.symmetric(horizontal: u * 0.028, vertical: u * 0.016),
        decoration: BoxDecoration(
          color: (down ? Colors.white : Colors.white24)
              .withValues(alpha: down ? 0.85 : _opacity * 0.35),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white54.withValues(alpha: _opacity)),
        ),
        child: Text(label,
            style: TextStyle(
                color: down ? Colors.black87 : Colors.white70,
                fontSize: u * 0.03, fontWeight: FontWeight.bold)),
      )),
    );
  }

  Widget _dpad(double s) {
    Widget cell(int? bit, IconData? icon) => bit == null || _isHidden(bit)
        ? SizedBox(width: s, height: s)
        : _btn(bit, s, Icon(icon, color: Colors.white, size: s * 0.55),
            round: false);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Row(mainAxisSize: MainAxisSize.min,
          children: [cell(null, null), cell(bUp, Icons.keyboard_arrow_up), cell(null, null)]),
      Row(mainAxisSize: MainAxisSize.min, children: [
        cell(bLeft, Icons.keyboard_arrow_left),
        SizedBox(width: s, height: s),
        cell(bRight, Icons.keyboard_arrow_right),
      ]),
      Row(mainAxisSize: MainAxisSize.min,
          children: [cell(null, null), cell(bDown, Icons.keyboard_arrow_down), cell(null, null)]),
    ]);
  }

  Widget _faceButtons(double s) {
    // مثلث فوق (أخضر)، دايرة يمين (أحمر)، إكس تحت (أزرق)، مربع شمال (وردي)
    Widget fb(int bit, String glyph, Color c) => _isHidden(bit)
        ? SizedBox(width: s, height: s)
        : _btn(
            bit, s,
            Text(glyph, style: TextStyle(color: c, fontSize: s * 0.52, fontWeight: FontWeight.bold)),
            ring: c,
          );
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Row(mainAxisSize: MainAxisSize.min,
          children: [SizedBox(width: s), fb(bTriangle, '△', const Color(0xFF3DDC84)), SizedBox(width: s)]),
      Row(mainAxisSize: MainAxisSize.min, children: [
        fb(bSquare, '□', const Color(0xFFF48FB1)),
        SizedBox(width: s),
        fb(bCircle, '○', const Color(0xFFFF5252)),
      ]),
      Row(mainAxisSize: MainAxisSize.min,
          children: [SizedBox(width: s), fb(bCross, '✕', const Color(0xFF64B5F6)), SizedBox(width: s)]),
    ]);
  }

  Widget _stick(double size, bool left) {
    // العرض بيبين تأثير الميل/الجيروسكوب على العصاية كمان
    final x = left
        ? (_lx + (_feat.steeringOn ? _tiltX : 0)).clamp(-1.0, 1.0).toDouble()
        : (_rx + (_feat.gyroOn ? _gyroX : 0)).clamp(-1.0, 1.0).toDouble();
    final y = left
        ? _ly
        : (_ry + (_feat.gyroOn ? _gyroY : 0)).clamp(-1.0, 1.0).toDouble();
    final r = size / 2;
    return _Stick(
      size: size,
      knobX: x, knobY: y,
      opacity: _opacity,
      real: _shape == 1,
      onMove: (vx, vy) => setState(() {
        if (left) { _lx = vx; _ly = vy; } else { _rx = vx; _ry = vy; }
      }),
      onTapPress: () => _pulse(left ? bL3 : bR3),
      radius: r,
    );
  }


  // ---------------------------------------------------------- وسيط للضيف
  // موبايل أحمد على واي فاي البيت وفاتح هوت سبوت: الضيف يوصل بالهوت سبوت بس،
  // وموبايل أحمد يستقبل دراعه ويوصّله للكمبيوتر. الضيف بيشوف الوسيط كأنه
  // الكمبيوتر (اكتشاف + طلب ربط بيعدي للكمبيوتر الحقيقي للموافقة مرة واحدة)،
  // وحزم الدراع بتعدي زي ما هي بتوكن الضيف، فالكمبيوتر يديله خانة لاعب لوحده.
  RawDatagramSocket? _relayDisc, _relayPad;
  HttpServer? _relayHttp;
  final Map<String, RawDatagramSocket> _relayOut = {}; // توكن الضيف -> سوكيت للكمبيوتر
  final Map<String, InternetAddress> _relayGuestAddr = {};
  final Map<String, int> _relayGuestPort = {};

  Future<void> _relaySync() async {
    final want = _feat.relayOn && _paired;
    if (!want) {
      _relayDisc?.close(); _relayDisc = null;
      _relayPad?.close(); _relayPad = null;
      await _relayHttp?.close(force: true); _relayHttp = null;
      for (final o in _relayOut.values) { o.close(); }
      _relayOut.clear();
      return;
    }
    if (_relayDisc != null) return; // شغال أصلًا
    try {
      _relayDisc = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kDiscoverPort);
      _relayDisc!.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = _relayDisc?.receive();
        if (dg == null) return;
        if (utf8.decode(dg.data, allowMalformed: true).trim() != 'A2R-PC?') return;
        final reply = jsonEncode({'a2r': 'pc', 'name': 'وسيط A2R PAD', 'port': kHttpPort,
            'caps': 'pad,relay', 'pad_port': kPadPort, 'pad_max': 4, 'pad_input': true});
        _relayDisc?.send(utf8.encode(reply), dg.address, dg.port);
      });
    } catch (_) { _relayDisc = null; }
    try {
      _relayPad = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kPadPort);
      _relayPad!.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = _relayPad?.receive();
        if (dg != null) _relayForward(dg);
      });
    } catch (_) { _relayPad = null; }
    try {
      _relayHttp = await HttpServer.bind(InternetAddress.anyIPv4, kHttpPort);
      _relayHttp!.listen(_relayHttpReq);
    } catch (_) { _relayHttp = null; }
  }

  Future<void> _relayForward(Datagram dg) async {
    if (!_paired) return;
    String tok;
    try {
      final d = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      tok = (d['tok'] ?? '').toString();
    } catch (_) { return; }
    if (tok.isEmpty || tok == _token) return; // حزم الضيف بس، مش حزمي أنا
    _relayGuestAddr[tok] = dg.address;
    _relayGuestPort[tok] = dg.port;
    var out = _relayOut[tok];
    if (out == null) {
      if (_relayOut.length >= 4) return;
      try {
        out = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      } catch (_) { return; }
      _relayOut[tok] = out;
      out.listen((e) {
        if (e != RawSocketEvent.read) return;
        final back = out!.receive();
        final ga = _relayGuestAddr[tok];
        final gp = _relayGuestPort[tok];
        if (back != null && ga != null && gp != null) {
          _relayPad?.send(back.data, ga, gp); // اهتزاز/pong راجع للضيف
        }
      });
    }
    try {
      out.send(dg.data, InternetAddress(_ip), kPadPort);
    } catch (_) {}
  }

  // طلبات الضيف HTTP (ربط/حالة) بتعدي للكمبيوتر الحقيقي زي ما هي
  Future<void> _relayHttpReq(HttpRequest req) async {
    try {
      final body = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final out = await c.openUrl(req.method,
          Uri.parse('http://$_ip:$kHttpPort${req.uri.path}'));
      final tok = req.headers.value('x-a2r-token');
      if (tok != null) out.headers.set('X-A2R-Token', tok);
      if (body.isNotEmpty) {
        out.headers.contentType = ContentType.json;
        out.add(body);
      }
      final res = await out.close().timeout(const Duration(seconds: 5));
      final txt = await res.transform(utf8.decoder).join();
      c.close(force: true);
      req.response.statusCode = res.statusCode;
      req.response.headers.contentType = ContentType.json;
      req.response.write(txt);
    } catch (_) {
      req.response.statusCode = 502;
      req.response.write(jsonEncode({'state': 'asking'}));
    }
    await req.response.close();
  }

  // ---------------------------------------------------------- الإعدادات/الربط
  Future<void> _openSetup({bool first = false}) async {
    _sendBye();
    await showDialog<void>(
      context: context,
      barrierDismissible: !first || _paired,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: _SetupDialog(
          paired: _paired,
          pcName: _pcName, ip: _ip,
          driverOk: _driverOk, driverWhy: _driverWhy, seenPc: _seenPc,
          scale: _scale, opacity: _opacity, vibrate: _vibrate,
          discover: _discover,
          pair: _pair,
          onSettings: (scale, opacity, vibrate) {
            setState(() { _scale = scale; _opacity = opacity; _vibrate = vibrate; });
            _save();
          },
          shape: _shape,
          onShape: (v) { setState(() => _shape = v); _save(); },
          gameRumble: _gameRumble,
          onGameRumble: (v) { setState(() => _gameRumble = v); _save(); },
          profiles: _profiles,
          profileIdx: _profileIdx,
          onProfiles: (list, idx) {
            setState(() {
              _profiles = list;
              _applyProfile(idx);
            });
            _save();
          },
          player: _player, players: _players, maxPlayers: _maxPlayers,
          rttMs: _rttMs,
          feat: _feat,
          sensorInfo: _sensorInfo,
          onFeat: () {
            // أي مفتاح اتغيّر: طبّق فورًا واحفظ
            if (!_feat.comboOn) _stopCombo();
            if (!_feat.pesOn) _stopPesShortcuts();
            if (!_feat.mouseOn && _mouseMode) _mouseMode = false;
            setState(() {});
            _sensorsSync();
            _applyBattery();
            _relaySync();
            _save();
          },
          onEditLayout: _enterEditLayout,
          onResetLayout: () {
            setState(() => _layout[_shape] = {});
            _save();
          },
          onTest: () {
            _sendBye();
            _stopPesShortcuts();
            setState(() { _testMode = true; _lastTestBit = -1; });
          },
          onForget: () async {
            _sendBye();
            setState(() { _ip = ''; _token = ''; _pcName = ''; _seenPc = false; });
            _relaySync();
            await _save();
          },
        ),
      ),
    );
    _pollStatus();
  }
}


// جسم دراع بلايستيشن مرسوم: أسود لامع بمقابض منحنية وحواف فسفورية زي الأيقونة.
// الرسم خلفية بس — اللمس على الأزرار اللي فوقه (مناطقها أكبر من رسمها).
class _RealPadPainter extends CustomPainter {
  final double opacity;
  const _RealPadPainter(this.opacity);
  static const _phos = Color(0xFFA0FF3C);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    // جسم الدراع: سطح علوي عريض ومقبضين نازلين منحنيين لبره
    final body = Path()
      ..moveTo(w * 0.16, h * 0.20)
      ..quadraticBezierTo(w * 0.50, h * 0.10, w * 0.84, h * 0.20)
      ..quadraticBezierTo(w * 0.96, h * 0.26, w * 0.965, h * 0.48)
      ..quadraticBezierTo(w * 0.975, h * 0.78, w * 0.915, h * 0.94)
      ..quadraticBezierTo(w * 0.875, h * 1.0, w * 0.815, h * 0.92)
      ..quadraticBezierTo(w * 0.72, h * 0.80, w * 0.62, h * 0.78)
      ..quadraticBezierTo(w * 0.50, h * 0.84, w * 0.38, h * 0.78)
      ..quadraticBezierTo(w * 0.28, h * 0.80, w * 0.185, h * 0.92)
      ..quadraticBezierTo(w * 0.125, h * 1.0, w * 0.085, h * 0.94)
      ..quadraticBezierTo(w * 0.025, h * 0.78, w * 0.035, h * 0.48)
      ..quadraticBezierTo(w * 0.04, h * 0.26, w * 0.16, h * 0.20)
      ..close();
    final fill = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF2A313A), Color(0xFF0C0F13), Color(0xFF050607)],
        stops: [0, 0.45, 1],
      ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawShadow(body, _phos.withValues(alpha: 0.35), 18, true);
    canvas.drawPath(body, fill);
    // لمعة علوية
    final gloss = Path()
      ..moveTo(w * 0.18, h * 0.22)
      ..quadraticBezierTo(w * 0.50, h * 0.13, w * 0.82, h * 0.22)
      ..quadraticBezierTo(w * 0.50, h * 0.30, w * 0.18, h * 0.22)
      ..close();
    canvas.drawPath(
        gloss, Paint()..color = Colors.white.withValues(alpha: 0.07));
    // حافة فسفورية
    canvas.drawPath(
        body,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..color = _phos.withValues(alpha: opacity * 0.85));
    // خط فسفوري داخلي على المقابض
    for (final sgn in [-1, 1]) {
      final cx = w * (sgn < 0 ? 0.115 : 0.885);
      final grip = Path()
        ..moveTo(cx, h * 0.52)
        ..quadraticBezierTo(
            cx + sgn * w * 0.012, h * 0.75, cx - sgn * w * 0.01, h * 0.90);
      canvas.drawPath(
          grip,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = _phos.withValues(alpha: opacity * 0.4));
    }
    // قواعد العصايات (حلقات فسفورية تحت العصايات نفسها)
    for (final c in [
      Offset(w * 0.235 + h * 0.17, h * 0.755),
      Offset(w * 0.765 - h * 0.17, h * 0.755)
    ]) {
      canvas.drawCircle(
          c,
          h * 0.185,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6
            ..color = _phos.withValues(alpha: opacity * 0.35));
    }
    // لوحة لمس في النص فوق (شكل بلايستيشن) + شريط نور
    final plate = RRect.fromRectAndRadius(
        Rect.fromCenter(
            center: Offset(w * 0.5, h * 0.27), width: w * 0.20, height: h * 0.13),
        const Radius.circular(10));
    canvas.drawRRect(
        plate, Paint()..color = const Color(0xFF11161C).withValues(alpha: opacity));
    canvas.drawRRect(
        plate,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = _phos.withValues(alpha: opacity * 0.5));
    canvas.drawLine(
        Offset(w * 0.43, h * 0.205),
        Offset(w * 0.57, h * 0.205),
        Paint()
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round
          ..color = _phos.withValues(alpha: opacity * 0.9));
  }

  @override
  bool shouldRepaint(_RealPadPainter old) => old.opacity != opacity;
}

class _Stick extends StatefulWidget {
  final double size, knobX, knobY, opacity, radius;
  final bool real;
  final void Function(double, double) onMove;
  final VoidCallback onTapPress;
  const _Stick({required this.size, required this.knobX, required this.knobY,
      required this.opacity, required this.radius, this.real = false,
      required this.onMove, required this.onTapPress});
  @override
  State<_Stick> createState() => _StickState();
}

class _StickState extends State<_Stick> {
  int? _pointer;
  Offset _start = Offset.zero;
  DateTime _downAt = DateTime.now();
  bool _moved = false;

  void _update(Offset local) {
    final c = Offset(widget.radius, widget.radius);
    var d = local - c;
    final maxR = widget.radius * 0.72;
    if (d.distance > maxR) d = d / d.distance * maxR;
    // خام — المنطقة الميتة والحساسية بيطبقوا في shapeAxis قبل الإرسال
    final vx = d.dx / maxR, vy = d.dy / maxR;
    widget.onMove(vx.clamp(-1, 1).toDouble(), vy.clamp(-1, 1).toDouble());
  }

  @override
  Widget build(BuildContext context) {
    final knob = widget.size * 0.46;
    final off = Offset(widget.knobX, widget.knobY) * widget.radius * 0.72;
    return Listener(
      onPointerDown: (e) {
        if (_pointer != null) return;
        _pointer = e.pointer;
        _start = e.localPosition;
        _downAt = DateTime.now();
        _moved = false;
        _update(e.localPosition);
      },
      onPointerMove: (e) {
        if (e.pointer != _pointer) return;
        if ((e.localPosition - _start).distance > 10) _moved = true;
        _update(e.localPosition);
      },
      onPointerUp: (e) {
        if (e.pointer != _pointer) return;
        _pointer = null;
        widget.onMove(0, 0);
        // دوسة سريعة من غير تحريك = L3/R3
        if (!_moved && DateTime.now().difference(_downAt).inMilliseconds < 280) {
          widget.onTapPress();
        }
      },
      onPointerCancel: (e) {
        if (e.pointer != _pointer) return;
        _pointer = null;
        widget.onMove(0, 0);
      },
      child: Container(
        width: widget.size, height: widget.size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: widget.real
              ? const Color(0xFF0B0E11).withValues(alpha: widget.opacity)
              : Colors.white.withValues(alpha: widget.opacity * 0.10),
          border: Border.all(
              color: (widget.real
                      ? const Color(0xFFA0FF3C)
                      : Colors.white54)
                  .withValues(alpha: widget.opacity),
              width: 1.6),
        ),
        child: Center(
          child: Transform.translate(
            offset: off,
            child: Container(
              width: knob, height: knob,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: widget.real
                    ? const RadialGradient(
                        center: Alignment(-0.35, -0.4),
                        colors: [Color(0xFF3A424C), Color(0xFF11151A)])
                    : null,
                color: widget.real
                    ? null
                    : Colors.white.withValues(alpha: widget.opacity * 0.45),
                border: Border.all(
                    color: widget.real
                        ? const Color(0xFFA0FF3C)
                        : Colors.white70,
                    width: 1.4),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SetupDialog extends StatefulWidget {
  final bool paired, driverOk, seenPc, vibrate;
  final String pcName, ip, driverWhy;
  final double scale, opacity;
  final Future<List<PcFound>> Function() discover;
  final Future<String?> Function(String) pair;
  final void Function(double, double, bool) onSettings;
  final Future<void> Function() onForget;
  final int shape;
  final void Function(int) onShape;
  final bool gameRumble;
  final void Function(bool) onGameRumble;
  final List<PadProfile> profiles;
  final int profileIdx;
  final void Function(List<PadProfile>, int) onProfiles;
  final int player, players, maxPlayers;
  final int? rttMs;
  final VoidCallback onTest;
  final FeatureSettings feat;
  final String sensorInfo;
  final VoidCallback onFeat;
  final VoidCallback onEditLayout;
  final VoidCallback onResetLayout;
  const _SetupDialog({
    required this.paired, required this.pcName, required this.ip,
    required this.driverOk, required this.driverWhy, required this.seenPc,
    required this.scale, required this.opacity, required this.vibrate,
    required this.discover, required this.pair,
    required this.onSettings, required this.onForget,
    required this.shape, required this.onShape,
    required this.gameRumble, required this.onGameRumble,
    required this.profiles, required this.profileIdx,
    required this.onProfiles,
    required this.player, required this.players, required this.maxPlayers,
    required this.rttMs,
    required this.onTest,
    required this.feat, required this.sensorInfo, required this.onFeat,
    required this.onEditLayout, required this.onResetLayout,
  });
  @override
  State<_SetupDialog> createState() => _SetupDialogState();
}

class _SetupDialogState extends State<_SetupDialog> {
  List<PcFound> _found = [];
  bool _searching = false, _pairing = false;
  String _msg = '';
  PcFound? _sel;
  late double _scale = widget.scale, _opacity = widget.opacity;
  late bool _vibrate = widget.vibrate;
  late int _shape = widget.shape;
  late bool _gameRumble = widget.gameRumble;
  // نسخة عميقة من البروفايلات — أي تعديل بيتبعت للأب فورًا وبيتحفظ
  late List<PadProfile> _profiles =
      decodeProfiles(encodeProfiles(widget.profiles, widget.profileIdx)).profiles;
  late int _pIdx = widget.profileIdx;
  late Map<int, int> _remap = Map.of(_profiles[_pIdx].remap);
  late bool _lockR1 = _profiles[_pIdx].lockR1;
  late bool _lockR2 = _profiles[_pIdx].lockR2;
  late double _sens = _profiles[_pIdx].sens;
  late double _deadzone = _profiles[_pIdx].deadzone;
  final _profileName = TextEditingController();
  FeatureSettings get _f => widget.feat;

  void _featChanged() {
    setState(() {});
    widget.onFeat();
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 2),
        child: Text(title,
            style: const TextStyle(
                fontWeight: FontWeight.bold, fontSize: 16,
                color: Color(0xFFA0FF3C))),
      );

  Widget _featSwitch(String title, String subtitle, bool value,
          void Function(bool) onChanged) =>
      SwitchListTile(
        title: Text(title),
        subtitle: Text(subtitle,
            style: const TextStyle(color: Colors.white54, fontSize: 12)),
        value: value,
        dense: true,
        onChanged: (v) {
          onChanged(v);
          _featChanged();
        },
      );

  void _loadProfileLocals() {
    final pr = _profiles[_pIdx];
    _remap = Map.of(pr.remap);
    _lockR1 = pr.lockR1;
    _lockR2 = pr.lockR2;
    _sens = pr.sens;
    _deadzone = pr.deadzone;
    _profileName.text = pr.name;
  }

  void _emitProfiles() {
    final pr = _profiles[_pIdx];
    pr.remap = Map.of(_remap);
    pr.lockR1 = _lockR1;
    pr.lockR2 = _lockR2;
    pr.sens = _sens;
    pr.deadzone = _deadzone;
    widget.onProfiles(_profiles, _pIdx);
  }

  void _switchProfile(int idx) {
    _emitProfiles();
    setState(() {
      _pIdx = idx;
      _loadProfileLocals();
    });
    _emitProfiles();
  }

  Future<void> _showLog() async {
    final txt = await PadLog.readAll();
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Text('لوج A2R PAD'),
          content: SizedBox(
            width: 520,
            height: MediaQuery.of(ctx).size.height * 0.7,
            child: SingleChildScrollView(
              child: SelectableText(txt.isEmpty ? 'اللوج فاضي لسه' : txt,
                  style: const TextStyle(fontSize: 12)),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Clipboard.setData(ClipboardData(text: txt)),
              child: const Text('انسخ'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('اقفل'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _shareLog() async {
    padLog('اتطلب بعث اللوج من الإعدادات');
    final path = await PadLog.path();
    await PadLog.readAll(); // يضمن إن آخر سطور اتكتبت في الملف
    try {
      await kNative.invokeMethod('shareLog', {'path': path});
    } catch (_) {
      final txt = await PadLog.readAll();
      await Clipboard.setData(ClipboardData(text: txt));
      if (mounted) {
        setState(() => _msg = 'اللوج اتنسخ — الصقه وابعتّه');
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _profileName.text = _profiles[_pIdx].name;
    if (!widget.paired) _search();
  }

  @override
  void dispose() {
    _profileName.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    setState(() { _searching = true; _msg = ''; });
    final r = await widget.discover();
    if (!mounted) return;
    setState(() {
      _searching = false;
      _found = r;
      _sel = r.isNotEmpty ? r.first : null;
      if (r.isEmpty) {
        _msg = 'لسه مش لاقي الكمبيوتر، وبدوّر تاني لوحده… اتأكد إن A2R PC شغال على الكمبيوتر وإن الموبايل والكمبيوتر على نفس الواي فاي، ولو ويندوز طلب سماح الجدار الناري وافق';
      }
    });
    if (r.isNotEmpty && !_pairing) _doPair(); // لقى الكمبيوتر: يطلب الربط لوحده
    if (r.isEmpty && mounted && !widget.paired) {
      // إعادة بحث لوحدها: لو فتح التطبيق قبل الكمبيوتر ما يشتغل
      Future.delayed(const Duration(seconds: 6), () {
        if (mounted && !_searching && !_pairing && _found.isEmpty) _search();
      });
    }
  }

  Future<void> _doPair() async {
    if (_sel == null) return;
    setState(() { _pairing = true; _msg = ''; });
    final err = await widget.pair(_sel!.ip);
    if (!mounted) return;
    setState(() { _pairing = false; _msg = err ?? 'اتربط ✓'; });
    if (err == null) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      titlePadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
      title: const Text('A2R PAD — دراع اللعب'),
      content: SizedBox(
        width: 520,
        height: MediaQuery.of(context).size.height * 0.82,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (widget.paired) ...[
              Text('مربوط بـ ${widget.pcName.isEmpty ? widget.ip : widget.pcName} (${widget.ip})'),
              const SizedBox(height: 4),
              Text(
                !widget.seenPc
                    ? 'الكمبيوتر مش ظاهر دلوقتي — نفس الواي فاي؟'
                    : widget.driverOk
                        ? 'الدراع الافتراضي جاهز على الكمبيوتر ✓ افتح بيس والعب'
                        : widget.driverWhy,
                style: TextStyle(
                    color: widget.driverOk && widget.seenPc
                        ? Colors.greenAccent : Colors.amber),
              ),
              if (widget.player > 0 || widget.rttMs != null)
                Text(
                    '${widget.player > 0 ? 'إنت ${playerLabel(widget.player, widget.maxPlayers)}' : ''}'
                    '${widget.players > 1 ? ' (متصل ${widget.players} لاعبين)' : ''}'
                    '${widget.rttMs != null ? ' • التأخير ${widget.rttMs}ms' : ''}',
                    style: const TextStyle(color: Colors.white70)),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: () async {
                  await widget.onForget();
                  if (mounted) setState(() {});
                  _search();
                },
                child: const Text('فك الربط واربط كمبيوتر تاني'),
              ),
            ] else ...[
              const Text('من غير كود: أول ما يلاقي الكمبيوتر هيطلب الربط، وافق مرة واحدة على الكمبيوتر وبعدها هيتربط لوحده كل مرة.\n'
                  'بيشتغل على: نفس الواي فاي، هوت سبوت الموبايل والكمبيوتر عليه، كابل USB مع تشغيل «توصيل USB» من إعدادات الموبايل، أو وسيط موبايل تاني فاتح هوت سبوت للضيف. لو طريقة وقعت بيدوّر ويبدّل لوحده.'),
              const SizedBox(height: 10),
              if (_searching)
                const Row(children: [
                  SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: 10), Text('بدوّر على الكمبيوتر…'),
                ])
              else
                for (final pc in _found)
                  RadioListTile<PcFound>(
                    value: pc, groupValue: _sel,
                    onChanged: (v) => setState(() => _sel = v),
                    title: Text(pc.name), subtitle: Text(pc.ip),
                    dense: true,
                  ),
              Row(children: [
                Expanded(
                  child: Text(_pairing
                      ? 'مستني موافقة الكمبيوتر… دوس «قبول» في الرسالة اللي ظهرت عنده'
                      : 'اختار الكمبيوتر ودوس اربط'),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: (_sel == null || _pairing) ? null : _doPair,
                  child: Text(_pairing ? 'بيربط…' : 'اربط'),
                ),
                IconButton(onPressed: _searching ? null : _search,
                    icon: const Icon(Icons.refresh)),
              ]),
            ],
            if (_msg.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_msg, style: const TextStyle(color: Colors.amber)),
            ],
            const Divider(height: 28),
            _section('الشكل والعرض'),
            Text('حجم الأزرار: ${(_scale * 100).round()}%'),
            Slider(value: _scale, min: 0.75, max: 1.25,
                onChanged: (v) { setState(() => _scale = v);
                  widget.onSettings(_scale, _opacity, _vibrate); }),
            Text('شفافية الأزرار: ${(_opacity * 100).round()}%'),
            Slider(value: _opacity, min: 0.35, max: 1.0,
                onChanged: (v) { setState(() => _opacity = v);
                  widget.onSettings(_scale, _opacity, _vibrate); }),
            _featSwitch('توفير البطارية',
                'إرسال أبطأ (30/ثانية) ونبضة أطول وإضاءة أخفت جوه التطبيق',
                _f.batterySaver, (v) => _f.batterySaver = v),
            _section('الاهتزاز'),
            SwitchListTile(
              title: const Text('اهتزاز عند الضغط'),
              value: _vibrate, dense: true,
              onChanged: (v) { setState(() => _vibrate = v);
                widget.onSettings(_scale, _opacity, _vibrate); },
            ),
            SwitchListTile(
              title: const Text('اهتزاز اللعبة (بيرجع من الكمبيوتر)'),
              value: _gameRumble, dense: true,
              onChanged: (v) { setState(() => _gameRumble = v);
                widget.onGameRumble(v); },
            ),
            const SizedBox(height: 4),
            const Text('شكل الدراع', style: TextStyle(fontWeight: FontWeight.bold)),
            Row(children: [
              ChoiceChip(
                label: const Text('مسطح (الأول)'),
                selected: _shape == 0,
                onSelected: (_) { setState(() => _shape = 0); widget.onShape(0); },
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                label: const Text('حقيقي (جسم دراع)'),
                selected: _shape == 1,
                onSelected: (_) { setState(() => _shape = 1); widget.onShape(1); },
              ),
            ]),
            const SizedBox(height: 10),
            Row(children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.fact_check_outlined, size: 18),
                label: const Text('اختبار الأزرار'),
                onPressed: () {
                  widget.onTest();
                  Navigator.of(context).pop();
                },
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.system_update, size: 18),
                label: const Text('دوّر على تحديث'),
                onPressed: () => updManualCheck(context),
              ),
            ]),
            const Text('اختبار الأزرار بيبين كل زرار وعصاية لحظيًا من غير ما يبعت للكمبيوتر.',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 10),
            Row(children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.receipt_long_outlined, size: 18),
                label: const Text('شوف اللوج'),
                onPressed: _showLog,
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.share_outlined, size: 18),
                label: const Text('ابعت اللوج'),
                onPressed: _shareLog,
              ),
            ]),
            const Text('اللوج بيكتب خطوات الاكتشاف والربط والأخطاء في ملف a2r-pad.log، من غير توكنات ولا أسرار — ابعته لو المشكلة فضلت.',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            _section('الحركة (ميل وجيروسكوب)'),
            if (widget.sensorInfo.isNotEmpty)
              Text(widget.sensorInfo,
                  style: const TextStyle(color: Colors.white54, fontSize: 12)),
            _featSwitch('عجلة قيادة بالميل',
                'ميل الموبايل يمين/شمال يحرّك العصاية الشمال أفقيًا',
                _f.steeringOn, (v) => _f.steeringOn = v),
            if (_f.steeringOn) ...[
              Text('حساسية الميل: ${(_f.steeringSens * 100).round()}%'),
              Slider(value: _f.steeringSens, min: 0.5, max: 2.0,
                  onChanged: (v) { _f.steeringSens = v; _featChanged(); }),
              Text('منطقة ميتة للميل: ${(_f.steeringDz * 100).round()}%'),
              Slider(value: _f.steeringDz, min: 0.0, max: 0.3,
                  onChanged: (v) { _f.steeringDz = v; _featChanged(); }),
              _featSwitch('عكس اتجاه الميل', 'لو الميل بيروح العكس شغّل دي',
                  _f.steeringInvert, (v) => _f.steeringInvert = v),
            ],
            _featSwitch('تصويب بالحركة (جيروسكوب)',
                'حركة الموبايل تحرّك العصاية اليمين للتصويب',
                _f.gyroOn, (v) => _f.gyroOn = v),
            if (_f.gyroOn) ...[
              Text('حساسية التصويب: ${(_f.gyroSens * 100).round()}%'),
              Slider(value: _f.gyroSens, min: 0.2, max: 3.0,
                  onChanged: (v) { _f.gyroSens = v; _featChanged(); }),
              _featSwitch('عكس اتجاه التصويب', 'لو التصويب بيروح العكس شغّل دي',
                  _f.gyroInvert, (v) => _f.gyroInvert = v),
            ],
            _section('اختصارات PES'),
            _featSwitch('اختصارات PES في شاشة الدراع',
                'ضغط (إكس+مربع) وتتبع (R2 احتواء) وبينية (مثلث) وتسديدة قوية (مربع بتوقيت ثابت) — كل واحدة بزر واحد في النص بين العصايتين',
                _f.pesOn, (v) => _f.pesOn = v),
            if (_f.pesOn) ...[
              _featSwitch('اهتزاز خفيف عند دوسة الاختصار',
                  'نبضة صغيرة تأكد إن الدوسة وصلت',
                  _f.pesVibrate, (v) => _f.pesVibrate = v),
              const Text(
                  'ضغط وتتبع وبينية شغالين طول ما صباعك دايس (التتبع: حرّك العصاية الشمال وانت دايسه)، والتسديدة القوية دوسة واحدة وبتتفك لوحدها. الاختصارات بتعدي على تخصيص الأزرار زي الضغط العادي.',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
            ],
            _featSwitch('تكبير الزر المضغوط',
                'الزر يكبر لحظة دوسه (الشكل بس، منطقة اللمس زي ما هي)',
                _f.pressScaleOn, (v) => _f.pressScaleOn = v),
            _section('الكومبو'),
            _featSwitch('زرار كومبو في شاشة الدراع',
                'دوسة واحدة تنفذ سلسلة أزرار بتوقيتاتها',
                _f.comboOn, (v) => _f.comboOn = v),
            if (_f.comboOn) ...[
              if (_f.combo.isEmpty)
                const Text('لسه مفيش خطوات — زوّد أول خطوة تحت',
                    style: TextStyle(color: Colors.amber, fontSize: 12.5)),
              for (var i = 0; i < _f.combo.length; i++)
                Row(children: [
                  Text('${i + 1}.'),
                  const SizedBox(width: 6),
                  DropdownButton<int>(
                    value: _f.combo[i].bit,
                    items: [
                      for (final b in [...kBtnNames.keys, bPs])
                        DropdownMenuItem(
                            value: b,
                            child: Text(kBtnNames[b] ?? 'PS')),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      _f.combo[i].bit = v;
                      _featChanged();
                    },
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Slider(
                      value: _f.combo[i].ms.toDouble(),
                      min: 30, max: 1000, divisions: 97,
                      label: '${_f.combo[i].ms}ms',
                      onChanged: (v) {
                        _f.combo[i].ms = v.round();
                        _featChanged();
                      },
                    ),
                  ),
                  Text('${_f.combo[i].ms}ms',
                      style: const TextStyle(fontSize: 12)),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, size: 20),
                    tooltip: 'امسح الخطوة',
                    onPressed: () {
                      _f.combo.removeAt(i);
                      _featChanged();
                    },
                  ),
                ]),
              Row(children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('زوّد خطوة'),
                  onPressed: _f.combo.length >= kComboMaxSteps
                      ? null
                      : () {
                          _f.combo.add(ComboStep(bCross, 150));
                          _featChanged();
                        },
                ),
                const SizedBox(width: 8),
                if (_f.combo.isNotEmpty)
                  Text('المجموع ${(comboTotalMs(_f.combo) / 1000).toStringAsFixed(1)} ثانية',
                      style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ]),
            ],
            _section('ترتيب وإخفاء الأزرار'),
            Row(children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.drag_indicator, size: 18),
                label: const Text('رتّب الأزرار بالسحب'),
                onPressed: () {
                  Navigator.of(context).pop();
                  widget.onEditLayout();
                },
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: widget.onResetLayout,
                child: const Text('رجوع للأصلي'),
              ),
            ]),
            const Text('الترتيب بيتحفظ لكل شكل لوحده، أو دوس مطوّل على ⚙ في شاشة الدراع.',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            _featSwitch('إخفاء أزرار',
                'اخفي أزرار مش بتستخدمها من شاشة الدراع',
                _f.hideOn, (v) => _f.hideOn = v),
            if (_f.hideOn)
              for (final b in [...kBtnNames.keys, bPs])
                SwitchListTile(
                  title: Text('إظهار ${kBtnNames[b] ?? 'PS'}'),
                  value: !_f.hidden.contains(b),
                  dense: true,
                  onChanged: (show) {
                    if (show) {
                      _f.hidden.remove(b);
                    } else {
                      _f.hidden.add(b);
                    }
                    _featChanged();
                  },
                ),
            _section('ماوس وكيبورد'),
            _featSwitch('شاشة ماوس وكيبورد',
                'زرار في شاشة الدراع يفتح لوحة لمس وكتابة للكمبيوتر',
                _f.mouseOn, (v) => _f.mouseOn = v),
            _section('وسيط للضيف (هوت سبوت)'),
            _featSwitch('وضع الوسيط',
                'اللي هيلعب معاك يوصل بهوت سبوت موبايلك بس، وموبايلك يوصّل دراعه للكمبيوتر على الواي فاي. الموافقة على الكمبيوتر مرة واحدة للضيف، وبعدها بيتربط لوحده.',
                _f.relayOn, (v) => _f.relayOn = v),
            const Divider(height: 28),
            const Text('بروفايل اللعبة',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const Text('كل بروفايل له تظبيط أزرار وقفل سرعة وحساسية لوحده، والتبديل بضغطة (وفيه زرار سريع في شاشة الدراع).',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              for (var i = 0; i < _profiles.length; i++)
                ChoiceChip(
                  label: Text(_profiles[i].name),
                  selected: i == _pIdx,
                  onSelected: (_) => _switchProfile(i),
                ),
            ]),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _profileName,
                  decoration: const InputDecoration(labelText: 'اسم البروفايل'),
                  onChanged: (v) {
                    if (v.trim().isEmpty) return;
                    setState(() => _profiles[_pIdx].name = v.trim());
                    _emitProfiles();
                  },
                ),
              ),
              IconButton(
                tooltip: 'بروفايل جديد',
                icon: const Icon(Icons.add_circle_outline),
                onPressed: _profiles.length >= 6
                    ? null
                    : () {
                        _emitProfiles();
                        setState(() {
                          _profiles.add(
                              PadProfile('بروفايل ${_profiles.length + 1}'));
                          _pIdx = _profiles.length - 1;
                          _loadProfileLocals();
                        });
                        _emitProfiles();
                      },
              ),
              IconButton(
                tooltip: 'امسح البروفايل ده',
                icon: const Icon(Icons.delete_outline),
                onPressed: _profiles.length <= 1
                    ? null
                    : () {
                        setState(() {
                          _profiles.removeAt(_pIdx);
                          if (_pIdx >= _profiles.length) {
                            _pIdx = _profiles.length - 1;
                          }
                          _loadProfileLocals();
                        });
                        _emitProfiles();
                      },
              ),
            ]),
            Text('حساسية العصاية: ${(_sens * 100).round()}%'),
            Slider(value: _sens, min: 0.5, max: 2.0,
                onChanged: (v) { setState(() => _sens = v); _emitProfiles(); }),
            Text('المنطقة الميتة: ${(_deadzone * 100).round()}%'),
            Slider(value: _deadzone, min: 0.0, max: 0.3,
                onChanged: (v) { setState(() => _deadzone = v); _emitProfiles(); }),
            SwitchListTile(
              title: const Text('قفل سرعة R2 (شغال على طول)'),
              value: _lockR2, dense: true,
              onChanged: (v) { setState(() => _lockR2 = v); _emitProfiles(); },
            ),
            SwitchListTile(
              title: const Text('قفل سرعة R1 (شغال على طول)'),
              value: _lockR1, dense: true,
              onChanged: (v) { setState(() => _lockR1 = v); _emitProfiles(); },
            ),
            const Divider(height: 28),
            Row(children: [
              Expanded(child: Text('تخصيص أزرار «${_profiles[_pIdx].name}»',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16))),
              OutlinedButton(
                onPressed: () {
                  setState(() =>
                      _remap = {for (final b in kBtnNames.keys) b: b});
                  _emitProfiles();
                },
                child: const Text('رجوع للوضع الأصلي'),
              ),
            ]),
            const Text('اختار وظيفة أي زرار، ولو الوظيفة مستخدمة هيتبدلوا مع بعض',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            for (final phys in kBtnNames.keys)
              Row(children: [
                Expanded(child: Text(kBtnNames[phys]!)),
                const Icon(Icons.arrow_back, size: 16, color: Colors.white38),
                const SizedBox(width: 8),
                DropdownButton<int>(
                  value: _remap[phys] ?? phys,
                  items: [
                    for (final f in kBtnNames.keys)
                      DropdownMenuItem(value: f, child: Text(kBtnNames[f]!))
                  ],
                  onChanged: (v) {
                    if (v == null) return;
                    setState(() => _remap = remapSwap(_remap, phys, v));
                    _emitProfiles();
                  },
                ),
              ]),
            const Text('دوسة سريعة على العصاية = L3/R3. النسخة $kVersion',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
          ]),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('اقفل')),
      ],
    );
  }
}

// ==================== التحديث من جوه التطبيق (GitHub Releases) ====================
// نفس نمط بانر التحديث في باقي تطبيقات أحمد (منسوخ من A2R Money ومكيّف):
// نسخة جديدة / بيتنزل بنسبة / اتنزل + تثبيت، استكمال من النسبة بعد الخروج والرجوع،
// ✕ يخفي للجلسة ويرجع عند الفتح، فحص GitHub latest بتاع a2ra2r/A2R-PAD،
// وتتحقق الحزمة والنسخة والتوقيع (updVerifyApk) قبل ما شاشة التثبيت تفتح.
// أول نسخة تتثبت يدوي، وبعد إضافة Secret التوقيع التحديثات فوق بعضها تشتغل.
// النسخة المحلية: kVersion جاية من البناء «1.0.0+N» ورقم التشغيل N هو رقم النسخة
// في الـ tag «v1.0.N»، فبنحوّلها لـ«1.0.N» للمقارنة.
String get kUpdLocalVersion {
  final parts = kVersion.split('+');
  if (parts.length == 2 && int.tryParse(parts[1]) != null) {
    final v = parts[0].split('.');
    if (v.length == 3) return '${v[0]}.${v[1]}.${parts[1]}';
  }
  return parts[0];
}

void _updToast(BuildContext context, String msg) {
  ScaffoldMessenger.maybeOf(context)
      ?.showSnackBar(SnackBar(content: Text(msg)));
}

const String _updRepo = 'a2ra2r/A2R-PAD';
const String _updApkName = 'A2R-PAD.apk';
const MethodChannel _updChan = MethodChannel('a2r/update');

class UpdInfo {
  const UpdInfo({
    required this.tag,
    required this.label,
    required this.apkUrl,
    required this.pageUrl,
    this.size = 0,
  });
  final String tag;
  final String label;
  final String? apkUrl;
  final String pageUrl;
  final int size;
}

/// "1.0.57" / "v1.0.57" → [1, 0, 57] (null لو مش رقم نسخة)
List<int>? updParseVersion(String v) {
  final m = RegExp(r'^[vV]?(\d+(?:\.\d+)*)$').firstMatch(v.trim());
  if (m == null) return null;
  return [for (final p in m.group(1)!.split('.')) int.parse(p)];
}

/// مقارنة بالأرقام (مش بالحروف): 1.0.10 > 1.0.9 — الناقص يتحسب صفر
int updCompare(List<int> a, List<int> b) {
  final n = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x < y ? -1 : 1;
  }
  return 0;
}

/// true بس لو الـ Release أحدث من المتسطّب فعلاً
bool updIsNewer(String localVersion, String remoteTag) {
  final l = updParseVersion(localVersion);
  final r = updParseVersion(remoteTag);
  if (l == null || r == null) return false;
  return updCompare(r, l) > 0;
}

String updLabel(String v) {
  final p = updParseVersion(v);
  return p == null ? v : 'v${p.join('.')}';
}

UpdInfo? updParseRelease(Map<String, dynamic> j) {
  final tag = (j['tag_name'] ?? '').toString();
  if (updParseVersion(tag) == null) return null;
  String? apk;
  int size = 0;
  final assets = j['assets'];
  if (assets is List) {
    for (final a in assets) {
      if (a is! Map) continue;
      final n = (a['name'] ?? '').toString();
      final u = (a['browser_download_url'] ?? '').toString();
      if (!n.toLowerCase().endsWith('.apk') || u.isEmpty) continue;
      if (apk == null || n == _updApkName) {
        apk = u;
        size = (a['size'] is int) ? a['size'] as int : 0;
      }
    }
  }
  return UpdInfo(
    tag: tag,
    label: updLabel(tag),
    apkUrl: apk,
    pageUrl: (j['html_url'] ?? 'https://github.com/$_updRepo/releases/latest').toString(),
    size: size,
  );
}

/// طلب واحد بس (API)، ولو فشل (rate limit مثلاً) نقرا تحويلة صفحة releases/latest
Future<UpdInfo?> updFetchLatest() async {
  final hc = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  hc.userAgent = 'A2R-PAD-updater';
  try {
    try {
      final rq = await hc.getUrl(Uri.parse('https://api.github.com/repos/$_updRepo/releases/latest'));
      rq.headers.set('Accept', 'application/vnd.github+json');
      final rs = await rq.close().timeout(const Duration(seconds: 20));
      final body = await rs.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
      if (rs.statusCode == 200) {
        final j = jsonDecode(body);
        if (j is Map<String, dynamic>) return updParseRelease(j);
      }
    } catch (_) {}
    // بديل: https://github.com/<repo>/releases/latest → .../releases/tag/v1.0.N
    final rq = await hc.getUrl(Uri.parse('https://github.com/$_updRepo/releases/latest'));
    rq.followRedirects = false;
    final rs = await rq.close().timeout(const Duration(seconds: 20));
    final loc = rs.headers.value(HttpHeaders.locationHeader) ?? '';
    try {
      await rs.drain<void>();
    } catch (_) {}
    final m = RegExp(r'/releases/tag/([^/?#]+)').firstMatch(loc);
    if (m == null) return null;
    final tag = Uri.decodeComponent(m.group(1)!);
    if (updParseVersion(tag) == null) return null;
    return UpdInfo(
      tag: tag,
      label: updLabel(tag),
      apkUrl: 'https://github.com/$_updRepo/releases/download/$tag/$_updApkName',
      pageUrl: 'https://github.com/$_updRepo/releases/tag/$tag',
    );
  } catch (_) {
    return null;
  } finally {
    hc.close(force: true);
  }
}


// ---- حفظ ملف التحديث واستكماله بعد الخروج والرجوع ----
// الملف في فولدر خارجي ظاهر للتطبيق (Android/data/<pkg>/files/Download/updates)
// واسمه فيه رقم النسخة، وجنبه .part للجزء اللي اتنزّل و .json لحالة التحميل.
class _UpdLocal {
  final int got;
  final int total;
  final bool complete;
  const _UpdLocal(this.got, this.total, this.complete);
  int get pct => total > 0 ? (got * 100 ~/ total).clamp(0, 100) : 0;
}

String _updSafeTag(String tag) => tag.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
String _updFileName(UpdInfo info) => 'A2R-PAD-${_updSafeTag(info.tag)}.apk';
File _updFinal(String dir, UpdInfo info) => File('$dir/${_updFileName(info)}');
File _updPart(String dir, UpdInfo info) => File('${_updFinal(dir, info).path}.part');
File _updStateFile(String dir, UpdInfo info) => File('${_updFinal(dir, info).path}.json');

Future<String?> _updDirPath() async {
  try {
    final d = await _updChan.invokeMethod<String>('updCacheDir');
    if (d == null || d.isEmpty) return null;
    Directory(d).createSync(recursive: true);
    return d;
  } catch (_) {
    return null;
  }
}

bool _updPk(File f) {
  try {
    if (!f.existsSync() || f.lengthSync() < 100000) return false;
    final raf = f.openSync();
    final h = raf.readSync(2);
    raf.closeSync();
    return h.length == 2 && h[0] == 0x50 && h[1] == 0x4B;
  } catch (_) {
    return false;
  }
}

void _updWriteState(String dir, UpdInfo info, int total, int got) {
  try {
    _updStateFile(dir, info).writeAsStringSync(
      jsonEncode({'tag': info.tag, 'url': info.apkUrl, 'page': info.pageUrl, 'total': total, 'got': got}),
      flush: true,
    );
  } catch (_) {}
}

Map<String, dynamic>? _updReadState(File f) {
  try {
    final j = jsonDecode(f.readAsStringSync());
    return j is Map<String, dynamic> ? j : null;
  } catch (_) {
    return null;
  }
}

/// نسخة أحدث بتنسخ اللي قبلها: نمسح ملفات أي نسخة تانية في فولدر التحديث.
void _updCleanOthers(String dir, String? keepTag) {
  try {
    final keep = keepTag == null ? null : 'A2R-PAD-${_updSafeTag(keepTag)}.apk';
    for (final e in Directory(dir).listSync()) {
      if (e is! File) continue;
      final n = e.path.split('/').last;
      if (!n.startsWith('A2R-PAD-') && n != 'a2r_pad_update.apk') continue;
      if (keep != null && n.startsWith(keep)) continue;
      try {
        e.deleteSync();
      } catch (_) {}
    }
  } catch (_) {}
}

_UpdLocal _updInspect(String dir, UpdInfo info) {
  _updCleanOthers(dir, info.tag);
  var total = info.size;
  final st = _updReadState(_updStateFile(dir, info));
  if (total <= 0 && st != null && st['total'] is int) total = st['total'] as int;
  final fin = _updFinal(dir, info);
  final part = _updPart(dir, info);
  if (fin.existsSync()) {
    final len = fin.lengthSync();
    if (_updPk(fin) && (total <= 0 || len == total)) {
      return _UpdLocal(len, total > 0 ? total : len, true);
    }
    try {
      if (!part.existsSync() && total > 0 && len < total) fin.renameSync(part.path);
      else fin.deleteSync();
    } catch (_) {}
  }
  var got = part.existsSync() ? part.lengthSync() : 0;
  if (total > 0 && got > total) {
    try {
      part.deleteSync();
    } catch (_) {}
    got = 0;
  }
  if (total > 0 && got == total && _updPk(part)) {
    try {
      part.renameSync(fin.path);
      return _UpdLocal(got, total, true);
    } catch (_) {}
  }
  return _UpdLocal(got, total, false);
}

/// لو GitHub مش واصل بس في تحديث محفوظ أحدث من المتثبت، نعرضه.
Future<UpdInfo?> _updPersisted() async {
  final dir = await _updDirPath();
  if (dir == null) return null;
  UpdInfo? best;
  try {
    for (final e in Directory(dir).listSync()) {
      if (e is! File || !e.path.endsWith('.apk.json')) continue;
      final st = _updReadState(e);
      if (st == null) continue;
      final tag = (st['tag'] ?? '').toString();
      final url = (st['url'] ?? '').toString();
      if (tag.isEmpty || url.isEmpty || !updIsNewer(kUpdLocalVersion, tag)) continue;
      final info = UpdInfo(
        tag: tag,
        label: updLabel(tag),
        apkUrl: url,
        pageUrl: (st['page'] ?? '').toString(),
        size: st['total'] is int ? st['total'] as int : 0,
      );
      if (best == null || updCompare(updParseVersion(tag)!, updParseVersion(best.tag)!) > 0) best = info;
    }
  } catch (_) {}
  if (best == null) {
    _updCleanOthers(dir, null);
    return null;
  }
  _updInspect(dir, best);
  return best; // ملف حالة موجود = التنزيل بدأ قبل كده، حتى لو لسه صفر بايت
}


// ---- شريط التحديث الثابت (نفس آلية/شكل A2R Contacts) ----
// الشريط في عمود الشاشة الرئيسية: كامل = «التحديث vX اتنزل» + «تثبيت»،
// ناقص = «نزل منه X%» + «استكمال التحميل X%»، وجديد = «فيه نسخة جديدة» + «تحديث».
// ✕ بيخفي الشريط في الفتحة دي بس (زي Contacts: الحالة والملف المحفوظين ما
// بيتلمسوش)، فبيرجع يظهر عند فتح التطبيق تاني من الحالة المحفوظة حتى لو مفيش نت.
class _UpdBanner {
  final UpdInfo info;
  final _UpdLocal local;
  final bool downloading;
  final double? progress;
  final String? error;
  const _UpdBanner(this.info, this.local,
      {this.downloading = false, this.progress, this.error});
  bool get ready => !downloading && local.complete;
  bool get partial => !downloading && !local.complete && local.got > 0;
}

final ValueNotifier<_UpdBanner?> updBanner = ValueNotifier<_UpdBanner?>(null);
bool _updBannerDismissed = false; // ✕ = إخفاء لحد قفل التطبيق بس
void Function()? _updCancelDownload;

String _updMb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} ميجا';

/// يعرض الشريط من الحالة المحفوظة على الموبايل (كامل/ناقص/جديد)
Future<void> updShowBanner(UpdInfo info, {String? error}) async {
  if (_updBannerDismissed) return;
  final dir = await _updDirPath();
  final local =
      dir == null ? const _UpdLocal(0, 0, false) : _updInspect(dir, info);
  if (_updBannerDismissed) return;
  updBanner.value = _UpdBanner(info, local, error: error);
}


/// عنوان الشريط حسب الحالة (نفس نصوص Contacts)
String updBannerTitle({
  required String version,
  required bool downloading,
  required bool ready,
  required bool partial,
  required int pct,
  double? progress,
}) {
  if (downloading) {
    final percent = progress == null ? null : '${(progress * 100).round()}%';
    return percent == null
        ? 'بينزل التحديث $version…'
        : 'بينزل التحديث $version… $percent من الحجم';
  }
  if (ready) return 'التحديث $version اتنزل';
  if (partial) return 'التحديث $version نزل منه $pct% وموجود على الموبايل';
  return 'فيه نسخة جديدة $version';
}

class UpdBannerBar extends StatelessWidget {
  const UpdBannerBar({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_UpdBanner?>(
      valueListenable: updBanner,
      builder: (context, b, _) {
        if (b == null) return const SizedBox.shrink();
        final title = updBannerTitle(
          version: b.info.label,
          downloading: b.downloading,
          ready: b.ready,
          partial: b.partial,
          pct: b.local.pct,
          progress: b.progress,
        );
        final sizeLine = b.local.total > 0
            ? '${_updMb(b.local.got)} من ${_updMb(b.local.total)}'
            : _updMb(b.local.got);
        final btnStyle = FilledButton.styleFrom(
          backgroundColor: const Color(0xFFA0FF3C),
          foregroundColor: Colors.black,
          minimumSize: const Size(96, 36),
        );
        return Container(
          color: const Color(0xFFA0FF3C).withValues(alpha: 0.16),
          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    b.downloading
                        ? Icons.downloading
                        : (b.ready
                            ? Icons.check_circle_outline
                            : Icons.system_update),
                    size: 16,
                    color: const Color(0xFFA0FF3C),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: b.downloading
                        ? null
                        : () {
                            _updBannerDismissed = true;
                            updBanner.value = null;
                          },
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.close,
                        size: 16,
                        color: b.downloading ? Colors.white60 : Colors.white,
                      ),
                    ),
                  ),
                ],
              ),
              if (b.downloading) ...[
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: b.progress,
                    minHeight: 5,
                    color: const Color(0xFFA0FF3C),
                    backgroundColor: Colors.white24,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        sizeLine,
                        style: TextStyle(fontSize: 11, color: Colors.white60),
                      ),
                    ),
                    TextButton(
                      onPressed: () => _updCancelDownload?.call(),
                      child: Text(
                        'إيقاف مؤقت',
                        style: TextStyle(fontSize: 12, color: const Color(0xFFA0FF3C)),
                      ),
                    ),
                  ],
                ),
              ] else if (b.ready) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    FilledButton(
                      onPressed: () =>
                          _updDownloadAndInstall(context, b.info, fromBanner: true),
                      style: btnStyle,
                      child: const Text('تثبيت'),
                    ),
                    const SizedBox(width: 8),
                    if (b.error != null)
                      TextButton(
                        onPressed: () => _updOpenInBrowser(b.info),
                        child: Text(
                          'فتح في المتصفح',
                          style: TextStyle(fontSize: 12, color: const Color(0xFFA0FF3C)),
                        ),
                      ),
                  ],
                ),
                if (b.error != null) ...[
                  const SizedBox(height: 4),
                  Text(b.error!,
                      style: TextStyle(fontSize: 11, color: Colors.white60)),
                ],
              ] else if (b.partial) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    FilledButton(
                      onPressed: () =>
                          _updDownloadAndInstall(context, b.info, fromBanner: true),
                      style: btnStyle,
                      child: Text('استكمال التحميل ${b.local.pct}%'),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () => _updOpenInBrowser(b.info),
                      child: Text(
                        'فتح في المتصفح',
                        style: TextStyle(fontSize: 12, color: const Color(0xFFA0FF3C)),
                      ),
                    ),
                  ],
                ),
                if (b.error != null) ...[
                  const SizedBox(height: 4),
                  Text(b.error!,
                      style: TextStyle(fontSize: 11, color: Colors.white60)),
                ],
              ] else ...[
                if (b.error != null) ...[
                  const SizedBox(height: 4),
                  Text(b.error!,
                      style: TextStyle(fontSize: 11, color: Colors.redAccent)),
                ],
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () =>
                        _updDownloadAndInstall(context, b.info, fromBanner: true),
                    child: Text(
                      b.error == null ? 'تحديث' : 'حاول تاني',
                      style: TextStyle(fontSize: 12, color: const Color(0xFFA0FF3C)),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

DateTime? _updLastCheck;
bool _updDialogOpen = false;

/// تلقائي: أول ما التطبيق يفتح (مرة كل ~6 ساعات بالكتير). الشريط الثابت مش
/// بيقاطع شغل، فـ[isIdle] مبقاش مستخدم وفضل في التوقيع بس علشان النداء ما يتغيّرش.
Future<void> updAutoCheck(BuildContext context, {required bool Function() isIdle}) async {
  if (_updDialogOpen) return;
  if (updParseVersion(kUpdLocalVersion) == null) return;
  final now = DateTime.now();
  if (_updLastCheck != null && now.difference(_updLastCheck!) < const Duration(hours: 6)) return;
  _updLastCheck = now;
  // زي Contacts: اللي نزل/الناقص من فتحة فاتت يتعرض الأول من الحالة المحفوظة
  // (حتى لو مفيش نت)، وبعدين نسأل GitHub لو فيه أحدث منه.
  final saved = await _updPersisted();
  if (saved != null) await updShowBanner(saved);
  final info = await updFetchLatest();
  if (info == null || info.apkUrl == null) return; // مفيش نت: الشريط المحفوظ يفضل
  if (!updIsNewer(kUpdLocalVersion, info.tag)) {
    final dir = await _updDirPath();
    if (dir != null) _updCleanOthers(dir, null);
    updBanner.value = null;
    return;
  }
  if (saved == null ||
      updCompare(updParseVersion(info.tag)!, updParseVersion(saved.tag)!) > 0) {
    await updShowBanner(info); // الأحدث هو اللي يتعرض، والقديم بيتمسح وقت التنزيل
  }
}

/// يدوي من الإعدادات «دوّر على تحديث»
Future<void> updManualCheck(BuildContext context) async {
  _updBannerDismissed = false;
  final m = ScaffoldMessenger.maybeOf(context);
  m?.showSnackBar(const SnackBar(content: Text('بدوّر على تحديث…'), duration: Duration(seconds: 2)));
  _updLastCheck = DateTime.now();
  final info = await updFetchLatest();
  if (!context.mounted) return;
  m?.hideCurrentSnackBar();
  if (info == null) {
    final saved = await _updPersisted();
    if (saved != null && context.mounted) {
      await _updOffer(context, saved);
      return;
    }
    if (context.mounted) _updToast(context, 'مقدرتش أوصل لـ GitHub دلوقتي، جرّب تاني بعد شوية');
    return;
  }
  if (!updIsNewer(kUpdLocalVersion, info.tag) || info.apkUrl == null) {
    final dir = await _updDirPath();
    if (dir != null) _updCleanOthers(dir, null);
    if (context.mounted) _updToast(context, 'إنت على آخر نسخة ${updLabel(kUpdLocalVersion)}');
    return;
  }
  await _updOffer(context, info);
}

Future<void> _updOffer(BuildContext context, UpdInfo info) async {
  if (_updDialogOpen) return;
  _updDialogOpen = true;
  final dir0 = await _updDirPath();
  final local = dir0 == null ? const _UpdLocal(0, 0, false) : _updInspect(dir0, info);
  if (!context.mounted) {
    _updDialogOpen = false;
    return;
  }
  bool? go;
  try {
    go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('في تحديث جديد ${info.label} — حدّث دلوقتي', style: const TextStyle(fontWeight: FontWeight.w800)),
        content: Text('النسخة اللي عندك ${updLabel(kUpdLocalVersion)}.\nبياناتك مش هتتمسح.' +
            (local.complete
                ? '\nالتحديث متنزّل جاهز على الموبايل.'
                : local.got > 0
                    ? '\nاتنزّل منه ${local.pct}% قبل كده، وهيتكمل من مكان ما وقف.'
                    : '')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('بعدين')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(local.complete
                ? 'تثبيت'
                : local.got > 0
                    ? 'استكمال التحميل ${local.pct}%'
                    : 'حدّث'),
          ),
        ],
      ),
    );
  } finally {
    _updDialogOpen = false;
  }
  if (go != true) {
    return;
  }
  if (!context.mounted) return;
  await _updDownloadAndInstall(context, info);
}

Future<void> _updOpenInBrowser(UpdInfo info) async {
  try {
    await _updChan.invokeMethod('updOpenUrl', {'url': info.apkUrl ?? info.pageUrl});
  } catch (_) {}
}

/// بيستنى لحد ما المستخدم يرجع للتطبيق (بعد صفحة «مصادر غير معروفة»)
Future<void> _updWaitResume() {
  final c = Completer<void>();
  late final AppLifecycleListener l;
  l = AppLifecycleListener(onResume: () {
    if (!c.isCompleted) c.complete();
    l.dispose();
  });
  return c.future.timeout(const Duration(minutes: 5), onTimeout: () => l.dispose());
}

bool _updBusyDownload = false;

Future<void> _updDownloadAndInstall(BuildContext context, UpdInfo info, {bool fromBanner = false}) async {
  if (_updBusyDownload) return; // دوسة مزدوجة على الشريط ما تفتحش التثبيت مرتين
  _updBusyDownload = true;
  try {
    await _updDownloadAndInstallInner(context, info, fromBanner: fromBanner);
  } finally {
    _updBusyDownload = false;
  }
}

Future<void> _updDownloadAndInstallInner(BuildContext context, UpdInfo info, {bool fromBanner = false}) async {
  final dir = await _updDirPath();
  if (dir == null) {
    await _updOpenInBrowser(info);
    return;
  }
  var local = _updInspect(dir, info);
  String? path;
  if (local.complete) {
    path = _updFinal(dir, info).path; // متنزّل جاهز → تثبيت على طول
  } else {
    final progress = ValueNotifier<double>(
        local.total > 0 ? local.got / local.total : -1);
    var cancelled = false;
    HttpClient? hc;
    final nav = Navigator.of(context);
    if (fromBanner) {
      _updCancelDownload = () {
        cancelled = true;
        hc?.close(force: true);
      };
      updBanner.value = _UpdBanner(
          info, _UpdLocal(local.got, local.total, false),
          downloading: true,
          progress: local.total > 0 ? local.got / local.total : null);
    } else
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('بنزّل التحديث…'),
          content: ValueListenableBuilder<double>(
            valueListenable: progress,
            builder: (_, p, child) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LinearProgressIndicator(value: p < 0 ? null : p),
                const SizedBox(height: 8),
                Text(p < 0 ? '…' : '${(p * 100).toStringAsFixed(0)}%'),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                cancelled = true;
                hc?.close(force: true);
                Navigator.pop(ctx);
              },
              child: const Text('إيقاف مؤقت'),
            ),
          ],
        ),
      ),
    );
    var got = local.got;
    var total = local.total;
    try {
      final fin = _updFinal(dir, info);
      final part = _updPart(dir, info);
      _updWriteState(dir, info, total, got);
      hc = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      hc.userAgent = 'A2R-PAD-updater';
      final rq = await hc.getUrl(Uri.parse(info.apkUrl!));
      if (got > 0) rq.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-');
      final rs = await rq.close();
      if (rs.statusCode == 416 && total > 0 && got == total) {
        // الجزء المحفوظ هو الملف كله أصلاً
      } else if (rs.statusCode == 200 || rs.statusCode == 206) {
        if (rs.statusCode == 206) {
          final cr = rs.headers.value(HttpHeaders.contentRangeHeader) ?? '';
          final m = RegExp(r'bytes (\d+)-(\d+)/(\d+|\*)').firstMatch(cr);
          if (m == null || int.parse(m.group(1)!) != got) {
            try {
              part.deleteSync();
            } catch (_) {}
            throw 'range mismatch';
          }
          if (m.group(3) != '*') total = int.parse(m.group(3)!);
          if (total <= 0 && rs.contentLength > 0) total = got + rs.contentLength;
        } else {
          got = 0; // السيرفر مردش بـ Range → نبدأ من الأول
          if (rs.contentLength > 0) total = rs.contentLength;
          if (total <= 0) total = info.size;
        }
        final sink = part.openWrite(
            mode: rs.statusCode == 206 ? FileMode.append : FileMode.write);
        var sinceFlush = 0;
        var lastState = DateTime.now();
        try {
          await for (final chunk in rs.timeout(const Duration(seconds: 60))) {
            if (cancelled) break;
            sink.add(chunk);
            got += chunk.length;
            sinceFlush += chunk.length;
            if (total > 0) {
              progress.value = (got / total).clamp(0.0, 1.0);
              if (fromBanner) {
                final pct = (got * 100) ~/ total;
                final cur = updBanner.value;
                if (cur == null ||
                    !cur.downloading ||
                    ((cur.progress ?? -1) * 100).round() != pct) {
                  updBanner.value = _UpdBanner(info, _UpdLocal(got, total, false),
                      downloading: true, progress: progress.value);
                }
              }
            }
            if (sinceFlush >= 1024 * 1024 ||
                DateTime.now().difference(lastState).inSeconds >= 2) {
              sinceFlush = 0;
              lastState = DateTime.now();
              await sink.flush(); // البايتات والحالة يتسجلوا أول بأول
              _updWriteState(dir, info, total, got);
            }
          }
        } finally {
          await sink.flush();
          await sink.close();
          _updWriteState(dir, info, total, got);
        }
      } else {
        throw 'http ${rs.statusCode}';
      }
      if (cancelled) return; // الجزء المحفوظ يفضل مكانه للاستكمال
      local = _updInspect(dir, info);
      if (!local.complete) {
        if (total > 0 && got != total) throw 'size';
        if (!_updPk(part)) throw 'not apk';
        if (fin.existsSync()) fin.deleteSync();
        part.renameSync(fin.path);
        _updWriteState(dir, info, total > 0 ? total : got, got);
      }
      path = fin.path;
    } catch (_) {
      path = null;
      if (!cancelled && got > 0 && context.mounted) {
        final pct = total > 0 ? ' ${(got * 100 ~/ total).clamp(0, 100)}%' : '';
        _updToast(context, 'التحميل وقف عند$pct واتحفظ — دوس «دوّر على تحديث» علشان تكمّله');
      }
    } finally {
      hc?.close(force: true);
      _updCancelDownload = null;
      if (!fromBanner && !cancelled && nav.mounted) nav.pop();
    }
    if (cancelled) {
      await updShowBanner(info); // ناقص X% — الشريط يقول استكمال
      return;
    }
    if (path == null) {
      if (got > 0) {
        await updShowBanner(info,
            error: 'التحميل وقف واتحفظ — دوس «استكمال التحميل» وهنكمّل من مكان ما وقف.');
        return; // محفوظ للاستكمال، منفتحش المتصفح
      }
      // التنزيل فشل من أوله (نت / TLS قديم) → نفتح لينك التنزيل في المتصفح
      if (context.mounted) _updToast(context, 'التنزيل من جوه التطبيق مانفعش، هفتحلك اللينك في المتصفح');
      await _updOpenInBrowser(info);
      return;
    }
  }
  await updShowBanner(info); // كامل: «اتنزل» + «تثبيت» ويفضل لو رجع من شاشة التثبيت
  // تحقق قبل التثبيت: نفس الحزمة + نسخة أحدث + نفس التوقيع (في القناة الأصلية)
  try {
    final v = await _updChan.invokeMethod<dynamic>('updVerifyApk', {'path': path});
    final ok = v is Map && v['ok'] == true;
    if (!ok) {
      final msg = v is Map ? (v['msg'] ?? '').toString() : '';
      await updShowBanner(info,
          error: 'الملف المتنزّل ما عدّاش التحقق${msg.isEmpty ? '' : ': $msg'} — ما اتثبتش.');
      return;
    }
  } catch (_) {
    await updShowBanner(info,
        error: 'مقدرتش أتحقق من ملف التحديث — ما اتثبتش. جرّب «فتح في المتصفح».');
    return;
  }
  try {
    var can = await _updChan.invokeMethod<bool>('updCanInstall') ?? true;
    if (!can) {
      if (context.mounted) _updToast(context, 'فعّل «السماح من المصدر ده» وارجع للتطبيق');
      await _updChan.invokeMethod('updOpenUnknownSources');
      await _updWaitResume();
      can = await _updChan.invokeMethod<bool>('updCanInstall') ?? true;
      if (!can) return;
    }
    await _updChan.invokeMethod('updInstall', {'path': path});
  } catch (_) {
    await _updOpenInBrowser(info);
  }
}
