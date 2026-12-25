import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:luna/src/rust/api/voice.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/screens/model_config_controls.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/voice_settings_network_scope.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_surface.dart';

class VoiceModelScreen extends StatefulWidget {
  const VoiceModelScreen({
    super.key,
    required this.cardId,
    this.confirmNetworkActions = false,
    this.isNetworkOwnerCurrent,
    this.networkOwnerChanges,
  });

  static const confirmNetworkKey = Key('luna_voice_confirm_network');
  static const cancelNetworkKey = Key('luna_voice_cancel_network');

  final String cardId;
  final bool confirmNetworkActions;
  final bool Function()? isNetworkOwnerCurrent;
  final Listenable? networkOwnerChanges;

  @override
  State<VoiceModelScreen> createState() => _VoiceModelScreenState();
}

class _VoiceModelScreenState extends State<VoiceModelScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static int _previewSequence = 0;

  final scroll = ScrollController();
  final saved = LunaVoice.config.value;
  late final tone = saved?.style(widget.cardId);
  late VoiceProvider provider = saved?.provider ?? VoiceProvider.compatible;
  late String realtime = saved?.live == true ? saved!.realtime : '';
  late final fields = [
    for (final text in [
      saved?.base,
      saved?.key,
      provider == VoiceProvider.deepSeek ? '' : saved?.tts ?? provider.tts,
      provider == VoiceProvider.deepSeek ? '' : saved?.stt ?? provider.stt,
      tone?.voice ?? provider.voice,
    ])
      TextEditingController(text: text),
  ];
  late double speed = tone?.speed ?? 1;
  bool reveal = false;
  Uint8List? previewAudio;
  _VoiceNetworkRequest? _networkRequest;
  bool _foreground = true;
  int _networkEpoch = 0;
  late List<String> _lastRawFields;
  String? keyOrigin;
  String? origin(String base) {
    final uri = Uri.tryParse(base.trim());
    return uri != null &&
            uri.host.isNotEmpty &&
            (uri.scheme == 'http' || uri.scheme == 'https')
        ? uri.origin
        : null;
  }

  @override
  void initState() {
    super.initState();
    keyOrigin = origin(read(0));
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _lastRawFields = _rawFields;
    for (final field in fields) {
      field.addListener(_networkFieldChanged);
    }
    widget.networkOwnerChanges?.addListener(_networkOwnerChanged);
    LunaVoice.config.addListener(_networkConfigurationChanged);
  }

  @override
  void didUpdateWidget(covariant VoiceModelScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.networkOwnerChanges, widget.networkOwnerChanges)) {
      oldWidget.networkOwnerChanges?.removeListener(_networkOwnerChanged);
      widget.networkOwnerChanges?.addListener(_networkOwnerChanged);
    }
    if (oldWidget.cardId != widget.cardId ||
        oldWidget.confirmNetworkActions != widget.confirmNetworkActions) {
      _revokeNetworkRequest();
      previewAudio = null;
    } else {
      _networkOwnerChanged();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // ModalRoute.of registers a dependency for changes to the route's status.
    // The animation checks below also catch a route briefly pushed then popped.
    final page = ModalRoute.of(context);
    final request = _networkRequest;
    if (request != null &&
        (!identical(page, request.page) ||
            (!request.page.isCurrent && request.dialog?.isCurrent != true))) {
      _revokeNetworkRequest(clearSample: true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground && widget.confirmNetworkActions) {
      _revokeNetworkRequest();
      _discardSample();
    }
  }

  List<String> get _rawFields => [for (final field in fields) field.text];

  void _networkFieldChanged() {
    final next = _rawFields;
    if (listEquals(_lastRawFields, next)) return;
    _lastRawFields = next;
    if (!widget.confirmNetworkActions) return;
    _revokeNetworkRequest();
    _discardSample();
  }

  void _networkConfigurationChanged() {
    if (!widget.confirmNetworkActions) return;
    _revokeNetworkRequest();
    _discardSample();
  }

  bool get _hasNetworkOwner {
    try {
      return widget.isNetworkOwnerCurrent?.call() ?? true;
    } catch (_) {
      return false;
    }
  }

  void _networkOwnerChanged() {
    if (widget.confirmNetworkActions && !_hasNetworkOwner) {
      _revokeNetworkRequest();
      _discardSample();
    }
  }

  void _discardSample() {
    if (mounted && previewAudio != null) setState(() => previewAudio = null);
  }

  void _networkStyleChanged() {
    if (!widget.confirmNetworkActions) return;
    _revokeNetworkRequest();
    previewAudio = null;
  }

  // Revocation is synchronous; close only this popup outside Navigator's lock.
  // A provider request already sent cannot be canceled here, but its result is
  // discarded and any playback already initiated by this request is stopped.
  void _revokeNetworkRequest({bool clearSample = false}) {
    _networkEpoch++;
    if (clearSample) previewAudio = null;
    final request = _networkRequest;
    if (request == null) return;
    final dialog = request.dialog;
    if (dialog != null) {
      scheduleMicrotask(() {
        if (dialog.isActive && !dialog.closing) {
          dialog.navigator?.removeRoute(dialog);
        }
      });
    }
    final id = request.playbackId;
    if (id != null && LunaVoice.playing.value?.id == id) {
      scheduleMicrotask(() {
        if (LunaVoice.playing.value?.id == id) {
          unawaited(LunaVoice.stop().catchError((Object _) {}));
        }
      });
    }
  }

  // Each picker can reverse while the previous one is still closing.
  late final motions = {
    for (final i in [2, 3, 4, 5]) i: AnimationController(vsync: this),
  };
  late final repaint = Listenable.merge([scroll, ...motions.values]);
  int? expanded;

  void setExpanded(int? next) {
    if (expanded == next) return;
    final previous = expanded;
    expanded = next;
    for (final index in [previous, next]) {
      if (index == null) continue;
      LunaGlassMotion.settle(
        motions[index]!,
        index == next ? 1 : 0,
        reverse: index != next,
        disableAnimations: MediaQuery.disableAnimationsOf(context),
      );
    }
  }

  void toggle(int? index) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => setExpanded(index == expanded ? null : index));
  }

  String? busy;
  List<String> models = [];
  String read(int i) => fields[i].text.trim();
  List<String> suggestions(int i) {
    if (provider == VoiceProvider.breeze) return i == 2 ? models : const [];
    return models
        .where((id) => VoiceProvider.matches(id, synthesis: i == 2))
        .toList();
  }

  void addressChanged(String address) {
    previewAudio = null;
    if (read(1).isNotEmpty &&
        keyOrigin != null &&
        origin(address) != keyOrigin) {
      fields[1].clear();
    }
    final next = VoiceProvider.of(address);

    setState(() {
      setExpanded(null);
      models = [];
      if (next == provider) {
        if (!next.realtime(address).contains(realtime)) realtime = '';
        return;
      }
      provider = next;
      final restore = next == saved?.provider;
      fields[2].text = restore && next != VoiceProvider.deepSeek
          ? saved!.tts
          : next.tts;
      fields[3].text = restore && next != VoiceProvider.deepSeek
          ? saved!.stt
          : next.stt;
      fields[4].text = restore ? tone!.voice : next.voice;
      realtime = restore && next.realtime(address).contains(saved!.realtime)
          ? saved!.realtime
          : '';
    });
  }

  bool _ownsNetworkRequest(_VoiceNetworkRequest request) =>
      mounted &&
      _foreground &&
      widget.confirmNetworkActions &&
      identical(_networkRequest, request) &&
      request.epoch == _networkEpoch &&
      request.page.isActive &&
      widget.cardId == request.cardId &&
      _hasNetworkOwner &&
      provider == request.provider &&
      realtime == request.realtime &&
      speed == request.speed &&
      listEquals(_rawFields, request.rawFields) &&
      (request.replacedSample
          ? previewAudio == null
          : identical(previewAudio, request.audioIdentity) &&
              listEquals(previewAudio, request.audio));

  bool _networkRequestIsCurrent(_VoiceNetworkRequest request) =>
      _ownsNetworkRequest(request) && request.page.isCurrent;

  Future<void> _runConfirmedNetworkAction(String action) async {
    final page = ModalRoute.of(context);
    final navigator = page?.navigator;
    if (!_foreground ||
        !_hasNetworkOwner ||
        page == null ||
        navigator == null ||
        !page.isCurrent) {
      return;
    }
    if (action == 'preview' && LunaVoice.activeCall != null) {
      showLunaToast(context, '通话中无法试听');
      return;
    }
    final request = _VoiceNetworkRequest(
      epoch: _networkEpoch,
      page: page,
      cardId: widget.cardId,
      rawFields: _rawFields,
      provider: provider,
      realtime: realtime,
      speed: speed,
      audioIdentity: previewAudio,
    );
    _networkRequest = request;
    FocusScope.of(context).unfocus();
    setState(() {
      busy = action;
      reveal = false;
      setExpanded(null);
    });

    // Watch route loss during the request and during the popup's exit. The
    // popup itself is the only route permitted to cover this settings page.
    final secondary = page.secondaryAnimation;
    final animation = page.animation;
    void secondaryChanged(AnimationStatus status) {
      final dialog = request.dialog;
      if (identical(_networkRequest, request) &&
          (dialog == null || dialog.closing) &&
          status == AnimationStatus.forward) {
        _revokeNetworkRequest(clearSample: true);
      }
    }
    void pageChanged(AnimationStatus status) {
      if (identical(_networkRequest, request) &&
          status == AnimationStatus.reverse) {
        _revokeNetworkRequest(clearSample: true);
      }
    }
    secondary?.addStatusListener(secondaryChanged);
    animation?.addStatusListener(pageChanged);
    try {
      if (!_networkRequestIsCurrent(request)) return;
      String field(int i) => request.rawFields[i].trim();
      if (field(1).isEmpty) {
        throw const _VoiceSettingsInputError('请输入 API 密钥');
      }
      if (action == 'verify' && (request.audio?.isEmpty ?? true)) return;
      if (action == 'fetch' && !request.provider.catalog) return;
      if (action == 'verify' && !request.provider.canHear) return;
      if (action != 'fetch' &&
          (field(4).isEmpty ||
              request.provider != VoiceProvider.deepSeek &&
                  (field(2).isEmpty || action == 'verify' && field(3).isEmpty))) {
        throw const _VoiceSettingsInputError('请填写模型和音色');
      }
      final scope = resolveVoiceSettingsNetworkScope(
        action: action,
        base: field(0),
        provider: request.provider,
        ttsModel: field(2),
        sttModel: field(3),
        voice: field(4),
        audioBytes: action == 'verify' ? request.audio!.length : null,
      );
      if (scope == null) {
        throw const _VoiceSettingsInputError(
          '无法确定安全的语音请求目的地，请检查配置',
        );
      }
      final key = field(1);
      bool exposesKey(String? text) => text != null && text.contains(key);
      if (exposesKey(scope.endpoint) ||
          exposesKey(Uri.decodeFull(scope.endpoint)) ||
          exposesKey(scope.model) ||
          exposesKey(scope.voice)) {
        throw const _VoiceSettingsInputError(
          '请求地址、模型或音色不得包含 API 密钥',
        );
      }
      final config = VoiceConfig(
        scope.executionBase,
        key,
        field(2),
        field(3),
        {request.cardId: (voice: field(4), speed: request.speed)},
        realtime: request.realtime,
      );
      if (scope.provider != request.provider ||
          config.provider != scope.provider ||
          (action == 'preview' &&
              scope.voice != config.provider.voiceId(
                config.style(request.cardId).voice,
                config.tts,
              ))) {
        throw const _VoiceSettingsInputError('语音配置与请求目的地不符');
      }
      if (!await _confirmNetwork(navigator, request, scope, action) ||
          !_networkRequestIsCurrent(request)) {
        return;
      }

      switch (action) {
        case 'fetch':
          final list = await voiceModels(base: config.base, key: config.key);
          if (!_networkRequestIsCurrent(request)) return;
          models = list;
          final count = suggestions(2).length + suggestions(3).length;
          showLunaToast(
            context,
            count == 0 ? '未找到语音模型，可手动填写' : '已获取 $count 个语音模型',
          );
          break;
        case 'preview':
          if (LunaVoice.activeCall != null) return;
          // A confirmed new synthesis replaces the old sample, even if it fails.
          request.replacedSample = true;
          previewAudio = null;
          final audio = await config.speak(
            request.cardId,
            voiceSettingsSampleText,
            original: true,
          );
          if (!_networkRequestIsCurrent(request) || LunaVoice.activeCall != null) {
            return;
          }
          final id = 'voice-settings-preview:${++_previewSequence}';
          request.playbackId = id;
          final played = await LunaVoice.play(
            id,
            request.provider.localRate
                ? VoiceWave.withSpeed(audio, request.speed)
                : audio,
          );
          if (!_networkRequestIsCurrent(request)) return;
          previewAudio = played && request.provider.canHear ? audio : null;
          break;
        case 'verify':
          final transcript = await config.recognize(request.audio!);
          if (!_networkRequestIsCurrent(request)) return;
          previewAudio = null;
          showLunaToast(context, '识别结果：$transcript');
          break;
      }
    } catch (e) {
      if (_networkRequestIsCurrent(request)) {
        showLunaToast(
          context,
          e is _VoiceSettingsInputError
              ? e.message
              : e is PlatformException && e.code == 'PLAY'
              ? '音频已合成，但设备无法播放'
              : '无法完成操作，请检查语音配置',
          isError: true,
        );
      }
    } finally {
      secondary?.removeStatusListener(secondaryChanged);
      animation?.removeStatusListener(pageChanged);
      if (identical(_networkRequest, request)) _networkRequest = null;
      if (mounted) setState(() => busy = null);
    }
  }

  Future<bool> _confirmNetwork(
    NavigatorState navigator,
    _VoiceNetworkRequest request,
    VoiceSettingsNetworkScope scope,
    String action,
  ) async {
    final resolved = LunaThemeScope.of(context);
    final backdrop = LunaBackdropStyle.solidColorOf(context);
    final adaptive =
        LunaBackdropStyle.glassToneOf(context) != LunaGlassTone.darkOverLight;
    final protocol = Uri.parse(scope.endpoint).scheme.toUpperCase();
    bool accepted = false;
    final dialog = _VoiceNetworkDialog(
      context: context,
      covered: () {
        if (identical(_networkRequest, request)) {
          _revokeNetworkRequest(clearSample: true);
        }
      },
      builder: (dialogContext) => LunaThemeScope(
        resolved: resolved,
        child: prism.Theme(
          data: resolved.prismTheme,
          child: LunaBackdropStyle(
            solidColor: backdrop,
            adaptiveGlass: adaptive,
            child: Builder(builder: (chrome) {
              final ink = LunaBackdropStyle.glassForegroundOf(chrome);
              final details = [
                scope.purpose,
                '目的地：${scope.endpoint}',
                '协议：$protocol · ${scope.method}',
                if (action != 'fetch')
                  '模型：${scope.model ?? '由服务商指定（请求不含模型字段）'}',
                if (scope.voice case final voice?) '音色：$voice',
                if (action == 'fetch') '范围：请求模型列表，不发送文本或音频。',
                if (action == 'preview') '固定样例：$voiceSettingsSampleText',
                if (action == 'preview')
                  '语速：${request.speed.toStringAsFixed(2)}×',
                if (scope.audioBytes case final size?) '音频大小：$size 字节',
                '使用当前 API 密钥进行身份验证，不显示密钥。',
                '服务商可能留存请求或计费。不会发送对话或录音。',
                '本次确认仅授权这一次操作。',
              ];
              return Dialog(
                backgroundColor: Colors.transparent,
                elevation: 0,
                constraints: const BoxConstraints(maxWidth: 344),
                insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                child: LunaSurface(
                  level: prism.SurfaceLevel.floatingOf(
                    prism.Theme.of(chrome).colorScheme,
                  ),
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '确认语音网络操作',
                        style: TextStyle(
                          color: ink,
                          fontSize: 17.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Flexible(child: SingleChildScrollView(child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final detail in details)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Text(detail, style: TextStyle(color: ink)),
                            ),
                        ],
                      ))),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        children: [
                          TextButton(
                            key: VoiceModelScreen.cancelNetworkKey,
                            onPressed: () {
                              if (request.dialog?.isCurrent == true &&
                                  request.dialog?.closing == false) {
                                navigator.pop(false);
                              }
                            },
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            key: VoiceModelScreen.confirmNetworkKey,
                            onPressed: () {
                              if (request.dialog?.isCurrent == true &&
                                  request.dialog?.closing == false) {
                                accepted = _ownsNetworkRequest(request);
                                navigator.pop(accepted);
                              }
                            },
                            child: const Text('确认发送'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }),
          ),
        ),
      ),
    );
    request.dialog = dialog;
    try {
      final result = await navigator.push(dialog);
      await dialog.completed;
      return accepted && result == true;
    } finally {
      request.dialog = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.networkOwnerChanges?.removeListener(_networkOwnerChanged);
    LunaVoice.config.removeListener(_networkConfigurationChanged);
    _revokeNetworkRequest();
    if (!widget.confirmNetworkActions && LunaVoice.playing.value?.id == 'preview') {
      LunaVoice.stop();
    }
    for (final c in fields) {
      c.removeListener(_networkFieldChanged);
      c.dispose();
    }
    for (final motion in motions.values) {
      motion.dispose();
    }
    scroll.dispose();
    super.dispose();
  }

  Future<void> run(String action) async {
    if (busy != null) return;
    if (widget.confirmNetworkActions && action != 'save') {
      await _runConfirmedNetworkAction(action);
      return;
    }
    if (action == 'preview' && LunaVoice.activeCall != null) {
      showLunaToast(context, '通话中无法试听');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      busy = action;
      setExpanded(null);
    });
    try {
      final clear = read(0).isEmpty && read(1).isEmpty && action == 'save';
      if (!clear) {
        final check = LunaRustBridge.validateEndpoint(
          protocol: ApiProtocol.openAiCompatible,
          rawBaseUrl: read(0),
        );
        if (!check.isValid) throw check.errorMessage;
        if (!check.isLoopback &&
            !check.normalizedBaseUrl.startsWith('https://')) {
          throw '语音服务需要 HTTPS';
        }
        if (read(1).isEmpty) throw '请输入 API 密钥';
        // Both tools share one origin, even if the user pasted the full TTS URL.
        if (provider == VoiceProvider.deepSeek) {
          fields[0].text = Uri.parse(check.normalizedBaseUrl).origin;
        }
      }
      if (action == 'fetch') {
        final list = await voiceModels(base: read(0), key: read(1));
        if (!mounted) return;
        models = list;
        final count = suggestions(2).length + suggestions(3).length;
        showLunaToast(
          context,
          count == 0 ? '未找到语音模型，可手动填写' : '已获取 $count 个语音模型',
        );
        return;
      }
      if (!clear &&
          (read(4).isEmpty ||
              provider != VoiceProvider.deepSeek &&
                  (read(2).isEmpty ||
                      action != 'preview' &&
                          provider.canHear &&
                          read(3).isEmpty))) {
        throw '请填写模型和音色';
      }
      final config = VoiceConfig(read(0), read(1), read(2), read(3), {
        if (provider == saved?.provider) ...?saved?.styles,
        widget.cardId: (voice: read(4), speed: speed),
      }, realtime: realtime);
      if (action == 'preview') {
        previewAudio = null;
        final audio = await config.speak(
          widget.cardId,
          voiceSettingsSampleText,
          original: true,
        );
        if (mounted &&
            await LunaVoice.play(
              'preview',
              provider.localRate ? VoiceWave.withSpeed(audio, speed) : audio,
            ) &&
            provider.canHear) {
          previewAudio = audio;
        }
      } else if (action == 'verify') {
        final transcript = await config.recognize(previewAudio!);
        previewAudio = null;
        if (mounted) showLunaToast(context, '识别结果：$transcript');
      } else {
        await LunaVoice.save(clear ? null : config);
        if (mounted) {
          showLunaToast(context, clear ? '已清除语音配置' : '已保存');
          Navigator.of(context).pop();
        }
      }
    } catch (e) {
      if (mounted) {
        showLunaToast(
          context,
          e is String
              ? e
              : e is PlatformException && e.code == 'PLAY'
              ? '音频已合成，但设备无法播放'
              : '无法完成操作，请检查语音配置',
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  Widget arrow(int index) => RotationTransition(
    turns: motions[index]!.drive(Tween<double>(begin: 0, end: .5)),
    child: LunaGlyph.expand(
      color: LunaBackdropStyle.glassForegroundOf(context),
      size: 18,
    ),
  );
  Widget picker(
    int index,
    String current,
    Map<String, String> choices,
    Widget row,
    ValueChanged<String> select,
  ) {
    final open = expanded == index;
    return Column(
      children: [
        Semantics(expanded: open, child: row),
        LunaModelOptions(
          motion: motions[index]!,
          expanded: open,
          models: choices.keys.toList(),
          labels: choices,
          primaryModel: current,
          accent: LunaThemeScope.of(context).accentColor,
          onSelect: (id) {
            if (widget.confirmNetworkActions && busy != null) return;
            setState(() {
              select(id);
              setExpanded(null);
            });
          },
        ),
      ],
    );
  }

  Widget field(int i, String label, Color ink) {
    final options = i == 4
        ? provider.voices
        : <String, String>{
            if (i == 2 || i == 3)
              for (final id in suggestions(i)) id: id,
          };
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 83,
            child: Text(
              label,
              style: TextStyle(
                color: ink,
                fontSize: 15,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: TextField(
              controller: fields[i],
              onTap: () {
                if (expanded != null) setState(() => setExpanded(null));
              },
              onChanged: i == 0
                  ? addressChanged
                  : i == 1
                  ? (value) {
                      keyOrigin = origin(read(0));
                      if (previewAudio != null || models.isNotEmpty) {
                        setState(() {
                          previewAudio = null;
                          models = [];
                        });
                      }
                    }
                  : null,
              enabled: busy == null,
              obscureText: i == 1 && !reveal,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: i == 0 ? TextInputType.url : TextInputType.text,
              textAlign: TextAlign.end,
              style: TextStyle(color: ink, fontSize: 15),
              decoration: const InputDecoration(border: InputBorder.none),
            ),
          ),
          if (i == 1)
            IconButton(
              tooltip: reveal ? '隐藏密钥' : '显示密钥',
              icon: LunaGlyph.eye(obscured: !reveal, color: ink),
              onPressed: widget.confirmNetworkActions && busy != null
                  ? null
                  : () => setState(() => reveal = !reveal),
            ),
          if (options.isNotEmpty)
            IconButton(
              tooltip: i == 4 ? '选择音色' : '选择模型',
              icon: arrow(i),
              onPressed: busy == null ? () => toggle(i) : null,
            ),
        ],
      ),
    );
    return options.isEmpty
        ? row
        : picker(i, read(i), options, row, (id) => fields[i].text = id);
  }

  Widget choice(
    int index,
    String title,
    String current,
    Map<String, String> options,
    ValueChanged<String> change,
  ) => picker(
    index,
    current,
    options,
    LunaSettingsRow(
      leading: const SizedBox.shrink(),
      title: title,
      showChevron: false,
      trailing: Flexible(
        flex: 2,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Flexible(
              child: Text(
                options[current] ?? current,
                textAlign: TextAlign.end,
                style: TextStyle(
                  color: LunaBackdropStyle.glassForegroundOf(context),
                  fontSize: 15,
                ),
              ),
            ),
            const SizedBox(width: 12),
            arrow(index),
          ],
        ),
      ),
      onTap: busy == null ? () => toggle(index) : null,
    ),
    change,
  );
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: expanded == null,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop && expanded != null) toggle(null);
    },
    child: LunaSettingsPage(
      onBackgroundTap: () {
        if (expanded != null) toggle(null);
      },
      adaptiveGlass: true,
      screenKey: const Key('luna_voice_model_screen'),
      controller: scroll,
      repaint: repaint,
      isFastTransition: () =>
          motions.values.any((motion) => motion.isAnimating),
      header: LunaGlassPageHeader(
        title: '语音模型',
        backButtonKey: const Key('luna_voice_back'),
        backRimAngleRad: -.28,
        onBack: () => Navigator.of(context).maybePop(),
        trailing: lunaSettingsSaveButton(
          key: const Key('luna_voice_save'),
          semanticsLabel: '保存语音配置',
          onTap: () => run('save'),
        ),
      ),
      buildChildren: (context) {
        final ink = LunaBackdropStyle.glassForegroundOf(context);
        final verifySpeech = previewAudio != null;
        return [
          LunaSurface(
            rimAngleRad: -.36,
            child: Column(
              children: [
                field(0, 'API 地址', ink),
                const LunaGlassCardDivider(),
                field(1, 'API 密钥', ink),
              ],
            ),
          ),
          if (provider != VoiceProvider.deepSeek) ...[
            const SizedBox(height: 14),
            LunaSurface(
              rimAngleRad: .32,
              child: Column(
                children: [
                  field(2, '合成模型', ink),
                  if (provider.canHear) ...[
                    const LunaGlassCardDivider(),
                    field(3, '识别模型', ink),
                  ],
                  if (provider.realtime(read(0)).isNotEmpty) ...[
                    const LunaGlassCardDivider(),
                    choice(5, '通话模型', realtime, {
                      '': '沿用文本模型',
                      for (final m in provider.realtime(read(0))) m: m,
                    }, (v) {
                      if (v != realtime) _networkStyleChanged();
                      realtime = v;
                    }),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          LunaSurface(
            child: Column(
              children: [
                if (provider == VoiceProvider.deepSeek)
                  choice(
                    4,
                    '角色音色',
                    read(4),
                    provider.voices,
                    (v) => fields[4].text = v,
                  )
                else
                  field(
                    4,
                    provider == VoiceProvider.breeze ? '音色 ID' : '角色音色',
                    ink,
                  ),
                const LunaGlassCardDivider(),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 5,
                  ),
                  child: Row(
                    children: [
                      Text(
                        '语速',
                        style: TextStyle(
                          color: ink,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            tickMarkShape: SliderTickMarkShape.noTickMark,
                          ),
                          child: Slider(
                            value: speed,
                            min: .5,
                            max: 2,
                            divisions: 30,
                            activeColor: LunaThemeScope.of(context).accentColor,
                            onChanged: busy == null
                                ? (v) => setState(() {
                                    if (v != speed) _networkStyleChanged();
                                    speed = v;
                                  })
                                : null,
                          ),
                        ),
                      ),
                      Text(
                        '${speed.toStringAsFixed(2)}×',
                        style: TextStyle(color: ink),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          LunaModelNetworkActions(
            fetchKey: Key(
              verifySpeech ? 'luna_voice_verify' : 'luna_voice_fetch',
            ),
            testKey: const Key('luna_voice_preview'),
            fetching: busy == 'fetch' || busy == 'verify',
            testing: busy == 'preview',
            preview: true,
            showFetch: provider.catalog || verifySpeech,
            verifySpeech: verifySpeech,
            onFetch: busy == null
                ? () => run(
                    (widget.confirmNetworkActions
                            ? verifySpeech
                            : previewAudio != null)
                        ? 'verify'
                        : 'fetch',
                  )
                : null,
            onTest: busy == null ? () => run('preview') : null,
          ),
        ];
      },
    ),
  );
}

final class _VoiceNetworkRequest {
  _VoiceNetworkRequest({
    required this.epoch,
    required this.page,
    required this.cardId,
    required List<String> rawFields,
    required this.provider,
    required this.realtime,
    required this.speed,
    required this.audioIdentity,
  }) : rawFields = List.unmodifiable(rawFields),
       audio = audioIdentity == null
           ? null
           : Uint8List.fromList(audioIdentity).asUnmodifiableView();

  final int epoch;
  final ModalRoute<dynamic> page;
  final String cardId, realtime;
  final List<String> rawFields;
  final VoiceProvider provider;
  final double speed;
  final Uint8List? audioIdentity, audio;
  _VoiceNetworkDialog? dialog;
  String? playbackId;
  bool replacedSample = false;
}

final class _VoiceNetworkDialog extends DialogRoute<bool> {
  _VoiceNetworkDialog({
    required super.context,
    required super.builder,
    required this.covered,
  });

  final VoidCallback covered;
  bool closing = false;

  @override
  bool didPop(bool? result) {
    final popped = super.didPop(result);
    if (popped) closing = true;
    return popped;
  }

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute != null) covered();
  }
}

final class _VoiceSettingsInputError {
  const _VoiceSettingsInputError(this.message);
  final String message;
}
