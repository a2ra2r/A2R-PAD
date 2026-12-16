import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A2R PAD — دراع لعب بلايستيشن على الموبايل، بيبعت حالته UDP 47820 لـ A2R PC
// على نفس شبكة الواي فاي، والكمبيوتر بيعرّف دراع Xbox افتراضي تشوفه بيس.
// الربط بنفس كود A2R PC (6 أرقام) والتوكن بيتحفظ على الموبايل.

const kPadPort = 47820;
const kDiscoverPort = 47801;
const kHttpPort = 47800;
const kVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0+1');
// قناة أصلية بسيطة (من غير مكتبات): FLAG_KEEP_SCREEN_ON + اهتزاز بأمبليتيود
const kNative = MethodChannel('a2r_pad/native');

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
// === PURE END ===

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

class _PadPageState extends State<PadPage> with WidgetsBindingObserver {
  // حالة الدراع
  final Map<int, Set<int>> _held = {}; // bit -> pointer ids
  double _lx = 0, _ly = 0, _rx = 0, _ry = 0;
  int _seq = 0;
  String _lastSent = '';
  DateTime _lastSendAt = DateTime.fromMillisecondsSinceEpoch(0);

  // الاتصال
  String _ip = '', _token = '', _pcName = '';
  bool _driverOk = false;
  String _driverWhy = '';
  bool _seenPc = false; // آخر فحص حالة نجح
  int _player = 0; // أنا لاعب كام (0 = الكمبيوتر لسه ما بلّغش)
  int _players = 0; // كام لاعب متصل دلوقتي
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

  PadProfile get _profile => _profiles[_profileIdx];
  // محاور بعد الحساسية والمنطقة الميتة (دي اللي بتتبعت)
  double get _slx => shapeAxis(_lx, _sens, _deadzone);
  double get _sly => shapeAxis(_ly, _sens, _deadzone);
  double get _srx => shapeAxis(_rx, _sens, _deadzone);
  double get _sry => shapeAxis(_ry, _sens, _deadzone);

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

