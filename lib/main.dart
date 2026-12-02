import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

const _ch = MethodChannel('montage/native');
const _imgExt = ['jpg', 'jpeg', 'png', 'webp', 'bmp'];
const _sizes = <String, List<int>>{
  '9:16': [720, 1280],
  '16:9': [1280, 720],
  '1:1': [720, 720],
  '4:5': [720, 900],
};
const _ratios = <String, double>{'9:16': 9 / 16, '16:9': 16 / 9, '1:1': 1.0, '4:5': 4 / 5};
// [r, g, b, extra saturation]
const _filters = <String, List<double>>{
  'none': [1.0, 1.0, 1.0, 0.0],
  'bw': [1.0, 1.0, 1.0, -1.0],
  'warm': [1.12, 1.0, 0.85, 0.0],
  'cool': [0.88, 1.0, 1.12, 0.0],
  'vintage': [1.1, 0.95, 0.8, -0.3],
};
const _filterNames = <String, String>{
  'none': 'بدون',
  'bw': 'أبيض وأسود',
  'warm': 'دافئ',
  'cool': 'بارد',
  'vintage': 'قديم',
};
const _palette = [Colors.white, Colors.yellow, Colors.redAccent, Colors.cyanAccent, Colors.greenAccent, Colors.black];

void main() => runApp(const MontageApp());

class MontageApp extends StatelessWidget {
  const MontageApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'مونتاج',
        theme: ThemeData(
            useMaterial3: true, brightness: Brightness.dark, colorSchemeSeed: const Color(0xFFF0900C)),
        builder: (c, w) => Directionality(textDirection: TextDirection.rtl, child: w!),
        home: const Editor(),
      );
}

class TextItem {
  String text;
  double x, y, size;
  Color color;
  TextItem(this.text, {this.x = 0, this.y = 0.6, this.size = 0.08, this.color = Colors.white});
  TextItem copy() => TextItem(text, x: x, y: y, size: size, color: color);
}

class Clip {
  final String path, name;
  final bool image;
  final double srcDur;
  double inS = 0, outS, speed = 1, volume = 1, bright = 0, contrast = 0, sat = 0;
  int rot = 0;
  String filter = 'none';
  List<TextItem> texts = [];
  Clip(this.path, this.name, this.image, this.srcDur) : outS = srcDur;
  double get dur => (outS - inS) / (image ? 1 : speed);
  Clip copy() {
    final c = Clip(path, name, image, srcDur)
      ..inS = inS
      ..outS = outS
      ..speed = speed
      ..volume = volume
      ..bright = bright
      ..contrast = contrast
      ..sat = sat
      ..rot = rot
      ..filter = filter;
    c.texts = texts.map((t) => t.copy()).toList();
    return c;
  }
}

// [brightness, contrast, saturation, r, g, b]
List<double> fx(Clip c) {
  final f = _filters[c.filter]!;
  return [c.bright, c.contrast, (c.sat + f[3]).clamp(-1.0, 1.0).toDouble(), f[0], f[1], f[2]];
}

List<double> _mul(List<double> a, List<double> b) {
  final r = List<double>.filled(20, 0);
  for (var i = 0; i < 4; i++) {
    for (var k = 0; k < 5; k++) {
      var s = k == 4 ? a[i * 5 + 4] : 0.0;
      for (var j = 0; j < 4; j++) {
        s += a[i * 5 + j] * b[j * 5 + k];
      }
      r[i * 5 + k] = s;
    }
  }
  return r;
}

