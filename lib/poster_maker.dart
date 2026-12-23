import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

const Color _posterBrand = Color(0xFF167C68);
const Color _posterGold = Color(0xFFD6B45B);

class PosterMakerPage extends StatefulWidget {
  final List<Map<String, dynamic>> files;
  const PosterMakerPage({super.key, required this.files});

  @override
  State<PosterMakerPage> createState() => _PosterMakerPageState();
}

class _PosterMakerPageState extends State<PosterMakerPage> {
  final GlobalKey _posterKey = GlobalKey();
  final ImagePicker _picker = ImagePicker();
  String? _selectedRecordId;
  String? _manualPhoto;
  List<String> _extraPhotos = [];
  int _style = 0;
  bool _sharing = false;
  final TextEditingController _headline = TextEditingController(text: 'فروش ویژه');

  Map<String, dynamic>? get _record {
    if (widget.files.isEmpty) return null;
    return widget.files.cast<Map<String, dynamic>?>().firstWhere(
      (item) => (item?['recordId'] ?? item?['createdAt'] ?? '').toString() == _selectedRecordId,
      orElse: () => widget.files.first,
    );
  }

  @override
  void initState() {
    super.initState();
    if (widget.files.isNotEmpty) {
      _selectedRecordId = (widget.files.first['recordId'] ?? widget.files.first['createdAt'] ?? '').toString();
    }
  }

