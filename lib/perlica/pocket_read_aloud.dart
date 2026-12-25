import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/screens/voice_model_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_surface.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_surface.dart';

/// Disclosure of the actual speech endpoint, not the Pocket text provider.
/// Keep the routes aligned with Service::new and synthesis_request in
/// rust/src/api/voice.rs. Endpoint validation does not contact a provider.
final class PocketReadAloudTarget {
  const PocketReadAloudTarget._(this.endpoint, this.model, this.voice);

  final String endpoint, model, voice;

  static PocketReadAloudTarget? fromConfig(VoiceConfig? config) {
    if (config == null || config.key.trim().isEmpty) return null;
    try {
      final raw = Uri.parse(config.base);
      if (raw.authority.contains('@') || raw.hasQuery || raw.hasFragment) return null;
      final check = LunaRustBridge.validateEndpoint(
        protocol: ApiProtocol.openAiCompatible,
        rawBaseUrl: config.base,
      );
      if (!check.isValid) return null;
      final uri = Uri.parse(check.normalizedBaseUrl);
      if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
          (!check.isLoopback && uri.scheme != 'https')) return null;
      final provider = VoiceProvider.of(check.normalizedBaseUrl);
      if (provider != config.provider) return null;
      final tone = config.style(PocketRole.id);
      final voice = provider.voiceId(tone.voice, config.tts);
      final deepSeek = provider == VoiceProvider.deepSeek;
      if (voice.trim().isEmpty || !tone.speed.isFinite ||
          tone.speed < .5 || tone.speed > 2 ||
          (!deepSeek && config.tts.trim().isEmpty)) return null;
      final controls = RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]');
      if (controls.hasMatch(voice) || controls.hasMatch(config.tts)) return null;
      if ((provider == VoiceProvider.eleven || provider == VoiceProvider.breeze) &&
          !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(voice)) return null;

      String compatibleEndpoint() {
        final root = check.modelsEndpoint.replaceFirst(RegExp(r'/models$'), '')
            .replaceFirst(RegExp(r'/audio/(speech|transcriptions)$'), '');
        return '$root/audio/speech';
      }

      final endpoint = switch (provider) {
        VoiceProvider.deepSeek => '${uri.origin}/v1/tools/tts',
        VoiceProvider.ali =>
          '${uri.origin}/api/v1/services/aigc/multimodal-generation/generation',
        VoiceProvider.volcano => '${uri.origin}/api/v3/tts/unidirectional/sse',
        VoiceProvider.miniMax => '${uri.origin}/v1/t2a_v2',
        VoiceProvider.eleven || VoiceProvider.breeze =>
          '${uri.origin}/v1/text-to-speech/$voice?output_format=pcm_24000',
        _ => compatibleEndpoint(),
      };
      return PocketReadAloudTarget._(
        endpoint,
        deepSeek ? 'DeepSeek 固定 TTS 接口（不发送模型 ID）' : config.tts,
        voice,
      );
    } catch (_) {
      return null; // Never display validation errors containing raw config.
    }
  }
}

enum PocketReadAloudResult {
  played,
  cancelled,
  notConfigured,
  invalidReply,
  busy,
  unavailable,
  synthesisFailed,
  playbackFailed,
}

typedef PocketReadAloudPlayback = ({String id, double progress});
typedef PocketReadAloudSynthesize = Future<Uint8List> Function(VoiceConfig, String, String);
typedef PocketReadAloudPlay = Future<bool> Function(String, Uint8List);
typedef PocketReadAloudNotify = void Function(BuildContext, String, bool);