List<double> _matrix(Clip c) {
  final e = fx(c);
  final o1 = 255 * e[0];
  final bri = <double>[1, 0, 0, 0, o1, 0, 1, 0, 0, o1, 0, 0, 1, 0, o1, 0, 0, 0, 1, 0];
  final k = 1 + e[1], o2 = 128 * (1 - k);
  final con = <double>[k, 0, 0, 0, o2, 0, k, 0, 0, o2, 0, 0, k, 0, o2, 0, 0, 0, 1, 0];
  final s = 1 + e[2];
  const lr = 0.2126, lg = 0.7152, lb = 0.0722;
  final sat = <double>[
    lr * (1 - s) + s, lg * (1 - s), lb * (1 - s), 0, 0,
    lr * (1 - s), lg * (1 - s) + s, lb * (1 - s), 0, 0,
    lr * (1 - s), lg * (1 - s), lb * (1 - s) + s, 0, 0,
    0, 0, 0, 1, 0
  ];
  final rgb = <double>[e[3], 0, 0, 0, 0, 0, e[4], 0, 0, 0, 0, 0, e[5], 0, 0, 0, 0, 0, 1, 0];
  return _mul(rgb, _mul(sat, _mul(con, bri)));
}

String _fmt(double s) {
  final m = s ~/ 60;
  return '$m:${(s - m * 60).toStringAsFixed(1).padLeft(4, '0')}';
}

class Editor extends StatefulWidget {
  const Editor({super.key});
  @override
  State<Editor> createState() => _EditorState();
}

