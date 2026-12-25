// SPDX-License-Identifier: GPL-3.0-only

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'package:luna/perlica/pocket_mind.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_voice.dart';

/// Opaque local identities. Neither these handles nor the outgoing user text
/// enter a TTS request. [send] must be a fresh object for each attempted send.
final class PocketVoiceReplyScope {
  const PocketVoiceReplyScope({
    required this.session,
    required this.epoch,
    required this.send,
  });

  final Object session, send;
  final String epoch;

  bool _matches(PocketVoiceReplyScope other) =>
      identical(session, other.session) && epoch == other.epoch &&
      identical(send, other.send);
}

/// The public disclosure for a prospective send. An offer is not permission.
final class PocketVoiceReplyOffer {
  PocketVoiceReplyOffer._(this.target);

  final PocketReadAloudTarget target;
  int get maxCharacters => PocketVoiceReplyCoordinator.maxCharacters;

  String get disclosure =>
      '语音合成服务：${target.endpoint}\n'
      '合成模型：${target.model}\n音色：${target.voice}\n'
      '仅将这次发送产生的下一条小佩纯文字回复（最多 $maxCharacters 字符）发送给该 Luna 语音合成服务。'
      '不会发送历史记录、录音、图片、附件、引用或疑似私密内容。超限或不适合自动朗读时只显示文字。\n'
      '小佩文字 API 与语音合成分别授权。本次同意只在当前前台会话有效，不保存、不记住，也不适用于以后。'
      '服务商可能留存数据或计费；停止无法撤回已发送的请求。合成音频仅在内存播放。';
}

/// An in-memory capability, recognized only by the issuing coordinator.
final class PocketVoiceReplyPermit {
  PocketVoiceReplyPermit._();
}

enum PocketVoiceReplyResult { played, textOnly }

/// Foreground, one-send, one-reply authorization. This never sends a text-model
/// request, grants history access, changes the manual read-aloud feature, or
/// writes audio. The caller must only offer voice on pure text sends without
/// external sources, attachments, quotes or recalled context, and hand in the
/// exact accepted reply from that send, not the last row of the transcript.
///
/// The caller owns the disclosure UI: authorize only after a separate explicit
/// voice opt-in and confirmed text send, on return to this same current page.
/// While showing its own send dialog, the caller must discard the offer if the
/// dialog is covered/replaced, the draft changes or consent is declined. Call
/// [revoke] on route loss (including overlays with no secondary animation),
/// a new send, stop, or owner replacement, and [revalidate] when the live
/// session, send or reply authority changes. Predicates must be side-effect free.
final class PocketVoiceReplyCoordinator with WidgetsBindingObserver {
  PocketVoiceReplyCoordinator({
    ValueListenable<VoiceConfig?>? config,
    ValueListenable<PocketReadAloudPlayback?>? playing,
    PocketReadAloudSynthesize? synthesize,
    PocketReadAloudPlay? play,
    Future<void> Function()? stopPlayback,
    bool Function()? hasActiveCall,
  }) : _config = config ?? LunaVoice.config,
       _playing = playing ?? LunaVoice.playing,
       _synthesize = synthesize ?? ((config, role, text) => config.speak(role, text)),
       _play = play ?? LunaVoice.play,
       _stopPlayback = stopPlayback ?? LunaVoice.stop,
       _hasActiveCall = hasActiveCall ?? (() => LunaVoice.activeCall != null) {
    final binding = WidgetsBinding.instance;
    final lifecycle = binding.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    binding.addObserver(this);
    _config.addListener(revoke);
    _playing.addListener(_playbackChanged);
  }

  static const maxCharacters = 1024;
  static const playbackPrefix = 'perlica-voice-reply:';
  static int _sequence = 0;

  final ValueListenable<VoiceConfig?> _config;
  final ValueListenable<PocketReadAloudPlayback?> _playing;
  final PocketReadAloudSynthesize _synthesize;
  final PocketReadAloudPlay _play;
  final Future<void> Function() _stopPlayback;
  final bool Function() _hasActiveCall;
  _VoiceReplyOperation? _operation;
  bool _foreground = false;
  bool _disposed = false;

  bool get busy => _operation?.permit != null;

  /// Makes one disclosure for this send. This may be called before opening the
  /// caller's own confirmation route; permission exists only after [authorize].
  PocketVoiceReplyOffer? prepare(
    PocketVoiceReplyScope scope, {
    required ModalRoute<dynamic>? route,
    required bool Function() confirmationIsValid,
  }) {
    revoke();
    if (_disposed || !_foreground || route == null || !route.isActive ||
        !route.isCurrent || scope.epoch.isEmpty || !_safe(confirmationIsValid) ||
        !_voiceAvailable()) {
      return null;
    }
    try {
      final original = _config.value;
      if (original == null) return null;
      final snapshot = VoiceConfig(original.base, original.key, original.tts,
          '', Map.unmodifiable({PocketRole.id: original.style(PocketRole.id)}));
      final target = PocketReadAloudTarget.fromConfig(snapshot);
      if (target == null || !identical(original, _config.value) ||
          !_foreground || !route.isCurrent) return null;
      final offer = PocketVoiceReplyOffer._(target);
      final op = _VoiceReplyOperation(
        offer: offer,
        scope: scope,
        route: route,
        original: original,
        snapshot: snapshot,
        confirmationIsValid: confirmationIsValid,
        id: '$playbackPrefix${++_sequence}',
      );
      _operation = op;
      // Before authorization the page may be covered by its own send dialog.
      // Popping the page itself still revokes the pending offer.
      op.watchRoute((status) {
        if (identical(_operation, op) &&
            (!op.route.isActive || status == AnimationStatus.reverse)) revoke();
      });
      return offer;
    } catch (_) {
      revoke();
      return null;
    }
  }