  int get _mask => maskFrom(
        {for (final e in _held.entries) if (e.value.isNotEmpty) e.key},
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
    _load();
    _sendTimer = Timer.periodic(const Duration(milliseconds: 16), (_) => _tick());
    _statusTimer = Timer.periodic(const Duration(seconds: 2), (_) => _pollStatus());
    _pingTimer = Timer.periodic(const Duration(seconds: 1), (_) => _ping());
    _keepScreenOn(true); // الشاشة ما تقفلش أثناء اللعب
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
    _sock?.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _keepScreenOn(true);
    if (s != AppLifecycleState.resumed) {
      _keepScreenOn(false);
      // التطبيق اتقفل/اتصغّر: صفّر وبلّغ الكمبيوتر علشان مفيش زرار يعلّق
      _held.clear();
      _lx = _ly = _rx = _ry = 0;
      _sendBye();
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
    _pollStatus();
    if (!_paired) {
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
          _padFull = false;
          _seenPc = true;
          if (d['driver'] is bool) _driverOk = d['driver'] as bool;
        });
      case 'padfull':
        setState(() {
          _padFull = true;
          _player = 0;
          _players = d['players'] is int ? d['players'] as int : 2;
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
    if (!_paired || _testMode) return; // وضع الاختبار: عرض بس من غير إرسال
    final now = DateTime.now();
    final body = jsonEncode(_packet());
    // ابعت عند أي تغيير فورًا (لحد 60 مرة/ثانية)، ونبضة كل 250ms علشان الكمبيوتر يعرف إننا عايشين
    final changed = body != _lastSent;
    if (!changed && now.difference(_lastSendAt).inMilliseconds < 250) return;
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
        });
      } else if (res.statusCode == 401) {
        setState(() {
          _seenPc = false;
          _driverWhy = 'الربط اتلغى من الكمبيوتر — اربط تاني من الإعدادات';
        });
      }
    } catch (_) {
      if (mounted && _seenPc) setState(() => _seenPc = false);
    }
  }

  // ---------------------------------------------------------- اكتشاف + ربط
  Future<List<PcFound>> _discover() async {
    final found = <String, PcFound>{};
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
      final targets = <String>{'255.255.255.255'};
      try {
        for (final ni in await NetworkInterface.list(
            type: InternetAddressType.IPv4, includeLoopback: false)) {
          for (final a in ni.addresses) {
            final parts = a.address.split('.');
            if (parts.length == 4) {
              targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
            }
          }
        }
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
    } catch (_) {
    } finally {
      s?.close();
    }
    return found.values.toList();
  }

  Future<String?> _pair(String ip, String code) async {
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final req = await c.postUrl(Uri.parse('http://$ip:$kHttpPort/pair'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'code': code.trim(), 'device': 'A2R PAD'}));
      final res = await req.close().timeout(const Duration(seconds: 4));
      final txt = await res.transform(utf8.decoder).join();
      c.close(force: true);
      final d = jsonDecode(txt) as Map<String, dynamic>;
      if (res.statusCode == 200 && d['token'] != null) {
        setState(() {
          _ip = ip;
          _token = d['token'].toString();
          _pcName = (d['name'] ?? '').toString();
        });
        await _save();
        _pollStatus();
        return null;
      }
      final err = (d['error'] ?? '').toString();
      if (err == 'pair_closed') {
        return 'الربط مقفول على الكمبيوتر — افتح A2R PC ودوس «اربط موبايل جديد» وبعدين اكتب الكود';
      }
      if (err.startsWith('locked')) return 'اتقفل مؤقتًا من كتر المحاولات — استنى دقيقة';
      return 'الكود غلط — اتأكد من الكود اللي ظاهر في A2R PC';
    } catch (_) {
      return 'مش عارف أوصل للكمبيوتر — اتأكد إن الموبايل والكمبيوتر على نفس الواي فاي وإن A2R PC شغال';
    }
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
        final u = math.min(w, h) * _scale; // وحدة قياس
        final face = u * 0.17, dpad = u * 0.135, stick = u * 0.34;
        final real = _shape == 1;
        return Stack(children: [
          if (real)
            Positioned.fill(
                child: CustomPaint(painter: _RealPadPainter(_opacity))),
          // مناطق لمس الكتف الكبيرة على الحافة العلوية (الرسم أصغر منها)
          Positioned(left: 0, top: 0, width: w * 0.27, height: h * 0.17,
              child: _shoulderZone('L2', bL2, u, false)),
          Positioned(left: 0, top: h * 0.17, width: w * 0.22, height: h * 0.15,
              child: _shoulderZone('L1', bL1, u, false)),
          Positioned(right: 0, top: 0, width: w * 0.27, height: h * 0.17,
              child: _shoulderZone('R2', bR2, u, true)),
          Positioned(right: 0, top: h * 0.17, width: w * 0.22, height: h * 0.15,
              child: _shoulderZone('R1', bR1, u, true)),
          // قفل السرعة جنب R1 وR2 — دوسة يقفل شغال على طول، ودوسة يفك
          Positioned(right: w * 0.275, top: h * 0.02,
              child: _lockBtn(bR2, _lockR2, u)),
          Positioned(right: w * 0.225, top: h * 0.185,
              child: _lockBtn(bR1, _lockR1, u)),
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
              IconButton(
                icon: const Icon(Icons.settings,
                    color: Colors.white54, size: 22),
                onPressed: () => _openSetup(),
                visualDensity: VisualDensity.compact,
              ),
            ]),
          ),
          if (!real) ...[
            // الأسهم شمال
            Positioned(left: w * 0.045, top: h * 0.34, child: _dpad(dpad)),
            // أزرار بلايستيشن يمين (معيّن)
            Positioned(right: w * 0.045, top: h * 0.30, child: _faceButtons(face)),
            // العصايتين تحت
            Positioned(left: w * 0.20, bottom: h * 0.045,
                child: _stick(stick, true)),
            Positioned(right: w * 0.20, bottom: h * 0.045,
                child: _stick(stick, false)),
            // Select / PS / Start في النص تحت
            Positioned(
              bottom: h * 0.05, left: w * 0.40, right: w * 0.40,
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _smallBtn('SELECT', bSelect, u),
                _smallBtn('PS', bPs, u),
                _smallBtn('START', bStart, u),
              ]),
            ),
            // L3 / R3 صغيرين جنب العصايات
            Positioned(left: w * 0.20 + stick + 6, bottom: h * 0.045,
                child: _smallBtn('L3', bL3, u)),
            Positioned(right: w * 0.20 + stick + 6, bottom: h * 0.045,
                child: _smallBtn('R3', bR3, u)),
          ] else ...[
            // الشكل الحقيقي: الأماكن الطبيعية على جسم الدراع المرسوم
            Positioned(left: w * 0.085, top: h * 0.335, child: _dpad(dpad)),
            Positioned(right: w * 0.085, top: h * 0.30, child: _faceButtons(face)),
            Positioned(left: w * 0.235, bottom: h * 0.075,
                child: _stick(stick, true)),
            Positioned(right: w * 0.235, bottom: h * 0.075,
                child: _stick(stick, false)),
            Positioned(
              top: h * 0.36, left: w * 0.40, right: w * 0.40,
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _smallBtn('SELECT', bSelect, u),
                _smallBtn('PS', bPs, u),
                _smallBtn('START', bStart, u),
              ]),
            ),
            Positioned(left: w * 0.235 + stick + 6, bottom: h * 0.075,
                child: _smallBtn('L3', bL3, u)),
            Positioned(right: w * 0.235 + stick + 6, bottom: h * 0.075,
                child: _smallBtn('R3', bR3, u)),
          ],
          // بانر التحديث فوق في النص (تحت أزرار التبديل السريع)
          Positioned(
            top: 74, left: w * 0.24, right: w * 0.24,
            child: const Directionality(
                textDirection: TextDirection.rtl, child: UpdBannerBar()),
          ),
          if (_testMode) _testOverlay(w, h),
        ]);
      }),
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
    final who = _player > 0 ? ' • لاعب $_player' : '';
    final lag = _rttMs != null && _seenPc ? ' • ${_rttMs}ms' : '';
    final text = _testMode
        ? 'وضع اختبار الأزرار (من غير إرسال)'
        : !_paired
            ? 'مش مربوط — دوس ⚙ واربط الكمبيوتر'
            : _padFull
                ? 'اللاعبين اكتملوا على الكمبيوتر (2) — استنى حد يفصل'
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
    final down = (_held[bit]?.isNotEmpty) ?? false;
    final real = _shape == 1;
    return Listener(
      onPointerDown: (e) => _press(bit, e.pointer, true),
      onPointerUp: (e) => _press(bit, e.pointer, false),
      onPointerCancel: (e) => _press(bit, e.pointer, false),
      child: Container(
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
      ),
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
    final down = ((_held[bit]?.isNotEmpty) ?? false) || locked;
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
        child: Container(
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
        ),
      ),
    );
  }

  Widget _smallBtn(String label, int bit, double u) {
    final down = (_held[bit]?.isNotEmpty) ?? false;
    return Listener(
      onPointerDown: (e) => _press(bit, e.pointer, true),
      onPointerUp: (e) => _press(bit, e.pointer, false),
      onPointerCancel: (e) => _press(bit, e.pointer, false),
      child: Container(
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
      ),
    );
  }

  Widget _dpad(double s) {
    Widget cell(int? bit, IconData? icon) => bit == null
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
    Widget fb(int bit, String glyph, Color c) => _btn(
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
    final x = left ? _lx : _rx;
    final y = left ? _ly : _ry;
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
          player: _player, players: _players, rttMs: _rttMs,
          onTest: () {
            _sendBye();
            setState(() { _testMode = true; _lastTestBit = -1; });
          },
          onForget: () async {
            _sendBye();
            setState(() { _ip = ''; _token = ''; _pcName = ''; _seenPc = false; });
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
  final Future<String?> Function(String, String) pair;
  final void Function(double, double, bool) onSettings;
  final Future<void> Function() onForget;
  final int shape;
  final void Function(int) onShape;
  final bool gameRumble;
  final void Function(bool) onGameRumble;
  final List<PadProfile> profiles;
  final int profileIdx;
  final void Function(List<PadProfile>, int) onProfiles;
  final int player, players;
  final int? rttMs;
  final VoidCallback onTest;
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
    required this.player, required this.players, required this.rttMs,
    required this.onTest,
  });
  @override
  State<_SetupDialog> createState() => _SetupDialogState();
}

