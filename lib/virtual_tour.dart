import 'dart:io';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

bool isTourVideoPath(String path) =>
    RegExp(r'\.(mp4|mov|m4v|3gp|mkv|webm)$', caseSensitive: false).hasMatch(path);

List<Map<String, dynamic>> buildTourScenesInSelectionOrder(
  Iterable<String> selectedPaths,
  Map<String, String> titles,
) {
  final result = <Map<String, dynamic>>[];
  for (final path in selectedPaths) {
    if (!isTourVideoPath(path) || result.length >= 4) continue;
    final title = (titles[path] ?? '').trim();
    result.add(<String, dynamic>{
      'path': path,
      'title': title.isEmpty ? 'فضای ${result.length + 1}' : title,
    });
  }
  return result;
}

List<Map<String, dynamic>> normalizeTourScenes(dynamic raw) {
  if (raw is! List) return <Map<String, dynamic>>[];
  final result = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final path = (item['path'] ?? '').toString().trim();
    if (path.isEmpty || !isTourVideoPath(path)) continue;
    final title = (item['title'] ?? '').toString().trim();
    result.add(<String, dynamic>{
      'path': path,
      'title': title.isEmpty ? 'فضای ${result.length + 1}' : title,
    });
    if (result.length == 4) break;
  }
  return result;
}

class VirtualTourSetupPage extends StatefulWidget {
  final List<String> videos;
  final List<Map<String, dynamic>> initialScenes;
  const VirtualTourSetupPage({super.key, required this.videos, this.initialScenes = const <Map<String, dynamic>>[]});
  @override
  State<VirtualTourSetupPage> createState() => _VirtualTourSetupPageState();
}

class _VirtualTourSetupPageState extends State<VirtualTourSetupPage> {
  final Set<String> selected = <String>{};
  final Map<String, String> titles = <String, String>{};
  static const roomNames = <String>[
    'پذیرایی','آشپزخانه','اتاق خواب ۱','اتاق خواب ۲','سرویس و حمام','راهرو',
    'تراس و بالکن','ورودی ساختمان','جهت اول','جهت دوم','جهت سوم','جهت چهارم',
  ];

  @override
  void initState() {
    super.initState();
    for (final scene in normalizeTourScenes(widget.initialScenes)) {
      final path = scene['path'] as String;
      if (widget.videos.contains(path) && selected.length < 4) {
        selected.add(path);
        titles[path] = scene['title'] as String;
      }
    }
  }

  void _toggle(String path, bool checked) {
    setState(() {
      if (checked) {
        if (selected.length >= 4) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('حداکثر ۴ ویدئو برای تور مجازی انتخاب می‌شود.')));
          return;
        }
        selected.add(path);
        titles.putIfAbsent(path, () => 'فضای ${selected.length}');
      } else {
        selected.remove(path);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final videos = widget.videos.where(isTourVideoPath).toSet().toList();
    return Scaffold(
      appBar: AppBar(title: const Text('تنظیم تور مجازی')),
      body: videos.isEmpty
          ? const Center(child: Text('ابتدا ویدئوی ملک را در پرونده انتخاب کن.'))
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text('حداکثر ۴ ویدئوی کوتاه انتخاب کن و نام هر فضا را مشخص کن. ترتیب انتخاب، ترتیب نمایش تور خواهد بود.', style: Theme.of(context).textTheme.bodyMedium),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Align(alignment: Alignment.centerRight, child: Text('${selected.length} از ۴ ویدئو انتخاب شده')),
              ),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: videos.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final path = videos[index];
                    final checked = selected.contains(path);
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(children: [
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            value: checked,
                            title: Text('ویدئوی ${index + 1}'),
                            subtitle: Text(path.split(Platform.pathSeparator).last, maxLines: 1, overflow: TextOverflow.ellipsis),
                            secondary: const Icon(Icons.videocam_outlined),
                            onChanged: (value) => _toggle(path, value ?? false),
                          ),
                          if (checked)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: DropdownButtonFormField<String>(
                                value: roomNames.contains(titles[path]) ? titles[path] : null,
                                decoration: const InputDecoration(labelText: 'نام فضا', border: OutlineInputBorder(), isDense: true),
                                items: roomNames.map((name) => DropdownMenuItem(value: name, child: Text(name))).toList(),
                                onChanged: (value) { if (value != null) setState(() => titles[path] = value); },
                              ),
                            ),
                        ]),
                      ),
                    );
                  },
                ),
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(children: [
                    Expanded(child: OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('انصراف'))),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: selected.isEmpty ? null : () {
                          final result = buildTourScenesInSelectionOrder(selected, titles);
                          Navigator.pop(context, result);
                        },
                        icon: const Icon(Icons.check),
                        label: const Text('ذخیره تور'),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
    );
  }
}