/// One explicitly selected reply, one transient disclosure, at most one TTS
/// request. No history, attachments, storage or permanent consent enter this
/// API. The page supplies the live row/owner predicates and must revoke when
/// its route loses focus (except during our own confirmation route).
final class PocketReadAloudController with WidgetsBindingObserver {
  PocketReadAloudController({
    ValueListenable<VoiceConfig?>? config,
    ValueListenable<PocketReadAloudPlayback?>? playing,
    PocketReadAloudSynthesize? synthesize,
    PocketReadAloudPlay? play,
    Future<void> Function()? stopPlayback,
    bool Function()? hasActiveCall,
    PocketReadAloudNotify? notify,
  }) : _config = config ?? LunaVoice.config,
       _playing = playing ?? LunaVoice.playing,
       _synthesize = synthesize ?? ((c, role, text) => c.speak(role, text)),
       _play = play ?? LunaVoice.play,
       _stopPlayback = stopPlayback ?? LunaVoice.stop,
       _hasActiveCall = hasActiveCall ?? (() => LunaVoice.activeCall != null),
       _notify = notify ?? ((context, text, error) =>
           showLunaToast(context, text, isError: error)) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _config.addListener(_configurationChanged);
    _playing.addListener(_playbackChanged);
  }

  static const Key confirmKey = Key('perlica_pocket_read_aloud_confirm');
  static const Key cancelKey = Key('perlica_pocket_read_aloud_cancel');
  static const Key textKey = Key('perlica_pocket_read_aloud_text');
  static const String playbackPrefix = 'perlica-read-aloud:';
  static int _sequence = 0;

  final ValueListenable<VoiceConfig?> _config;
  final ValueListenable<PocketReadAloudPlayback?> _playing;
  final PocketReadAloudSynthesize _synthesize;
  final PocketReadAloudPlay _play;
  final Future<void> Function() _stopPlayback;
  final bool Function() _hasActiveCall;
  final PocketReadAloudNotify _notify;
  _ReadAloudRequest? _request;
  bool _foreground = true;
  bool _disposed = false;

  bool get busy => _request != null;
  bool get confirming => _request?.dialog != null;

  bool _safe(bool Function() predicate) {
    try {
      return predicate();
    } catch (_) {
      return false;
    }
  }

  bool _owns(_ReadAloudRequest op) =>
      !_disposed && _foreground && identical(_request, op) &&
      identical(op.config, _config.value) &&
      op.config.style(PocketRole.id) == op.snapshot.style(PocketRole.id) &&
      (op.page?.isActive ?? true) && _safe(op.rowStillValid);

  bool _current(_ReadAloudRequest op) => _owns(op) &&
      (op.page?.isCurrent ?? true) && _safe(op.isCurrent);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) revoke();
  }

  void _configurationChanged() => revoke();

  void _playbackChanged() {
    final op = _request;
    final playback = _playing.value;
    if (op != null && playback != null && playback.id != op.id) revoke();
  }

  /// Call on row changes, withdrawal, replacement, or source removal. No
  /// permission is restored if a withdrawn row subsequently reappears.
  void checkSource({bool deferPlaybackStop = false}) {
    final op = _request;
    if (op != null && !_owns(op)) revoke(deferPlaybackStop: deferPlaybackStop);
  }

  void stop() => revoke();

  /// Invalidates synchronously; an in-flight provider response cannot be
  /// recalled, but will be discarded and will never initiate playback.
  void revoke({bool deferPlaybackStop = false}) {
    final op = _request;
    _request = null;
    if (op == null) return;
    final dialog = op.dialog;
    if (dialog != null) {
      // Route notifications can occur while the navigator is locked.
      scheduleMicrotask(() {
        if (dialog.isActive && !op.dialogClosing) {
          dialog.navigator?.removeRoute(dialog);
        }
      });
    }
    if (_playing.value?.id == op.id) {
      void stopOwnedPlayback() {
        // Do not stop other Luna playback which may have taken over meanwhile.
        if (_playing.value?.id != op.id) return;
        try {
          unawaited(_stopPlayback().catchError((Object _) {}));
        } catch (_) {
          // No old authorization is restored if the playback stop fails.
        }
      }

      if (deferPlaybackStop) {
        scheduleMicrotask(stopOwnedPlayback);
      } else {
        stopOwnedPlayback();
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _config.removeListener(_configurationChanged);
    _playing.removeListener(_playbackChanged);
    revoke(deferPlaybackStop: true);
  }

  Future<PocketReadAloudResult> request(
    BuildContext context, {
    required String text,
    required bool Function() isCurrent,
    required bool Function() rowStillValid,
  }) async {
    if (_disposed || !_foreground || !context.mounted ||
        !_safe(isCurrent) || !_safe(rowStillValid)) {
      return PocketReadAloudResult.cancelled;
    }
    if (busy) return PocketReadAloudResult.busy;

    PocketReadAloudResult fail(PocketReadAloudResult result, String message) {
      if (!_disposed && _foreground && context.mounted && _safe(isCurrent) &&
          _safe(rowStillValid)) _notify(context, message, true);
      return result;
    }

    final page = ModalRoute.of(context);
    if (page?.isCurrent == false) return PocketReadAloudResult.cancelled;
    if (text.trim().isEmpty || text.runes.length > 4096) {
      return fail(PocketReadAloudResult.invalidReply, '没有可朗读的文字，或回复超过 4096 字符');
    }
    final config = _config.value;
    final target = PocketReadAloudTarget.fromConfig(config);
    if (config == null || target == null) {
      return fail(PocketReadAloudResult.notConfigured, '未配置可用的语音合成（TTS），请先到语音设置配置');
    }
    if (_hasActiveCall() || _playing.value != null) {
      return fail(PocketReadAloudResult.unavailable, '正在通话或播放其他语音，请先停止');
    }
    final op = _ReadAloudRequest(
      id: '$playbackPrefix${++_sequence}',
      page: page,
      config: config,
      isCurrent: isCurrent,
      rowStillValid: rowStillValid,
    );
    _request = op;
    // A secondary route can be pushed and popped before the parent builds
    // again. Also listen to the transition itself while not disclosing.
    void secondaryChanged(AnimationStatus status) {
      if (identical(_request, op) && (op.dialog == null || op.dialogClosing) &&
          status == AnimationStatus.forward) revoke();
    }
    void pageChanged(AnimationStatus status) {
      if (identical(_request, op) && status == AnimationStatus.reverse) revoke();
    }
    final secondary = page?.secondaryAnimation;
    final animation = page?.animation;
    secondary?.addStatusListener(secondaryChanged);
    animation?.addStatusListener(pageChanged);
    Uint8List? audio;
    var synthesizing = false;
    var playing = false;
    try {
      if (!await _confirm(context, op, target, text) || !_current(op)) {
        return PocketReadAloudResult.cancelled;
      }
      if (_hasActiveCall() || _playing.value != null) {
        return fail(PocketReadAloudResult.unavailable, '正在通话或播放其他语音，请先停止');
      }
      synthesizing = true;
      audio = await _synthesize(op.snapshot, PocketRole.id, text);
      synthesizing = false;
      if (!_current(op)) return PocketReadAloudResult.cancelled;
      if (_hasActiveCall() || _playing.value != null) {
        return fail(PocketReadAloudResult.unavailable, '正在通话或播放其他语音，未播放合成结果');
      }
      if (audio.isEmpty) {
        return fail(PocketReadAloudResult.synthesisFailed, '语音服务未返回音频');
      }
      playing = true;
      final finished = await _play(op.id, audio);
      if (!_current(op)) return PocketReadAloudResult.cancelled;
      return finished ? PocketReadAloudResult.played : PocketReadAloudResult.cancelled;
    } catch (_) {
      if (!_current(op)) return PocketReadAloudResult.cancelled;
      if (playing) return fail(PocketReadAloudResult.playbackFailed, '音频已合成，但设备无法播放');
      if (synthesizing) return fail(PocketReadAloudResult.synthesisFailed, '无法合成语音，请检查语音设置');
      return PocketReadAloudResult.cancelled;
    } finally {
      secondary?.removeStatusListener(secondaryChanged);
      animation?.removeStatusListener(pageChanged);
      // The native MethodChannel owns a separate in-memory copy. Discard the
      // Dart copy even on cancellation; a test sink may supply read-only bytes.
      if (audio != null) {
        try { audio.fillRange(0, audio.length, 0); } on UnsupportedError { }
      }
      if (identical(_request, op)) _request = null;
    }
  }

  Future<bool> _confirm(
    BuildContext context,
    _ReadAloudRequest op,
    PocketReadAloudTarget target,
    String text,
  ) async {
    final resolved = LunaThemeScope.of(context);
    final backdrop = LunaBackdropStyle.solidColorOf(context);
    final adaptive = LunaBackdropStyle.glassToneOf(context) != LunaGlassTone.darkOverLight;
    final navigator = Navigator.of(context);
    final dialog = _ReadAloudDialogRoute(
      context: context,
      covered: () { if (identical(_request, op)) revoke(); },
      closing: () => op.dialogClosing = true,
      builder: (dialogContext) => LunaThemeScope(
        resolved: resolved,
        child: prism.Theme(
          data: resolved.prismTheme,
          child: LunaBackdropStyle(
            solidColor: backdrop,
            adaptiveGlass: adaptive,
            child: Builder(builder: (chrome) => Dialog(
              backgroundColor: Colors.transparent,
              elevation: 0,
              insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
              constraints: const BoxConstraints(maxWidth: 378),
              child: LunaSurface(
                level: prism.SurfaceLevel.floatingOf(prism.Theme.of(chrome).colorScheme),
                padding: const EdgeInsets.all(18),
                overlayStyle: LiquidGlassOverlayStyle.frosted,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('朗读这一条小佩回复？', style: Theme.of(chrome).textTheme.titleMedium),
                    const SizedBox(height: 10),
                    Flexible(child: SingleChildScrollView(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('语音合成服务：${target.endpoint}'),
                        Text('合成模型：${target.model}'),
                        Text('音色：${target.voice}'),
                        const SizedBox(height: 8),
                        const Text('本次只将下方这条回复文字发送给语音合成服务，不发送其他聊天记录、录音、图片或附件。此确认仅用于本次语音合成，不授权小佩文字 API 或语音识别。服务商可能留存数据并计费。取消无法撤回已发出的请求。合成结果仅在内存播放，不保存。'),
                        const SizedBox(height: 10),
                        const Text('本次发送的文字', style: TextStyle(fontWeight: FontWeight.w600)),
                        Text(text, key: textKey),
                      ],
                    ))),
                    const SizedBox(height: 8),
                    Wrap(alignment: WrapAlignment.end, spacing: 8, children: [
                      TextButton(
                        key: cancelKey,
                        onPressed: () {
                          if (op.dialog?.isCurrent == true) Navigator.of(dialogContext).pop(false);
                        },
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        key: confirmKey,
                        onPressed: () {
                          if (op.dialog?.isCurrent == true) Navigator.of(dialogContext).pop(_owns(op));
                        },
                        child: const Text('确认并朗读'),
                      ),
                    ]),
                  ],
                ),
              ),
            )),
          ),
        ),
      ),
    );
    op.dialog = dialog;
    try {
      final result = await navigator.push(dialog);
      op.dialogClosing = true;
      await dialog.completed;
      return result == true && _owns(op);
    } finally {
      op.dialog = null;
    }
  }
}

