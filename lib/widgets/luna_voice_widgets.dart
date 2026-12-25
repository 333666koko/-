import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:luna/perlica/pocket_voice_clip.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/services/luna_chat_storage.dart';
import 'package:luna/widgets/luna_cute_controls.dart';

/// Authorizes a specific recording for transcription, not its chat delivery.
/// The caller receives the configuration only to disclose the destination;
/// approval must not send or persist the recording.
typedef VoiceRecognitionApproval = Future<bool> Function(
  VoiceConfig config,
  Uint8List recording,
);

class VoiceHold extends StatefulWidget {
  const VoiceHold({
    super.key,
    required this.submit,
    required this.ink,
    this.beforeRecognition,
  });
  final VoiceSubmit? submit;
  final Color ink;
  final VoiceRecognitionApproval? beforeRecognition;
  @override
  State<VoiceHold> createState() => _VoiceHoldState();
}

class _VoiceHoldState extends State<VoiceHold> with WidgetsBindingObserver {
  late final StreamSubscription<MethodCall> subscription;
  final levels = List.filled(14, 0.0, growable: true);
  int? pointer;
  Offset origin = Offset.zero;
  bool recording = false, busy = false, cancel = false, preview = false;
  Uint8List? pending;
  String? transcript;
  VoiceConfig? transcriptConfig;
  int _recognitionGeneration = 0;

  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _clearTranscript() {
    transcript = null;
    transcriptConfig = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    subscription = LunaVoice.events.stream.listen((event) {
      if (!recording) return;
      switch (event.method) {
        case 'level':
          setState(() {
            levels.removeAt(0);
            levels.add(event.arguments as double);
          });
        case 'cancel':
        case 'recordError':
          setState(() {
            recording = false;
            pointer = null;
          });
          if (mounted && event.method == 'recordError') {
            showLunaToast(context, '录音中断', isError: true);
          }
        case 'limit':
          setState(() {
            recording = false;
            pointer = null;
            pending = cancel ? null : event.arguments as Uint8List?;
            _clearTranscript();
          });
      }
    });
  }

  @override
  void didUpdateWidget(VoiceHold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.beforeRecognition != oldWidget.beforeRecognition) {
      _recognitionGeneration++;
      _clearTranscript();
    }
    if (widget.submit == null && oldWidget.submit != null) {
      _recognitionGeneration++;
      pointer = null;
      if (recording) {
        recording = false;
        LunaVoice.finish();
      }
      if (LunaVoice.playing.value?.id == 'draft') LunaVoice.stop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && widget.beforeRecognition != null) {
      _recognitionGeneration++;
      _clearTranscript();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    subscription.cancel();
    pointer = null;
    if (recording) LunaVoice.finish();
    if (LunaVoice.playing.value?.id == 'draft') LunaVoice.stop();
    super.dispose();
  }

  Future<void> down(PointerDownEvent event) async {
    if (pointer != null || busy || widget.submit == null) return;
    if (LunaVoice.activeCall != null) {
      showLunaToast(context, '通话中无法录音');
      return;
    }
    pointer = event.pointer;
    origin = event.position;
    cancel = preview = false;
    busy = true;
    try {
      if (!await LunaVoice.permission()) throw '请允许使用麦克风';
      if (!mounted || pointer == null) return;
      await LunaVoice.command('record');
      if (!mounted || pointer == null) {
        await LunaVoice.finish();
        return;
      }
      HapticFeedback.lightImpact();
      setState(() {
        recording = true;
        levels.fillRange(0, levels.length, 0);
      });
    } catch (e) {
      pointer = null;
      if (mounted) {
        showLunaToast(context, e is String ? e : '无法开始录音', isError: true);
      }
    } finally {
      busy = false;
    }
  }

  void move(PointerMoveEvent event) {
    if (event.pointer != pointer) return;
    final delta = event.position - origin;
    final discard = delta.dy < -50, listen = !discard && delta.dx < -54;
    if (cancel != discard || preview != listen) {
      HapticFeedback.selectionClick();
      setState(() {
        cancel = discard;
        preview = listen;
      });
    }
  }