class _EditorState extends State<Editor> {
  List<Clip> _clips = [];
  final List<List<Clip>> _hist = [];
  int _sel = -1, _cur = 0, _last = 0;
  double _t = 0, _imgLocal = 0, _musicVol = 0.7, _musicDur = 0;
  double? _pend;
  bool _playing = false, _busy = false, _loading = false;
  VideoPlayerController? _vc, _mc;
  String? _vcPath, _music, _musicName;
  String _ratio = '9:16';
  int? _prog;
  Timer? _timer;
  final _sw = Stopwatch()..start();
  final _sc = ScrollController();
  static const _pps = 42.0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 40), (_) => _tick());
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'progress' && mounted) setState(() => _prog = (c.arguments as num).toInt());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _vc?.dispose();
    _mc?.dispose();
    _sc.dispose();
    super.dispose();
  }

  Clip? get _c => (_sel >= 0 && _sel < _clips.length) ? _clips[_sel] : null;
  double get _total => _clips.fold(0.0, (a, c) => a + c.dur);
  double _start(int i) {
    var s = 0.0;
    for (var k = 0; k < i; k++) {
      s += _clips[k].dur;
    }
    return s;
  }

  int _idxAt(double t) {
    var s = 0.0;
    for (var i = 0; i < _clips.length; i++) {
      s += _clips[i].dur;
      if (t < s) return i;
    }
    return _clips.length - 1;
  }

  double _w(Clip c) => (c.dur * _pps).clamp(64.0, 4000.0).toDouble();

  void _msg(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(s)));
  }

  void _snap() {
    _hist.add(_clips.map((c) => c.copy()).toList());
    if (_hist.length > 30) _hist.removeAt(0);
  }

  void _undo() {
    if (_hist.isEmpty) return _msg('لا يوجد ما يمكن التراجع عنه');
    _clips = _hist.removeLast();
    _sel = -1;
    _afterEdit();
  }

  void _afterEdit() {
    if (_clips.isEmpty) {
      final v = _vc;
      _vc = null;
      _vcPath = null;
      _t = 0;
      _cur = 0;
      _playing = false;
      _mc?.pause();
      WidgetsBinding.instance.addPostFrameCallback((_) => v?.dispose());
    } else {
      _cur = _cur.clamp(0, _clips.length - 1);
      _goto(_t);
    }
    if (mounted) setState(() {});
  }

  // ---------- playback ----------
  Future<void> _activate(int i, {double local = 0}) async {
    if (i < 0 || i >= _clips.length) return;
    _cur = i;
    _busy = true;
    final c = _clips[i];
    try {
      if (c.image) {
        _imgLocal = local;
        await _vc?.pause();
      } else {
        if (_vcPath != c.path) {
          final old = _vc;
          _vc = null;
          _vcPath = null;
          if (mounted) setState(() {});
          await WidgetsBinding.instance.endOfFrame;
          await old?.dispose();
          final v = VideoPlayerController.file(File(c.path));
          await v.initialize();
          _vc = v;
          _vcPath = c.path;
        }
        final v = _vc!;
        await v.setVolume(c.volume);
        await v.setPlaybackSpeed(c.speed);
        await v.seekTo(Duration(milliseconds: ((c.inS + local * c.speed) * 1000).round()));
        if (_playing) {
          await v.play();
        } else {
          await v.pause();
        }
      }
    } catch (_) {
      _msg('تعذر تشغيل المقطع');
    }
    _busy = false;
    if (mounted) setState(() {});
  }

  Future<void> _goto(double t) async {
    if (_clips.isEmpty) return;
    _t = t.clamp(0.0, _total).toDouble();
    if (_busy) {
      _pend = _t;
      return;
    }
    final i = _idxAt(_t);
    await _activate(i, local: (_t - _start(i)).clamp(0.0, _clips[i].dur).toDouble());
    _mc?.seekTo(Duration(milliseconds: (_t * 1000).round()));
    final p = _pend;
    if (p != null) {
      _pend = null;
      await _goto(p);
    }
  }

  Future<void> _play() async {
    if (_clips.isEmpty) return;
    if (_t >= _total - 0.05) await _goto(0);
    _playing = true;
    _last = _sw.elapsedMilliseconds;
    if (!_clips[_cur].image) await _vc?.play();
    final m = _mc;
    if (m != null && _t < _musicDur) {
      await m.seekTo(Duration(milliseconds: (_t * 1000).round()));
      await m.play();
    }
    if (mounted) setState(() {});
  }

  void _pause() {
    _playing = false;
    _vc?.pause();
    _mc?.pause();
    if (mounted) setState(() {});
  }

  void _tick() {
    if (!_playing || _busy || _clips.isEmpty || !mounted) return;
    final now = _sw.elapsedMilliseconds;
    final dt = (now - _last) / 1000;
    _last = now;
    final c = _clips[_cur];
    final s = _start(_cur);
    double local;
    if (c.image) {
      _imgLocal += dt;
      local = _imgLocal;
    } else {
      final v = _vc;
      if (v == null || !v.value.isInitialized) return;
      local = (v.value.position.inMilliseconds / 1000 - c.inS) / c.speed;
      if (v.value.position >= v.value.duration) local = c.dur;
    }
    if (local >= c.dur - 0.03) {
      if (_cur + 1 < _clips.length) {
        _t = s + c.dur;
        _activate(_cur + 1);
      } else {
        _t = _total;
        _pause();
      }
      return;
    }
    _t = s + local.clamp(0.0, c.dur).toDouble();
    if (_sc.hasClients) {
      final x = _playheadX(), vw = _sc.position.viewportDimension;
      if (x > _sc.offset + vw - 40 || x < _sc.offset) {
        _sc.jumpTo((x - 40).clamp(0.0, _sc.position.maxScrollExtent).toDouble());
      }
    }
    setState(() {});
  }

  double _playheadX() {
    var x = 12.0;
    for (var i = 0; i < _clips.length; i++) {
      final w = _w(_clips[i]);
      if (i == _cur) return x + w * ((_t - _start(i)).clamp(0.0, _clips[i].dur) / _clips[i].dur);
      x += w + 2;
    }
    return x;
  }

  // ---------- import ----------
  Future<void> _addMedia() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.media, allowMultiple: true);
    if (r == null) return;
    setState(() => _loading = true);
    _snap();
    for (final f in r.files) {
      final p = f.path;
      if (p == null) continue;
      try {
        if (_imgExt.contains(p.split('.').last.toLowerCase())) {
          _clips.add(Clip(p, f.name, true, 3));
        } else {
          final v = VideoPlayerController.file(File(p));
          await v.initialize();
          final d = v.value.duration.inMilliseconds / 1000;
          await v.dispose();
          if (d <= 0) throw Exception('empty');
          _clips.add(Clip(p, f.name, false, d));
        }
      } catch (_) {
        _msg('تعذر فتح الملف: ${f.name}');
      }
    }
    setState(() => _loading = false);
    if (_clips.isNotEmpty) {
      _sel = _clips.length - 1;
      await _goto(_start(_sel));
    }
  }

  Future<void> _addMusic() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.audio);
    final f = r?.files.single;
    if (f == null || f.path == null) return;
    try {
      final v = VideoPlayerController.file(File(f.path!));
      await v.initialize();
      await v.setVolume(_musicVol);
      final old = _mc;
      setState(() {
        _mc = v;
        _music = f.path;
        _musicName = f.name;
        _musicDur = v.value.duration.inMilliseconds / 1000;
      });
      await old?.dispose();
      await v.seekTo(Duration(milliseconds: (_t * 1000).round()));
      if (_playing) await v.play();
    } catch (_) {
      _msg('تعذر فتح ملف الصوت');
    }
  }

  // ---------- edit actions ----------
  void _need(void Function(Clip c) f) {
    final c = _c;
    if (c == null) return _msg('اختر مقطعاً من الخط الزمني أولاً');
    f(c);
  }

  void _split(Clip c) {
    final local = _t - _start(_sel);
    if (local < 0.2 || local > c.dur - 0.2) return _msg('ضع المؤشر داخل المقطع المختار لتقسيمه');
    _snap();
    final b = c.copy();
    if (c.image) {
      b.outS = c.outS - local;
      c.outS = local;
    } else {
      final at = c.inS + local * c.speed;
      c.outS = at;
      b.inS = at;
    }
    _clips.insert(_sel + 1, b);
    _sel += 1;
    _afterEdit();
  }

  void _dup(Clip c) {
    _snap();
    _clips.insert(_sel + 1, c.copy());
    _sel += 1;
    _afterEdit();
  }

  void _del() {
    _snap();
    _clips.removeAt(_sel);
    _sel = -1;
    _t = _t.clamp(0.0, _total).toDouble();
    _afterEdit();
  }

  void _rot(Clip c) {
    _snap();
    c.rot = (c.rot + 90) % 360;
    setState(() {});
  }

  void _sheet(Widget Function(void Function(void Function())) b) {
    _snap();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, set) => SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.of(ctx).viewInsets.bottom),
            child: SingleChildScrollView(
                child: b((f) {
              set(f);
              setState(() {});
            })),
          ),
        ),
      ),
    ).whenComplete(_afterEdit);
  }

  Widget _sl(String label, double v, double mn, double mx, ValueChanged<double> f, {int? div}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label),
          Slider(value: v.clamp(mn, mx).toDouble(), min: mn, max: mx, divisions: div, onChanged: f),
        ],
      );

  void _trimSheet(Clip c) => _sheet((set) => Column(mainAxisSize: MainAxisSize.min, children: [
        if (c.image)
          _sl('مدة الصورة ${c.outS.toStringAsFixed(1)} ثانية', c.outS, 0.5, 15, (v) => set(() => c.outS = v))
        else ...[
          Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text('من ${_fmt(c.inS)} إلى ${_fmt(c.outS)}  |  المدة ${c.dur.toStringAsFixed(1)} ثانية')),
          RangeSlider(
            values: RangeValues(c.inS.clamp(0.0, c.srcDur).toDouble(), c.outS.clamp(0.0, c.srcDur).toDouble()),
            min: 0,
            max: c.srcDur,
            onChanged: (r) {
              if (r.end - r.start >= 0.2) {
                set(() {
                  c.inS = r.start;
                  c.outS = r.end;
                });
              }
            },
          ),
        ],
      ]));

  void _speedSheet(Clip c) => _sheet((set) => _sl(
      'السرعة ${c.speed}x', c.speed, 0.25, 4, (v) => set(() => c.speed = (v * 4).round() / 4),
      div: 15));

  void _volSheet(Clip c) => _sheet((set) => _sl(
      'مستوى صوت المقطع ${(c.volume * 100).round()}%', c.volume, 0, 1, (v) => set(() => c.volume = v),
      div: 20));

  void _filterSheet(Clip c) => _sheet((set) => Column(mainAxisSize: MainAxisSize.min, children: [
        Wrap(spacing: 8, children: [
          for (final k in _filters.keys)
            ChoiceChip(label: Text(_filterNames[k]!), selected: c.filter == k, onSelected: (_) => set(() => c.filter = k)),
        ]),
        _sl('السطوع', c.bright, -0.5, 0.5, (v) => set(() => c.bright = v)),
        _sl('التباين', c.contrast, -0.5, 0.5, (v) => set(() => c.contrast = v)),
        _sl('التشبع', c.sat, -1, 1, (v) => set(() => c.sat = v)),
        TextButton(
            onPressed: () => set(() {
                  c.bright = 0;
                  c.contrast = 0;
                  c.sat = 0;
                  c.filter = 'none';
                }),
            child: const Text('إعادة الضبط')),
      ]));

  void _textSheet(Clip c) {
    var ti = c.texts.isEmpty ? -1 : 0;
    _sheet((set) {
      final t = (ti >= 0 && ti < c.texts.length) ? c.texts[ti] : null;
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, children: [
          for (var i = 0; i < c.texts.length; i++)
            ChoiceChip(label: Text('نص ${i + 1}'), selected: i == ti, onSelected: (_) => set(() => ti = i)),
          ActionChip(
              avatar: const Icon(Icons.add, size: 18),
              label: const Text('إضافة نص'),
              onPressed: () => set(() {
                    c.texts.add(TextItem('نص جديد'));
                    ti = c.texts.length - 1;
                  })),
        ]),
        if (t != null) ...[
          const SizedBox(height: 8),
          TextFormField(
            key: ValueKey('$ti-${c.texts.length}'),
            initialValue: t.text,
            onChanged: (v) {
              t.text = v;
              setState(() {});
            },
            decoration: const InputDecoration(labelText: 'النص'),
          ),
          _sl('الموضع الأفقي', t.x, -0.9, 0.9, (v) => set(() => t.x = v)),
          _sl('الموضع الرأسي', t.y, -0.9, 0.9, (v) => set(() => t.y = v)),
          _sl('الحجم', t.size, 0.03, 0.2, (v) => set(() => t.size = v)),
          Row(children: [
            for (final col in _palette)
              GestureDetector(
                onTap: () => set(() => t.color = col),
                child: Container(
                  width: 34,
                  height: 34,
                  margin: const EdgeInsetsDirectional.only(end: 10),
                  decoration: BoxDecoration(
                      color: col,
                      shape: BoxShape.circle,
                      border: Border.all(color: t.color == col ? Colors.orange : Colors.white24, width: 3)),
                ),
              ),
          ]),
          TextButton.icon(
              onPressed: () => set(() {
                    c.texts.removeAt(ti);
                    ti = c.texts.isEmpty ? -1 : 0;
                  }),
              icon: const Icon(Icons.delete_outline),
              label: const Text('حذف النص')),
        ] else
          const Padding(padding: EdgeInsets.all(12), child: Text('أضف نصاً ليظهر فوق هذا المقطع.')),
      ]);
    });
  }

  void _ratioSheet() => _sheet((set) => Wrap(spacing: 8, children: [
        for (final k in _ratios.keys)
          ChoiceChip(label: Text(k), selected: _ratio == k, onSelected: (_) => set(() => _ratio = k)),
      ]));

  void _musicSheet() {
    if (_mc == null) {
      _addMusic();
      return;
    }
    _sheet((set) => Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.music_note), title: Text(_musicName ?? ''), subtitle: Text(_fmt(_musicDur))),
          _sl('مستوى الموسيقى ${(_musicVol * 100).round()}%', _musicVol, 0, 1, (v) {
            set(() => _musicVol = v);
            _mc?.setVolume(v);
          }, div: 20),
          Row(children: [
            TextButton.icon(onPressed: () { Navigator.pop(context); _addMusic(); }, icon: const Icon(Icons.swap_horiz), label: const Text('تغيير')),
            TextButton.icon(
                onPressed: () {
                  final m = _mc;
                  setState(() {
                    _mc = null;
                    _music = null;
                    _musicName = null;
                    _musicDur = 0;
                  });
                  m?.dispose();
                  Navigator.pop(context);
                },
                icon: const Icon(Icons.delete_outline),
                label: const Text('إزالة')),
          ]),
        ]));
  }

  // ---------- export ----------
  Future<void> _export() async {
    if (_clips.isEmpty) return _msg('أضف مقطعاً أولاً');
    _pause();
    final sz = _sizes[_ratio]!;
    setState(() => _prog = 0);
    try {
      final r = await _ch.invokeMethod<String>('export', {
        'w': sz[0],
        'h': sz[1],
        'clips': [
          for (final c in _clips)
            {
              'path': c.path,
              'image': c.image,
              'start': (c.inS * 1000).round(),
              'end': (c.outS * 1000).round(),
              'speed': c.speed,
              'volume': c.volume,
              'rot': c.rot,
              'fx': fx(c),
              'texts': [
                for (final t in c.texts)
                  {'text': t.text, 'x': t.x, 'y': t.y, 'size': t.size, 'color': t.color.toARGB32()}
              ],
            }
        ],
        'music': _music == null
            ? null
            : {'path': _music, 'volume': _musicVol, 'dur': (_musicDur * 1000).round()},
      });
      _msg('تم حفظ الفيديو في: $r');
    } on PlatformException catch (e) {
      if (e.code != 'CANCEL') _msg('فشل التصدير: ${e.message}');
    } finally {
      if (mounted) setState(() => _prog = null);
    }
  }

  // ---------- UI ----------
  Widget _frame(Clip c) {
    final v = _vc;
    Widget m;
    if (c.image) {
      m = Image.file(File(c.path), fit: BoxFit.contain);
    } else if (v != null && v.value.isInitialized && _vcPath == c.path) {
      m = FittedBox(
          fit: BoxFit.contain,
          child: SizedBox(width: v.value.size.width, height: v.value.size.height, child: VideoPlayer(v)));
    } else {
      m = const Center(child: CircularProgressIndicator());
    }
    m = ColorFiltered(
      colorFilter: ColorFilter.matrix(_matrix(c)),
      child: RotatedBox(quarterTurns: (c.rot ~/ 90) % 4, child: SizedBox.expand(child: m)),
    );
    return LayoutBuilder(
      builder: (ctx, bc) => Stack(fit: StackFit.expand, children: [
        m,
        for (final t in c.texts)
          if (t.text.isNotEmpty)
            Align(
              alignment: Alignment(t.x, t.y),
              child: Text(t.text,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: t.color, fontSize: t.size * bc.maxWidth, fontWeight: FontWeight.bold)),
            ),
      ]),
    );
  }

  Widget _tool(IconData i, String l, VoidCallback f) => InkWell(
        onTap: f,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(i),
            const SizedBox(height: 2),
            Text(l, style: const TextStyle(fontSize: 11)),
          ]),
        ),
      );

  Widget _timeline() {
    final scheme = Theme.of(context).colorScheme;
    final w = _clips.fold(24.0, (a, c) => a + _w(c) + 2);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: SingleChildScrollView(
        controller: _sc,
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: w + 24,
          height: 104,
          child: Stack(children: [
            Positioned(
              left: 12,
              top: 6,
              child: Row(children: [
                for (var i = 0; i < _clips.length; i++)
                  GestureDetector(
                    onTap: () {
                      setState(() => _sel = i);
                      _goto(_start(i));
                    },
                    child: Container(
                      width: _w(_clips[i]),
                      height: 56,
                      margin: const EdgeInsets.only(right: 2),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: _clips[i].image ? const Color(0xFF2F6F55) : const Color(0xFF2C5C8F),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: i == _sel ? scheme.primary : Colors.transparent, width: 2.5),
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Icon(_clips[i].image ? Icons.image : Icons.movie, size: 14),
                          const SizedBox(width: 4),
                          Text('${_clips[i].dur.toStringAsFixed(1)}s', style: const TextStyle(fontSize: 11)),
                          if (_clips[i].texts.isNotEmpty) const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.title, size: 14)),
                        ]),
                        Text(_clips[i].name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10)),
                      ]),
                    ),
                  ),
              ]),
            ),
            if (_mc != null)
              Positioned(
                left: 12,
                top: 68,
                child: Container(
                  width: (w - 24).clamp(80.0, 100000.0).toDouble(),
                  height: 28,
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(color: const Color(0xFF8A4F2B), borderRadius: BorderRadius.circular(8)),
                  child: Text(_musicName ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
                ),
              ),
            if (_clips.isNotEmpty)
              Positioned(left: _playheadX() - 1, top: 0, bottom: 0, child: Container(width: 2, color: scheme.primary)),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = _total;
    return Scaffold(
      appBar: AppBar(
        title: const Text('مونتاج'),
        actions: [
          IconButton(onPressed: _undo, icon: const Icon(Icons.undo), tooltip: 'تراجع'),
          Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: FilledButton(onPressed: _export, child: const Text('تصدير'))),
        ],
      ),
      body: Stack(children: [
        SafeArea(
          top: false,
          child: Column(children: [
            Expanded(
              child: Center(
                child: AspectRatio(
                  aspectRatio: _ratios[_ratio]!,
                  child: ClipRect(
                    child: Container(
                      color: Colors.black,
                      child: _clips.isEmpty
                          ? Center(
                              child: Column(mainAxisSize: MainAxisSize.min, children: [
                                const Icon(Icons.movie_creation_outlined, size: 52),
                                const SizedBox(height: 10),
                                const Text('ابدأ بإضافة فيديو أو صورة'),
                                const SizedBox(height: 12),
                                FilledButton.icon(onPressed: _addMedia, icon: const Icon(Icons.add), label: const Text('إضافة')),
                              ]),
                            )
                          : _frame(_clips[_cur.clamp(0, _clips.length - 1)]),
                    ),
                  ),
                ),
              ),
            ),
            Row(children: [
              IconButton(
                  onPressed: _clips.isEmpty ? null : (_playing ? _pause : _play),
                  icon: Icon(_playing ? Icons.pause_circle : Icons.play_circle, size: 36)),
              Expanded(
                child: Slider(
                  value: _t.clamp(0.0, total > 0 ? total : 1.0).toDouble(),
                  max: total > 0 ? total : 1,
                  onChanged: _clips.isEmpty
                      ? null
                      : (v) {
                          setState(() => _t = v);
                          _goto(v);
                        },
                ),
              ),
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text('${_fmt(_t)} / ${_fmt(total)}', style: const TextStyle(fontSize: 12))),
            ]),
            SizedBox(height: 104, child: _timeline()),
            const Divider(height: 1),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                _tool(Icons.add_photo_alternate_outlined, 'إضافة', _addMedia),
                _tool(Icons.music_note, 'موسيقى', _musicSheet),
                _tool(Icons.aspect_ratio, 'الأبعاد', _ratioSheet),
                _tool(Icons.content_cut, 'قص', () => _need(_trimSheet)),
                _tool(Icons.call_split, 'تقسيم', () => _need(_split)),
                _tool(Icons.speed, 'سرعة', () => _need((c) => c.image ? _msg('السرعة للفيديو فقط') : _speedSheet(c))),
                _tool(Icons.volume_up, 'الصوت', () => _need((c) => c.image ? _msg('الصور بلا صوت') : _volSheet(c))),
                _tool(Icons.tune, 'فلتر', () => _need(_filterSheet)),
                _tool(Icons.title, 'نص', () => _need(_textSheet)),
                _tool(Icons.rotate_right, 'تدوير', () => _need(_rot)),
                _tool(Icons.copy, 'نسخ', () => _need(_dup)),
                _tool(Icons.delete_outline, 'حذف', () => _need((_) => _del())),
              ]),
            ),
          ]),
        ),
        if (_loading) Positioned.fill(child: Container(color: Colors.black54, child: const Center(child: CircularProgressIndicator()))),
        if (_prog != null)
          Positioned.fill(
            child: Container(
              color: Colors.black87,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text('جارٍ التصدير ${_prog!}%'),
                    const SizedBox(height: 12),
                    LinearProgressIndicator(value: _prog! / 100),
                    const SizedBox(height: 16),
                    TextButton(onPressed: () => _ch.invokeMethod('cancel'), child: const Text('إلغاء')),
                  ]),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}