final class _ReadAloudRequest {
  _ReadAloudRequest({required this.id, required this.page, required this.config,
    required this.isCurrent, required this.rowStillValid})
    : snapshot = VoiceConfig(config.base, config.key, config.tts, config.stt,
        {PocketRole.id: config.style(PocketRole.id)}, realtime: config.realtime);

  final String id;
  final ModalRoute<dynamic>? page;
  final VoiceConfig config, snapshot;
  final bool Function() isCurrent, rowStillValid;
  DialogRoute<bool>? dialog;
  bool dialogClosing = false;
}

/// A confirmation hidden by another route is revoked even if that route is
/// immediately popped and the old dialog would otherwise become visible again.
final class _ReadAloudDialogRoute extends DialogRoute<bool> {
  _ReadAloudDialogRoute({required super.context, required super.builder,
    required this.covered, required this.closing});

  final VoidCallback covered, closing;

  @override
  bool didPop(bool? result) {
    final popped = super.didPop(result);
    if (popped) closing();
    return popped;
  }

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute != null) covered();
  }
}

/// Non-authorizing entry to Luna's existing, separate voice service settings.
/// This is shared Luna voice configuration, not the Pocket text API or consent.
class PocketReadAloudSettingsTile extends StatelessWidget {
  const PocketReadAloudSettingsTile({super.key, this.routeGuard, this.isOwnerCurrent, this.ownerChanges});