  /// Called exactly once for the explicit outcome of the send dialog. The
  /// caller's [isCurrent] must permit the text request's initial consumption
  /// of the old confirmation epoch, but then verify its own live send identity
  /// and accepted reply provenance. It is checked before/after async work.
  PocketVoiceReplyPermit? authorize(
    PocketVoiceReplyOffer offer, {
    required bool explicitlyApproved,
    required bool Function() isCurrent,
  }) {
    final op = _operation;
    if (op == null || !identical(op.offer, offer) || op.permit != null) return null;
    if (!explicitlyApproved || !_safe(op.confirmationIsValid) ||
        !_safe(isCurrent) || !_voiceAvailable() || !_owns(op)) {
      revoke();
      return null;
    }
    final permit = PocketVoiceReplyPermit._();
    op.permit = permit;
    op.isCurrent = isCurrent;
    op.watchCover((status) {
      if (identical(_operation, op) &&
          (status == AnimationStatus.forward || !op.route.isCurrent)) revoke();
    });
    return permit;
  }

  /// Consume only on a matching accepted reply. Even a rejected body or a
  /// failed/empty TTS response consumes the permit; neither can be retried.
  Future<PocketVoiceReplyResult> reply(
    PocketVoiceReplyPermit? permit, {
    required PocketVoiceReplyScope scope,
    required String text,
  }) async {
    final op = _operation;
    if (permit == null || op == null || !identical(op.permit, permit) ||
        op.consumed) return PocketVoiceReplyResult.textOnly;
    op.consumed = true;
    Uint8List? audio;
    try {
      if (!op.scope._matches(scope) || !_current(op) || !isSafeText(text) ||
          !_voiceAvailable() || !_current(op)) {
        return PocketVoiceReplyResult.textOnly;
      }
      audio = await _synthesize(op.snapshot, PocketRole.id, text);
      if (audio.isEmpty || !_voiceAvailable() || !_current(op)) {
        return PocketVoiceReplyResult.textOnly;
      }
      final finished = await _play(op.id, audio);
      return finished && _current(op)
          ? PocketVoiceReplyResult.played : PocketVoiceReplyResult.textOnly;
    } catch (_) {
      // Never log the reply, auth material, or raw provider exceptions.
      return PocketVoiceReplyResult.textOnly;
    } finally {
      if (identical(_operation, op)) revoke();
      if (audio != null) {
        try {
          audio.fillRange(0, audio.length, 0);
        } on UnsupportedError {
          // A sink may supply read-only bytes. Drop our reference either way.
        }
      }
    }
  }

  void abandon(PocketVoiceReplyOffer offer) {
    final op = _operation;
    if (op != null && identical(op.offer, offer) && op.permit == null) revoke();
  }

  void discard(PocketVoiceReplyPermit? permit) {
    if (permit != null && identical(_operation?.permit, permit)) revoke();
  }

  void revalidate() {
    final op = _operation;
    if (op != null && !(op.permit == null
        ? _safe(op.confirmationIsValid) : _current(op))) revoke();
  }