class _SetupDialogState extends State<_SetupDialog> {
  List<PcFound> _found = [];
  bool _searching = false, _pairing = false;
  String _msg = '';
  PcFound? _sel;
  final _code = TextEditingController();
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

  @override
  void initState() {
    super.initState();
    _profileName.text = _profiles[_pIdx].name;
    if (!widget.paired) _search();
  }

  @override
  void dispose() {
    _code.dispose();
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
        _msg = 'مش لاقي كمبيوتر على الشبكة — اتأكد إن A2R PC شغال وإنكم على نفس الواي فاي';
      }
    });
  }

  Future<void> _doPair() async {
    if (_sel == null) return;
    setState(() { _pairing = true; _msg = ''; });
    final err = await widget.pair(_sel!.ip, _code.text);
    if (!mounted) return;
    setState(() { _pairing = false; _msg = err ?? 'اتربط ✓'; });
    if (err == null) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('A2R PAD — دراع اللعب'),
      content: SizedBox(
        width: 420,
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
                    '${widget.player > 0 ? 'إنت لاعب ${widget.player}' : ''}'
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
              const Text('١) افتح A2R PC على الكمبيوتر (نفس الواي فاي)\n'
                  '٢) لو الكود مش ظاهر دوس «اربط موبايل جديد»\n'
                  '٣) اختار الكمبيوتر واكتب الكود اللي ظاهر عنده'),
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
                  child: TextField(
                    controller: _code,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    decoration: const InputDecoration(
                        labelText: 'كود الربط (6 أرقام)', counterText: ''),
                  ),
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
            Text('حجم الأزرار: ${(_scale * 100).round()}%'),
            Slider(value: _scale, min: 0.75, max: 1.25,
                onChanged: (v) { setState(() => _scale = v);
                  widget.onSettings(_scale, _opacity, _vibrate); }),
            Text('شفافية الأزرار: ${(_opacity * 100).round()}%'),
            Slider(value: _opacity, min: 0.35, max: 1.0,
                onChanged: (v) { setState(() => _opacity = v);
                  widget.onSettings(_scale, _opacity, _vibrate); }),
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