  static const Key tileKey = Key('perlica_pocket_read_aloud_settings');
  final Widget Function(Widget child)? routeGuard;
  final bool Function()? isOwnerCurrent;
  final Listenable? ownerChanges;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([LunaVoice.config, LunaRustBridge.personaLibrary, ownerChanges]),
    builder: (context, _) {
      bool ownsVoiceStyle() => (isOwnerCurrent?.call() ?? true) &&
          PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id));
      final config = LunaVoice.config.value;
      return LunaSettingsRow(
        rowKey: tileKey,
        icon: (color) => LunaGlyph.voiceWave(size: 20, color: color),
        title: '小佩回复朗读',
        subtitle: '使用 Luna 全局共享的语音服务，与小佩私聊模型独立；不在此处授权外发。',
        trailingText: config == null ? '未配置' : '已配置共享服务',
        onTap: ownsVoiceStyle() ? () {
          if (!ownsVoiceStyle()) return;
          final page = ValueListenableBuilder(
            valueListenable: LunaRustBridge.personaLibrary,
            builder: (_, __, ___) => ownsVoiceStyle()
                ? VoiceModelScreen(cardId: PocketRole.id,
                    confirmNetworkActions: true, isNetworkOwnerCurrent: ownsVoiceStyle,
                    networkOwnerChanges: Listenable.merge([ownerChanges, LunaRustBridge.personaLibrary]))
                : const Scaffold(body: Center(child: Text('小佩角色已失效；语音设置已关闭'))),
          );
          Navigator.of(context).push<void>(LunaGlassPageRoute<void>(
            builder: (_) => routeGuard?.call(page) ?? page,
          ));
        } : null,
      );
    },
  );
}