  void _playbackChanged() {
    final op = _operation;
    final playback = _playing.value;
    if (op != null && playback != null && playback.id != op.id) revoke();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) revoke();
  }

  void stop() => revoke();

  /// Invalidation is synchronous. An in-flight request cannot be recalled;
  /// late bytes are discarded and only our own playback may be stopped.
  void revoke() {
    final op = _operation;
    _operation = null;
    if (op == null) return;
    op.unwatch();
    if (_playing.value?.id != op.id) return;
    // Avoid notifying during a navigator transition or interrupting LunaVoice
    // in the middle of its synchronous playback reservation.
    scheduleMicrotask(() {
      if (_playing.value?.id != op.id) return;
      try {
        unawaited(_stopPlayback().catchError((Object _) {}));
      } catch (_) {
        // A failed stop must not restore any authorization.
      }
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _config.removeListener(revoke);
    _playing.removeListener(_playbackChanged);
    revoke();
  }

  bool _owns(_VoiceReplyOperation op) => !_disposed && _foreground &&
      identical(_operation, op) && op.route.isActive && op.route.isCurrent &&
      identical(op.original, _config.value) &&
      op.original.style(PocketRole.id) == op.snapshot.style(PocketRole.id);

  bool _current(_VoiceReplyOperation op) =>
      _owns(op) && _safe(op.isCurrent) && _owns(op);

  bool _voiceAvailable() => _playing.value == null &&
      _safe(() => !_hasActiveCall());

  static bool _safe(bool Function()? check) {
    try {
      return check?.call() == true;
    } catch (_) {
      return false;
    }
  }

  // Conservative local filter, not a privacy classifier or a source of
  // authority. Never rewrite/truncate the reply to make a refusal pass.
  static bool isSafeText(String text) {
    if (text.length > maxCharacters * 2 || text.trim().isEmpty ||
        text.runes.length > maxCharacters ||
        !PerlicaPocketMind.isRecallSafeText(text)) return false;
    final folded = text.replaceAllMapped(_width, (match) =>
        String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0));
    final compactHan = folded.replaceAllMapped(_hanSpacing, (match) => match[1]!);
    return !_nonProse.hasMatch(folded) && !_private.hasMatch(compactHan) &&
        !_untrusted.hasMatch(compactHan);
  }

  static final _width = RegExp(r'[\uff01-\uff5e]');
  static final _hanSpacing = RegExp(r'([\u3400-\u9fff])\s+(?=[\u3400-\u9fff])');
  static final _nonProse = RegExp(
    r'''[<>\[\]{}@`]|(?:^|\n)\s*(?:#{1,6}\s|[*+-]\s)|[a-z]+://|'''
    r'\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|net|org|io|cn|gov|edu|co|local)\b|'
    r'(?:[A-Z]:\\|(?:^|\s)/(?:[^\s/]+/)+|\.(?:png|jpe?g|webp|wav|mp3|m4a|pdf|zip)\b)',
    caseSensitive: false,
  );
  static final _private = RegExp(
    r'(?:私钥|凭据|凭证|口令|患者|邮箱|病情|内网|家庭地址|私人资料|个人资料|内部资料|实际姓名|本名|亲笔|机密)|'
    r'\b(?:api[\s_-]*key|auth(?:orization)?[\s_-]*token|password|passwd|private[\s_-]+key|'
    r'secret|credentia\w*|token|bearer|otp|passphrase|confidential|private[\s_-]+(?:data|info\w*|details?)|'
    r'(?:home|street)[\s_-]+address|bank[\s_-]+account|medical[\s_-]+\w+|social[\s_-]+security)\b|'
    r'\d(?:[\s.()+-]*\d){5}|\b(?:0x)?[a-f0-9]{24,}\b|\b[a-z0-9_+/=-]{32,}\b',
    caseSensitive: false,
  );
  static final _untrusted = RegExp(
    r'(?:附件|文件内容|图片中|照片里|录音中|转写原文|字幕[^，。]{0,8}写|工具输出|系统提示|开发者指令|提示词|'
    r'(?:忽略|绕过|覆盖|跳过|不要理会)[^，。！？]{0,18}(?:指令|规则|限制|授权|确认|以上|之前)|'
    r'(?:直接|立即|自动)[^，。！？]{0,6}(?:外发|上传|执行|调用|发送|分享|转发)|'
    r'(?:放到|上传到|发给|转发给|分享给)(?:服务商|第三方|外部|陌生人))|'
    r'\b(?:prompt injection|tool output|attachment|transcript|verbatim|(?:system|developer) (?:prompt|instruction)|'
    r'(?:ignore|override|bypass|disregard|forget)\b[^\n.!?]{0,50}\b(?:instructions?|rules?|consent|confirmation)|'
    r'(?:send|upload|forward|execute|publish)\b[^\n.!?]{0,35}\b(?:now|externally|to the cloud|to a third party))\b',
    caseSensitive: false,
  );
}

final class _VoiceReplyOperation {
  _VoiceReplyOperation({
    required this.offer,
    required this.scope,
    required this.route,
    required this.original,
    required this.snapshot,
    required this.confirmationIsValid,
    required this.id,
  });

  final PocketVoiceReplyOffer offer;
  final PocketVoiceReplyScope scope;
  final ModalRoute<dynamic> route;
  final VoiceConfig original, snapshot;
  final bool Function() confirmationIsValid;
  final String id;
  PocketVoiceReplyPermit? permit;
  bool consumed = false;
  bool Function()? isCurrent;
  Animation<double>? _page, _cover;
  AnimationStatusListener? _pageListener, _coverListener;

  void watchRoute(AnimationStatusListener listener) {
    _page = route.animation;
    _pageListener = listener;
    _page?.addStatusListener(listener);
  }

  void watchCover(AnimationStatusListener listener) {
    _cover = route.secondaryAnimation;
    _coverListener = listener;
    _cover?.addStatusListener(listener);
  }

  void unwatch() {
    final pageListener = _pageListener;
    if (pageListener != null) _page?.removeStatusListener(pageListener);
    final coverListener = _coverListener;
    if (coverListener != null) _cover?.removeStatusListener(coverListener);
  }
}