class VirtualTourViewerPage extends StatefulWidget {
  final List<Map<String, dynamic>> scenes;
  const VirtualTourViewerPage({super.key, required this.scenes});
  @override
  State<VirtualTourViewerPage> createState() => _VirtualTourViewerPageState();
}

class _VirtualTourViewerPageState extends State<VirtualTourViewerPage> {
  VideoPlayerController? _controller;
  int _index = 0;
  bool _loading = true;
  bool _failed = false;
  bool _advancing = false;
  Map<String, dynamic> get _scene => widget.scenes[_index];

  @override
  void initState() { super.initState(); _openScene(0); }

  Future<void> _openScene(int index) async {
    if (index < 0 || index >= widget.scenes.length) return;
    final previous = _controller;
    _controller = null;
    if (previous != null) {
      previous.removeListener(_onVideoChanged);
      await previous.dispose();
    }
    if (!mounted) return;
    setState(() { _index = index; _loading = true; _failed = false; _advancing = false; });
    final path = (widget.scenes[index]['path'] ?? '').toString();
    final controller = VideoPlayerController.file(File(path));
    _controller = controller;
    controller.addListener(_onVideoChanged);
    try {
      await controller.initialize();
      if (!mounted || _controller != controller) return;
      await controller.play();
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (mounted && _controller == controller) setState(() { _loading = false; _failed = true; });
    }
  }

  void _onVideoChanged() {
    final controller = _controller;
    if (!mounted || controller == null || !controller.value.isInitialized) return;
    final value = controller.value;
    if (!_advancing && _index < widget.scenes.length - 1 &&
        value.duration > Duration.zero && value.position >= value.duration && !value.isPlaying) {
      _advancing = true;
      _openScene(_index + 1);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    final controller = _controller;
    if (controller != null) { controller.removeListener(_onVideoChanged); controller.dispose(); }
    super.dispose();
  }

  String _time(Duration value) =>
      '${value.inMinutes.remainder(60).toString().padLeft(2, '0')}:${value.inSeconds.remainder(60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final ready = controller?.value.isInitialized == true;
    final duration = ready ? controller!.value.duration : Duration.zero;
    final position = ready ? controller!.value.position : Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Scaffold(
      appBar: AppBar(title: const Text('تور مجازی ملک')),
      body: widget.scenes.isEmpty
          ? const Center(child: Text('برای این ملک توری ثبت نشده است.'))
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(children: [
                  Expanded(child: Text((_scene['title'] ?? 'فضای ملک').toString(), style: Theme.of(context).textTheme.titleLarge)),
                  Text('${_index + 1} از ${widget.scenes.length}'),
                ]),
              ),
              Expanded(
                child: Center(
                  child: _failed ? const Text('پخش این ویدئو ممکن نشد.')
                      : _loading || !ready ? const CircularProgressIndicator()
                      : AspectRatio(
                          aspectRatio: controller!.value.aspectRatio > 0 ? controller.value.aspectRatio : 16 / 9,
                          child: VideoPlayer(controller),
                        ),
                ),
              ),
              if (ready)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(children: [
                    Text(_time(position)),
                    Expanded(child: Slider(
                      value: currentMs,
                      max: maxMs,
                      onChanged: (value) => controller!.seekTo(Duration(milliseconds: value.round())),
                    )),
                    Text(_time(duration)),
                  ]),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
                child: Row(children: [
                  Expanded(child: OutlinedButton.icon(
                    onPressed: _index > 0 ? () => _openScene(_index - 1) : null,
                    icon: const Icon(Icons.arrow_back), label: const Text('فضای قبل'),
                  )),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    onPressed: ready ? () => controller!.value.isPlaying ? controller.pause() : controller.play() : null,
                    icon: Icon(ready && controller!.value.isPlaying ? Icons.pause : Icons.play_arrow),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: FilledButton.icon(
                    onPressed: _index < widget.scenes.length - 1 ? () => _openScene(_index + 1) : null,
                    icon: const Icon(Icons.arrow_forward), label: const Text('فضای بعد'),
                  )),
                ]),
              ),
            ]),
    );
  }
}