  Future<void> up(PointerEvent event) async {
    if (event.pointer != pointer) return;
    pointer = null;
    if (!recording) return;
    setState(() {
      recording = false;
      busy = true;
    });
    try {
      final audio = await LunaVoice.finish();
      if (!mounted || cancel || event is PointerCancelEvent) return;
      if (audio == null) {
        showLunaToast(context, '说话时间太短');
        return;
      }
      pending = audio;
      _clearTranscript();
      if (!preview) await _sendRecording(audio);
    } catch (_) {
      if (mounted) showLunaToast(context, '录音失败', isError: true);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> send() async {
    final audio = pending;
    if (busy || audio == null || widget.submit == null) return;
    await _sendRecording(audio);
  }

  Future<void> _sendRecording(Uint8List audio) async {
    final approve = widget.beforeRecognition;
    final generation = _recognitionGeneration;
    if (!mounted || widget.submit == null || (approve != null && !_foreground)) {
      return;
    }
    setState(() => busy = true);
    bool configChanged = false;
    void invalidateConfig() => configChanged = true;
    if (approve != null) LunaVoice.config.addListener(invalidateConfig);
    bool current(VoiceConfig config) => mounted && widget.submit != null &&
        identical(pending, audio) && (approve == null ||
            (_foreground && generation == _recognitionGeneration && !configChanged &&
             identical(config, LunaVoice.config.value)));
    try {
      if (LunaVoice.playing.value?.id == 'draft') await LunaVoice.stop();
      final config = LunaVoice.config.value;
      if (config == null) throw '请先在模型中配置语音模型';
      if (!current(config)) return;
      if (!identical(transcriptConfig, config)) _clearTranscript();
      if (transcript == null) {
        if (approve != null && !await approve(config, audio)) return;
        if (!current(config)) return;
        final recognized = await config.recognize(audio);
        if (!current(config)) return;
        transcript = recognized;
        transcriptConfig = config;
      }
      final delivery = widget.submit!;
      if (!await delivery(transcript!, audio)) throw '语音未发送';
      if (!mounted || !identical(pending, audio)) return;
      pending = null;
      _clearTranscript();
    } catch (e) {
      if (mounted && (approve == null || (_foreground && generation == _recognitionGeneration))) {
        showLunaToast(context, e is String ? e : '语音未发送，请重试', isError: true);
      }
    } finally {
      if (approve != null) LunaVoice.config.removeListener(invalidateConfig);
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ink = widget.ink;
    if (busy && !recording) {
      return Center(
        child: SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2, color: ink),
        ),
      );
    }
    if (pending != null) {
      return FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: '丢弃',
              onPressed: () {
                if (LunaVoice.playing.value?.id == 'draft') LunaVoice.stop();
                setState(() {
                  pending = null;
                  _clearTranscript();
                });
              },
              icon: LunaGlyph.close(color: ink),
            ),
            _PlayButton(id: 'draft', ink: ink, load: () async => pending!),
            TextButton(
              onPressed: send,
              child: Text('发送', style: TextStyle(color: ink)),
            ),
          ],
        ),
      );
    }
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: down,
      onPointerMove: move,
      onPointerUp: up,
      onPointerCancel: up,
      child: AnimatedScale(
        scale: recording ? .95 : 1,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 140),
        child: Center(
          child: AnimatedSwitcher(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 130),
            child: recording && !cancel && !preview
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _Wave(levels, ink, 1),
                      FittedBox(
                        child: Text(
                          '上滑取消 · 左滑试听',
                          style: TextStyle(fontSize: 12, color: ink),
                        ),
                      ),
                    ],
                  )
                : Text(
                    recording ? (cancel ? '松开取消' : '松开试听') : '按住说话',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: recording && cancel
                          ? Theme.of(context).colorScheme.error
                          : ink,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({
    required this.id,
    required this.ink,
    required this.load,
    this.wave,
  });
  final String id;
  final Color ink;
  final Future<Uint8List> Function() load;
  final VoiceWave? wave;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: LunaVoice.playing,
    builder: (context, item, _) {
      final active = item?.id == id;
      return Semantics(
        button: true,
        label: active ? '停止播放' : '播放语音',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () async {
            try {
              if (active) {
                await LunaVoice.stop();
              } else {
                await LunaVoice.playClip(id, () async {
                  final bytes = await load();
                  if (!context.mounted) throw '播放已取消';
                  return bytes;
                });
              }
            } catch (e) {
              if (context.mounted) {
                showLunaToast(
                  context,
                  e is String ? e : '无法播放语音',
                  isError: true,
                );
              }
            }
          },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              LunaGlyph.fromGlyph(
                active ? LunaGlyphs.stop : LunaGlyphs.play,
                filled: true,
                color: ink,
                size: 25,
              ),
              if (wave case final w?) ...[
                Flexible(
                  child: _Wave(w.peaks, ink, active ? item!.progress : 0),
                ),
                const SizedBox(width: 6),
                Text(
                  '${w.seconds}″',
                  style: TextStyle(color: ink, fontSize: 14),
                ),
              ] else
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    active ? '停止' : '试听',
                    style: TextStyle(color: ink),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );
}

class _Wave extends StatelessWidget {
  const _Wave(this.peaks, this.color, this.progress);
  final List<double> peaks;
  final Color color;
  final double progress;
  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    child: SizedBox(
      height: 22,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (int i = 0; i < peaks.length; i++)
            Container(
              width: 2.6,
              height: math.max(3, 20 * peaks[i]),
              margin: const EdgeInsets.symmetric(horizontal: 1),
              decoration: BoxDecoration(
                color: color.withValues(
                  alpha: i < peaks.length * progress ? 1 : .48,
                ),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    ),
  );
}

class VoiceBubble extends StatefulWidget {
  const VoiceBubble({
    super.key,
    required String path,
    required this.text,
    required this.style,
  }) : path = path,
       messageId = null,
       wav = null;

  /// Pocket audio uses its own identifier and the native byte player. It must
  /// never be turned into an ordinary history path or a temporary WAV file.
  const VoiceBubble.memory({
    super.key,
    required String messageId,
    required Uint8List wav,
    required this.text,
    required this.style,
  }) : path = null,
       messageId = messageId,
       wav = wav;

  static const memoryPlaybackPrefix = 'pocket-voice:';
  final String? path, messageId;
  final Uint8List? wav;
  final String text;
  final TextStyle style;
  String get _playId => path ?? '$memoryPlaybackPrefix$messageId';
  @override
  State<VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<VoiceBubble> {
  bool expanded = false;
  Future<Uint8List>? _memory;
  late Future<VoiceWave> wave;

  Future<Uint8List> _readSource() async {
    if (widget.wav case final wav?) {
      return PocketVoiceClip.fromWav(wav).wav;
    }
    return (await LunaChatStorage.voiceFile(widget.path!)).readAsBytes();
  }

  Future<Uint8List> load() => _memory ?? _readSource();

  void _prepare() {
    final bytes = _readSource();
    // Keep the same validated snapshot for the waveform and playback. The
    // ordinary path retains its existing lazy disk read at play time.
    _memory = widget.wav == null ? null : bytes;
    wave = bytes.then(VoiceWave.parse);
  }

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  @override
  void didUpdateWidget(covariant VoiceBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.messageId != widget.messageId ||
        !identical(oldWidget.wav, widget.wav)) {
      _stopMemory(oldWidget);
      expanded = false;
      _prepare();
    }
  }

  void _stopMemory(VoiceBubble source) {
    if (source.wav == null || LunaVoice.playing.value?.id != source._playId) {
      return;
    }
    // Avoid notifying other mounted play buttons during a build/disposal.
    final id = source._playId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (LunaVoice.playing.value?.id == id) {
        unawaited(LunaVoice.stop().catchError((Object _) {}));
      }
    });
  }

  @override
  void dispose() {
    _stopMemory(widget);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ink = widget.style.color!;
    return FutureBuilder(
      future: wave,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Text('语音不可用 · ${widget.text}', style: widget.style);
        }
        return AnimatedSize(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 190),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (snapshot.connectionState == ConnectionState.done &&
                      snapshot.hasData)
                    Flexible(
                      child: KeyedSubtree(
                        key: ObjectKey(wave),
                        child: _PlayButton(
                          id: widget._playId,
                          ink: ink,
                          load: load,
                          wave: snapshot.data!,
                        ),
                      ),
                    )
                  else
                    const SizedBox(width: 100),
                  Semantics(
                    label: expanded ? '收起文字' : '转文字',
                    button: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => expanded = !expanded),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 0, 6),
                        child: LunaGlyph.fromGlyph(
                          expanded
                              ? LunaGlyphs.expandOpen
                              : LunaGlyphs.captions,
                          size: 18,
                          color: ink,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (expanded)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(widget.text, style: widget.style),
                ),
            ],
          ),
        );
      },
    );
  }
}