  @override
  void didUpdateWidget(covariant PosterMakerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.files.isNotEmpty && !widget.files.any((item) =>
        (item['recordId'] ?? item['createdAt'] ?? '').toString() == _selectedRecordId)) {
      _selectedRecordId = (widget.files.first['recordId'] ?? widget.files.first['createdAt'] ?? '').toString();
    }
  }

  @override
  void dispose() {
    _headline.dispose();
    super.dispose();
  }

  String _value(dynamic value, [String fallback = '']) {
    final text = (value ?? '').toString().trim();
    return text.isEmpty || text == 'null' ? fallback : _englishDigits(text);
  }

  String _englishDigits(String value) {
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    const ar = '٠١٢٣٤٥٦٧٨٩';
    const en = '0123456789';
    var result = value;
    for (var i = 0; i < 10; i++) {
      result = result.replaceAll(fa[i], en[i]).replaceAll(ar[i], en[i]);
    }
    return result;
  }

  List<String> get _recordPhotos {
    final raw = _record?['media'];
    if (raw is! List) return [];
    return raw.map((item) => item.toString()).where((path) =>
      RegExp(r'\.(jpg|jpeg|png|webp|heic)$', caseSensitive: false).hasMatch(path) &&
      File(path).existsSync()).toList();
  }

  List<String> get _photos {
    final result = <String>[];
    if (_manualPhoto != null && File(_manualPhoto!).existsSync()) result.add(_manualPhoto!);
    result.addAll(_extraPhotos.where((path) => File(path).existsSync() && !result.contains(path)));
    for (final path in _recordPhotos) {
      if (!result.contains(path)) result.add(path);
    }
    return result;
  }

  Future<void> _pickPhotos() async {
    try {
      final picked = await _picker.pickMultiImage(imageQuality: 95);
      if (picked.isEmpty || !mounted) return;
      setState(() {
        _extraPhotos = [..._extraPhotos, ...picked.map((item) => item.path)].toSet().toList();
        _manualPhoto ??= picked.first.path;
      });
    } catch (error) {
      if (mounted) _message('انتخاب عکس انجام نشد: $error');
    }
  }

  Future<void> _chooseCover() async {
    final picked = await _picker.pickImage(source: ImageSource.gallery, imageQuality: 95);
    if (picked != null && mounted) setState(() => _manualPhoto = picked.path);
  }

  void _message(String value) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(value)));
  }

  Future<void> _sharePoster() async {
    if (_photos.isEmpty) {
      _message('ابتدا حداقل یک عکس از ملک انتخاب کن.');
      return;
    }
    if (_sharing) return;
    setState(() => _sharing = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      final boundary = _posterKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) throw StateError('پیش‌نمایش پوستر آماده نیست.');
      final image = await boundary.toImage(pixelRatio: 3);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (data == null) throw StateError('ساخت تصویر پوستر ناموفق بود.');
      final Uint8List bytes = data.buffer.asUint8List();
      final appDirectory = await getApplicationDocumentsDirectory();
      final posterDirectory = Directory('${appDirectory.path}/taj_mahal_posters');
      await posterDirectory.create(recursive: true);
      final file = File('${posterDirectory.path}/taj_mahal_poster_${DateTime.now().millisecondsSinceEpoch}.png');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'image/png', name: 'taj-mahal-poster.png')],
        text: 'فایل ویژه از املاک تاج محل پونک',
      );
    } catch (error) {
      if (mounted) _message('آماده‌سازی پوستر انجام نشد: $error');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final record = _record;
    final photos = _photos;
    final area = _value(record?['area'], '—');
    final bedrooms = _value(record?['bedrooms'], '—');
    final floor = _value(record?['floor'], '—');
    final location = _value(record?['address'], 'موقعیت ملک');
    final price = _value(record?['price'], 'جهت اطلاع تماس بگیرید');
    final parking = _value(record?['parking']);
    final elevator = _value(record?['elevator']);
    final storage = _value(record?['storage']);
    final styleBackground = _style == 1 ? const Color(0xFF20252A) : _style == 2 ? const Color(0xFFF4F2EC) : const Color(0xFF123D39);
    final foreground = _style == 2 ? const Color(0xFF20252A) : Colors.white;
    final accent = _style == 2 ? _posterBrand : _posterGold;

    return Scaffold(
      appBar: AppBar(title: const Text('پوستر ساز تاج محل')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          if (widget.files.isNotEmpty) ...[
            const Text('انتخاب از دفتر فایل', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: widget.files.any((item) => (item['recordId'] ?? item['createdAt'] ?? '').toString() == _selectedRecordId)
                  ? _selectedRecordId : (widget.files.first['recordId'] ?? widget.files.first['createdAt'] ?? '').toString(),
              isExpanded: true,
              decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'یک فایل را انتخاب کن'),
              items: widget.files.map((item) {
                final id = (item['recordId'] ?? item['createdAt'] ?? '').toString();
                final label = '${_value(item['area'], '؟')} متر | ${_value(item['bedrooms'], '؟')} خواب | ${_value(item['address'], 'بدون نشانی')}';
                return DropdownMenuItem(value: id, child: Text(label, overflow: TextOverflow.ellipsis));
              }).toList(),
              onChanged: (value) => setState(() {
                _selectedRecordId = value;
                _manualPhoto = null;
                _extraPhotos = [];
              }),
            ),
            const SizedBox(height: 12),
          ] else
            const Card(child: Padding(
              padding: EdgeInsets.all(12),
              child: Text('هنوز فایلی در دفتر فایل ثبت نشده است. می‌توانی عکس انتخاب کنی؛ برای درج مشخصات، ابتدا ملک را در بخش فایل‌ها ثبت کن.'),
            )),
          Row(children: [
            Expanded(child: OutlinedButton.icon(
              onPressed: _pickPhotos,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: const Text('افزودن عکس'),
            )),
            const SizedBox(width: 8),
            Expanded(child: OutlinedButton.icon(
              onPressed: photos.isEmpty ? null : _chooseCover,
              icon: const Icon(Icons.photo),
              label: const Text('انتخاب عکس اصلی'),
            )),
          ]),
          if (photos.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 76,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: photos.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, index) => GestureDetector(
                  onTap: () => setState(() => _manualPhoto = photos[index]),
                  child: Container(
                    width: 76,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: photos[index] == ( _manualPhoto ?? photos.first) ? _posterBrand : Colors.transparent, width: 3),
                      image: DecorationImage(image: FileImage(File(photos[index])), fit: BoxFit.cover),
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 14),
          const Text('عنوان پوستر', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          TextField(
            controller: _headline,
            decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'مثلاً باکس طلایی پونک'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          const Text('قالب طراحی', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('تیفانی و طلایی')),
              ButtonSegment(value: 1, label: Text('ذغالی')),
              ButtonSegment(value: 2, label: Text('روشن')),
            ],
            selected: {_style},
            onSelectionChanged: (value) => setState(() => _style = value.first),
          ),
          const SizedBox(height: 16),
          const Text('پیش‌نمایش پوستر', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Center(
            child: RepaintBoundary(
              key: _posterKey,
              child: SizedBox(
                width: 320,
                height: 528,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: styleBackground),
                  child: Column(
                    children: [
                      Expanded(
                        flex: 7,
                        child: Stack(fit: StackFit.expand, children: [
                          if (photos.isNotEmpty)
                            Image.file(File(photos.first), fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFFB8C6C1), child: Icon(Icons.apartment, size: 72)))
                          else
                            const ColoredBox(color: Color(0xFFB8C6C1), child: Icon(Icons.add_a_photo_outlined, size: 72)),
                          Positioned(
                            top: 14, right: 14,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                              decoration: BoxDecoration(color: styleBackground.withOpacity(.92), borderRadius: BorderRadius.circular(4)),
                              child: Text('TAJ MAHAL  |  پونک', style: TextStyle(color: foreground, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1)),
                            ),
                          ),
                          Positioned(
                            left: 0, right: 0, bottom: 0, height: 100,
                            child: DecoratedBox(decoration: BoxDecoration(
                              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                                colors: [Colors.transparent, styleBackground.withOpacity(.95)]),
                            )),
                          ),
                          Positioned(
                            right: 18, left: 18, bottom: 16,
                            child: Text(_headline.text.trim().isEmpty ? 'فروش ویژه' : _headline.text.trim(),
                              textAlign: TextAlign.right,
                              style: TextStyle(color: foreground, fontSize: 25, fontWeight: FontWeight.w900, shadows: const [Shadow(color: Colors.black45, blurRadius: 8)])),
                          ),
                        ]),
                      ),
                      Expanded(
                        flex: 5,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(location, maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: accent, fontSize: 15, fontWeight: FontWeight.bold)),
                              const SizedBox(height: 10),
                              Row(children: [
                                _detail('متراژ', '$area متر', foreground, accent),
                                _detail('خواب', bedrooms, foreground, accent),
                                _detail('طبقه', floor, foreground, accent),
                              ]),
                              const SizedBox(height: 10),
                              Wrap(spacing: 6, runSpacing: 6, children: [
                                if (parking.isNotEmpty) _tag('پارکینگ $parking', foreground, accent),
                                if (elevator.isNotEmpty) _tag('آسانسور $elevator', foreground, accent),
                                if (storage.isNotEmpty) _tag('انباری $storage', foreground, accent),
                              ]),
                              const Spacer(),
                              Text('قیمت: $price', maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: foreground, fontSize: 15, fontWeight: FontWeight.w800)),
                              const SizedBox(height: 7),
                              Divider(color: accent.withOpacity(.65), height: 1),
                              const SizedBox(height: 7),
                              Text('اسماعیلی | مشاور تخصصی خرید و فروش منطقه ۲ و ۵',
                                maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: foreground, fontSize: 10, fontWeight: FontWeight.w600)),
                              Text('املاک تاج محل | شعبه پونک، میرزابابایی',
                                style: TextStyle(color: accent, fontSize: 10, fontWeight: FontWeight.bold)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _sharing ? null : _sharePoster,
            icon: _sharing
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.ios_share),
            label: Text(_sharing ? 'در حال آماده‌سازی...' : 'ساخت و اشتراک‌گذاری پوستر'),
            style: FilledButton.styleFrom(backgroundColor: _posterBrand, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14)),
          ),
          const SizedBox(height: 8),
          const Text('عکس اصلی بدون ویرایش هوش مصنوعی استفاده می‌شود. پس از زدن دکمه، از فهرست اشتراک‌گذاری واتساپ را انتخاب کن. نسخه پوستر در حافظه داخلی برنامه نیز نگهداری می‌شود.',
            textAlign: TextAlign.center, style: TextStyle(fontSize: 11, color: Colors.grey)),
        ],
      ),
    );
  }

  Widget _detail(String label, String value, Color foreground, Color accent) {
    return Expanded(child: Column(children: [
      Text(label, style: TextStyle(color: accent, fontSize: 11)),
      const SizedBox(height: 3),
      Text(value, maxLines: 1, overflow: TextOverflow.ellipsis,
        style: TextStyle(color: foreground, fontSize: 16, fontWeight: FontWeight.w900)),
    ]));
  }

  Widget _tag(String value, Color foreground, Color accent) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(border: Border.all(color: accent.withOpacity(.65)), borderRadius: BorderRadius.circular(4)),
      child: Text(value, style: TextStyle(color: foreground, fontSize: 10)),
    );
  }
}
