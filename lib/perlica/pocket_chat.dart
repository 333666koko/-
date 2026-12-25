import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_admission.dart';
import 'package:luna/perlica/pocket_builtin_reply_stickers.dart';
import 'package:luna/perlica/pocket_local_reminder.dart';
import 'package:luna/perlica/pocket_local_reminder_screen.dart';
import 'package:luna/perlica/pocket_photo.dart';
import 'package:luna/perlica/pocket_photo_preview.dart';
import 'package:luna/perlica/pocket_camera.dart';
import 'package:luna/perlica/pocket_private_draft.dart';
import 'package:luna/perlica/pocket_quote.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_reply_stickers.dart';
import 'package:luna/perlica/pocket_voice_reply.dart';
import 'package:luna/perlica/pocket_sticker_dialog.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/perlica/pocket_stickers.dart';
import 'package:luna/perlica/pocket_voice_clip.dart';
import 'package:luna/services/luna_sticker_library.dart';
import 'package:luna/services/luna_photo_picker.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/api/stickers.dart' show StickerDto;
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/liquid_glass_surface.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_choices.dart';
import 'package:luna/widgets/luna_composer_drawer.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_destructive_confirmation.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_surface.dart';
import 'package:luna/widgets/luna_top_status_pill.dart';
import 'package:luna/widgets/luna_voice_widgets.dart' show VoiceBubble;

/// Luna's native text conversation for the isolated 小佩 companion.
class PocketChat extends StatefulWidget {
  const PocketChat({super.key, required this.controller, this.settingsPageBuilder});

  final PerlicaPocketController controller;
  final Widget Function()? settingsPageBuilder;

  static const Key screenKey = Key('perlica_pocket_chat');
  static const Key cancelExternalKey = Key('perlica_pocket_cancel_external');
  static const Key confirmExternalKey = Key('perlica_pocket_confirm_external');
  static const Key cancelReplyKey = Key('perlica_pocket_cancel_reply');
  static const Key retryDraftKey = Key('perlica_pocket_retry_draft');
  static const Key sendScopeKey = Key('perlica_pocket_send_scope');
  static const Key configureKey = Key('perlica_pocket_configure');
  static const Key settingsKey = Key('perlica_pocket_settings_button');
  static const Key refreshReminderKey = Key('perlica_pocket_refresh_reminder');

  @override
  State<PocketChat> createState() => _PocketChatState();
}

enum _SendScope { current, once, recent, continuousRecent, savedContext, voiceReply, stickerReply }

enum _ChatAction { search, withdraw, helpful, notHelpful, initiative, localReminder, stopReading, saveDraft, restoreDraft, deleteDraft, topic, computer, clear }

class _PendingSend {
  final cancel = Completer<bool>();
}

/// Local-only handle for an attempted text request whose outcome is unknown.
/// The epoch is the controller's *post-admission* epoch, not the spent grant.
class _FailedTextDraft {
  _FailedTextDraft({
    required this.controller,
    required this.epoch,
    required this.foregroundEpoch,
    required this.draftRevision,
    required this.scope,
    required this.text,
  }) : provider = controller.provider,
       model = controller.model,
       endpoint = controller.endpoint;

  final PerlicaPocketController controller;
  final String epoch;
  final int foregroundEpoch;
  final int draftRevision;
  final _SendScope scope;
  final String text, provider, model, endpoint;
}

class _PocketChatState extends State<PocketChat>
    with
        SingleTickerProviderStateMixin,
        WidgetsBindingObserver,
        LunaComposerLayout<PocketChat> {
  static const double _topButtonSize = 46;
  static const double _topHorizontalInset = 16;
  static const double _topVerticalOffset = 10;
  static const double _retryNoticeHeight = 52;
  static const int _maxSentQuoteLinks = 16;

  final _composer = TextEditingController();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  _SendScope _scope = _SendScope.current;
  String? _scopeEpoch;
  int? _scopeRecentEpoch;
  PocketRecentSessionGrant? _recentSessionGrant;
  _PendingSend? _waiting;
  _FailedTextDraft? _failedDraft;
  _FailedTextDraft? _confirmingRetry;
  int _retryGeneration = 0;
  int _controllerSwapGeneration = 0;
  bool _controllerSwapPending = false;
  double _composerBodyHeight = 56;
  String _draftText = '';
  int _draftRevision = 0;
  int _foregroundEpoch = 0;
  int _controllerChangeSerial = 0;
  bool _foreground = true;
  // A modal initiative card is a child route, so the page route is expected
  // to be non-current while the card is open.  This signal is only for
  // lifecycle/route invalidation; the card also listens to the controller.
  final _initiativeView = ChangeNotifier();
  bool _searching = false;
  bool _stoppedOnPop = false;
  bool _initiativePresented = false;
  PocketInitiativeCandidate? _presentedInitiative;
  PocketInitiativeCandidate? _initiativeInvalidated;
  int _initiativeDisplayToken = 0;
  Timer? _initiativeLifetime;
  bool _stickerBusy = false;
  bool _authorizingRecording = false;
  final _readAloud = PocketReadAloudController();
  final _voiceReply = PocketVoiceReplyCoordinator();
  Object? _voiceSendIdentity;
  bool _pickingPocketPhoto = false;
  bool _capturingPocketPhoto = false;
  final PocketCamera _pocketCamera = const PocketCamera();
  Object? _cameraOperation;
  PocketPhoto? _draftPhoto;
  PocketQuote? _draftQuote;
  final _sentQuoteLinks = <String, PocketSentQuoteLink>{};
  String? _feedQuoteAnchor;
  Timer? _sentQuoteExpiry;
  int _sentQuoteViewEpoch = 0;
  final _privateDraftBridge = const PocketPrivateDraftBridge();
  bool _draftActionInFlight = false;
  bool _wasCurrent = false;
  ModalRoute<dynamic>? _quoteRoute;
  final _reminderService = const PocketLocalReminder();
  PocketLocalReminderProjection? _reminder;
  bool _reminderStatusUnknown = false;
  bool _reminderShownThisRoute = false;
  bool _reminderLoading = false;
  int _reminderRequest = 0;
  Timer? _reminderRefreshTimer;

  PerlicaPocketController get _controller => widget.controller;
  bool get _routeCurrent => ModalRoute.isCurrentOf(context) != false;
  bool get _canInteract => mounted && !_stoppedOnPop && !_controllerSwapPending && _foreground && _routeCurrent;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_changed);
    _composer.addListener(_trackDraft);
    _search.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant PocketChat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.controller, _controller)) return;
    final swapGeneration = ++_controllerSwapGeneration;
    final replacement = _controller;
    final draftRevision = _draftRevision;
    // Revoke capabilities synchronously, but hide the route until controller-
    // owned notifiers and text fields can be cleared outside this build phase.
    _controllerSwapPending = true;
    _cancelPocketCamera();
    _clearSentQuoteLinks();
    _invalidateRetry();
    oldWidget.controller.removeListener(_changed);
    _readAloud.revoke(deferPlaybackStop: true);
    _voiceReply.revoke();
    _finishWaiting();
    if (!_stoppedOnPop) {
      unawaited(oldWidget.controller.stop(deferNotification: true));
    }
    _stoppedOnPop = false;
    _foregroundEpoch++;
    _reminderRequest++;
    _reminder = null;
    _reminderStatusUnknown = false;
    _reminderShownThisRoute = false;
    _draftPhoto = null;
    _draftQuote = null;
    _clearSentQuoteLinks();
    // Do not carry a draft into a replacement conversation/controller.
    _resetScope();
    _searching = false;
    _initiativePresented = false;
    _presentedInitiative = null;
    _initiativeInvalidated = null;
    _initiativeLifetime?.cancel();
    _controller.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || swapGeneration != _controllerSwapGeneration ||
          !identical(_controller, replacement)) return;
      // The old controller can no longer own this route; clear both edit
      // buffers before revealing the replacement, even if a later swap won.
      _composer.clear();
      _search.clear();
      if (_draftRevision <= draftRevision) _draftRevision = draftRevision + 1;
      _initiativeView.notifyListeners();
      setState(() => _controllerSwapPending = false);
    });
  }

  @override
  void dispose() {
    _cancelPocketCamera();
    _clearSentQuoteLinks();
    _controller.revokeRecentSessionGrant();
    _controller.removeListener(_changed);
    _readAloud.dispose();
    _voiceReply.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _initiativeLifetime?.cancel();
    _initiativeView.dispose();
    _reminderRefreshTimer?.cancel();
    _sentQuoteExpiry?.cancel();
    _sentQuoteExpiry = null;
    _stopPocketAudio(defer: true);
    _finishWaiting();
    if (!_stoppedOnPop) {
      unawaited(_controller.stop(deferNotification: true));
    }
    _search.dispose();
    _searchFocus.dispose();
    _composer.dispose();
    super.dispose();
  }

  void _stopPocketAudio({bool defer = false}) {
    final playback = LunaVoice.playing.value?.id;
    if (playback == null || !playback.startsWith(VoiceBubble.memoryPlaybackPrefix)) return;
    void stop() {
      if (LunaVoice.playing.value?.id == playback) {
        unawaited(LunaVoice.stop().catchError((Object _) {}));
      }
    }
    if (defer) {
      WidgetsBinding.instance.addPostFrameCallback((_) => stop());
    } else {
      stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = _routeCurrent;
    _quoteRoute = ModalRoute.of(context);
    if (_wasCurrent && !current) {
      _clearSentQuoteLinks();
      _cancelPocketCamera();
      if (!_readAloud.confirming) _readAloud.revoke(deferPlaybackStop: true);
      // A voice offer has no authority while its own confirmation is open.
      // Once granted, even a popup covering this page revokes the reply.
      if (_voiceReply.busy) _voiceReply.revoke();
      _reminderRefreshTimer?.cancel();
      _reminderRequest++;
      _reminder = null;
      _reminderStatusUnknown = false;
      _reminderShownThisRoute = false;
      _stopPocketAudio(defer: true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _initiativeView.notifyListeners();
      });
    }
    if (!_wasCurrent && current) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_canInteract) {
          unawaited(_refreshReminder());
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _initiativeView.notifyListeners();
      });
    }
    _wasCurrent = current;
  }

  Future<void> _runDraftAction(Future<void> Function() action) async {
    if (_draftActionInFlight || !_canInteract) return;
    _draftActionInFlight = true;
    try { await action(); } finally { _draftActionInFlight = false; }
  }

  Future<void> _savePrivateDraft(BuildContext chrome) async {
    final owner = _controller;
    final revision = owner.privateDraftRevision;
    final text = _composer.text;
    if (!_canInteract || revision == null || text.trim().isEmpty || _draftPhoto != null || _draftQuote != null) {
      showLunaToast(chrome, '只可保留非空文字；图片、引用和语音不会写入草稿', isError: true);
      return;
    }
    final generation = _draftRevision;
    final visibility = _foregroundEpoch;
    bool current() => mounted && _foreground && visibility == _foregroundEpoch &&
        identical(owner, _controller) && generation == _draftRevision &&
        owner.privateDraftRevision == revision;
    final String previous;
    try { previous = await _privateDraftBridge.privateDraftToken(revision); }
    on PocketPrivateDraftException {
      if (_canInteract) showLunaToast(chrome, '无法确认已有草稿；未覆盖', isError: true);
      return;
    }
    if (!current() || !_canInteract) return;
    final approved = await showPocketPrivateDraftSaveDialog(chrome,
      isCurrent: current,
      replacing: previous.isNotEmpty,
    );
    if (!approved || !_canInteract || !current()) return;
    try {
      await _privateDraftBridge.savePrivateDraft(
        revision: revision, text: text, consent: true, previousToken: previous,
      );
      if (_canInteract && current()) {
        showLunaToast(chrome, '已加密保留本机文字草稿');
      }
    } on PocketPrivateDraftException {
      if (_canInteract && chrome.mounted) showLunaToast(chrome, '草稿未确认保存，请刷新后重试', isError: true);
    }
  }

  Future<void> _restorePrivateDraft(BuildContext chrome) async {
    final owner = _controller;
    final revision = owner.privateDraftRevision;
    if (revision == null || !_canInteract) return;
    if (_draftPhoto != null || _draftQuote != null) {
      showLunaToast(chrome, '先移除图片或引用，再恢复文字草稿', isError: true);
      return;
    }
    final generation = _draftRevision;
    final visibility = _foregroundEpoch;
    bool current() => mounted && _foreground && visibility == _foregroundEpoch &&
        identical(owner, _controller) && generation == _draftRevision &&
        owner.privateDraftRevision == revision;
    final draft = await _readDraftForAction(chrome, revision);
    if (draft == null || !current() || !_canInteract) return;
    final approved = await showPocketPrivateDraftRestoreDialog(chrome, draft: draft,
      hasCurrentEdit: _composer.text.isNotEmpty || _draftPhoto != null || _draftQuote != null,
      isCurrent: current,
      changes: Listenable.merge([owner, _composer]),
    );
    if (!approved || !_canInteract || !current() || _draftPhoto != null || _draftQuote != null) return;
    try {
      final live = await _privateDraftBridge.privateDraftToken(revision);
      if (!_canInteract || !current() || live != draft.token) return;
    } on PocketPrivateDraftException { return; }
    _composer.text = draft.text;
    showLunaToast(chrome, '已放回本机草稿；未发送');
  }

  Future<void> _deletePrivateDraft(BuildContext chrome) async {
    final owner = _controller;
    final revision = owner.privateDraftRevision;
    if (revision == null || !_canInteract) return;
    final visibility = _foregroundEpoch;
    bool current() => mounted && _foreground && visibility == _foregroundEpoch &&
        identical(owner, _controller) && owner.privateDraftRevision == revision;
    final String token;
    try { token = await _privateDraftBridge.privateDraftToken(revision); }
    on PocketPrivateDraftException {
      if (_canInteract && current()) showLunaToast(chrome, '本机草稿状态未确认', isError: true);
      return;
    }
    if (!current() || !_canInteract) return;
    if (token.isEmpty) { showLunaToast(chrome, '没有已保留的本机草稿'); return; }
    final approved = await showPocketPrivateDraftDeleteDialog(chrome,
      isCurrent: current,
    );
    if (!approved || !_canInteract || !current()) return;
    try {
      final cleared = await _privateDraftBridge.clearPrivateDraft(revision: revision, token: token);
      if (_canInteract && chrome.mounted) showLunaToast(chrome, cleared ? '已删除本机草稿' : '草稿已变化，未删除', isError: !cleared);
    } on PocketPrivateDraftException {
      if (_canInteract && chrome.mounted) showLunaToast(chrome, '草稿删除未确认', isError: true);
    }
  }

  Future<PocketPrivateDraft?> _readDraftForAction(BuildContext chrome, String revision) async {
    try {
      final draft = await _privateDraftBridge.privateDraft(revision);
      if (draft == null && _canInteract && chrome.mounted) showLunaToast(chrome, '没有已保留的本机草稿');
      return draft;
    } on PocketPrivateDraftException {
      if (_canInteract && chrome.mounted) showLunaToast(chrome, '本机草稿状态未确认', isError: true);
      return null;
    }
  }

  Future<void> _refreshReminder() async {
    if (!_canInteract) return;
    if (_reminderLoading) {
      return;
    }
    _reminderLoading = true;
    final request = ++_reminderRequest;
    final visibility = _foregroundEpoch;
    try {
      final status = await _reminderService.status();
      final item = status.item;
      if (_canInteract && visibility == _foregroundEpoch && request == _reminderRequest) {
        if (item != _reminder || _reminderStatusUnknown) {
          setState(() { _reminder = item; _reminderStatusUnknown = false; });
        }
        if (item != null) _reminderShownThisRoute = true;
        _reminderRefreshTimer?.cancel();
        final due = status.dueAt;
        if (status.state == PocketLocalReminderState.armed && due != null) {
          final next = due.difference(DateTime.now());
          // WorkManager is inexact. During its delivery window, re-read only
          // on this visible private route, never invoke a model or re-enqueue.
          _reminderRefreshTimer = Timer(
            next > Duration.zero ? next + const Duration(seconds: 3) : const Duration(minutes: 1),
            () { if (_canInteract) unawaited(_refreshReminder()); },
          );
        }
      }
    } on PocketLocalReminderException {
      if (_canInteract && visibility == _foregroundEpoch && request == _reminderRequest &&
          _reminder != null && _reminderShownThisRoute) {
        // Keep the last confirmed local projection visible, but mark its
        // status unknown. A read failure must not look like a delivery/removal
        // and must never trigger an automatic arm, dismiss, or retry.
        setState(() => _reminderStatusUnknown = true);
      }
    } finally {
      _reminderLoading = false;
    }
  }

  void _refreshDisplayedReminder() {
    // Keep the chat current; a popup route would discard the projection.
    // Ignore repeat taps while a status read is still in flight.
    if (_reminder != null && _reminderShownThisRoute && !_reminderLoading) {
      unawaited(_refreshReminder());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final next = state == AppLifecycleState.resumed;
    if (_foreground == next) return;
    setState(() {
      _foreground = next;
      if (!next) {
        _clearSentQuoteLinks();
        _controller.revokeRecentSessionGrant();
        _reminderRefreshTimer?.cancel();
        _foregroundEpoch++;
        _invalidateRetry();
        _reminderRequest++;
        _reminder = null;
        _reminderStatusUnknown = false;
        _reminderShownThisRoute = false;
        _reminderLoading = false;
        if (_scope == _SendScope.continuousRecent) {
          _scopeRecentEpoch = null;
          _resetScope();
        } else if (_scope == _SendScope.voiceReply || _scope == _SendScope.stickerReply) {
          _scope = _SendScope.once;
          _scopeEpoch = null;
        } else if (_scope != _SendScope.once && _scope != _SendScope.savedContext) {
          _resetScope();
        }
        _searching = false;
        _presentedInitiative = null;
        _initiativeView.notifyListeners();
      }
    });
    if (!next) {
      _cancelPocketCamera();
      _readAloud.revoke();
      _voiceReply.revoke();
      _stopPocketAudio();
      // The app owner also suspends the controller. Reject any late screen
      // result even if this widget was mounted without that owner.
      if (_waiting != null) _cancelReply(announce: false);
      _search.clear();
      _searchFocus.unfocus();
      closeComposer();
      } else {
        unawaited(_refreshReminder());
        _pruneSentQuoteLinks();
    }
  }

  void _trackDraft() {
    final current = _composer.text;
    if (_draftText != current) {
      if (_cameraOperation != null) _cancelPocketCamera();
      _draftText = current;
      _draftRevision++;
      if (_failedDraft != null && mounted) {
        setState(_invalidateRetry);
      }
    }
  }

  void _invalidateRetry() {
    _failedDraft = null;
    _retryGeneration++;
  }

  bool _retryStillCurrent(_FailedTextDraft draft) => mounted &&
      identical(_failedDraft, draft) && !_stoppedOnPop && _foreground &&
      identical(_controller, draft.controller) &&
      draft.foregroundEpoch == _foregroundEpoch &&
      draft.draftRevision == _draftRevision &&
      draft.epoch == _controller.confirmationEpoch &&
      draft.provider == _controller.provider && draft.model == _controller.model &&
      draft.endpoint == _controller.endpoint &&
      _scope == draft.scope && _composer.text.trim() == draft.text &&
      _draftPhoto == null && _draftQuote == null;

  _FailedTextDraft? get _readyRetry {
    final draft = _failedDraft;
    return draft != null && _retryStillCurrent(draft) && !_controller.busy &&
        _waiting == null && !_searching ? draft : null;
  }

  void _changed() {
    _controllerChangeSerial++;
    if (_cameraOperation != null &&
        (_controller.confirmationEpoch == null || !_controller.ready || _controller.busy)) {
      _cancelPocketCamera();
    }
    final failedDraft = _failedDraft;
    if (failedDraft != null && !_retryStillCurrent(failedDraft)) _invalidateRetry();
    _readAloud.checkSource(deferPlaybackStop: true);
    _voiceReply.revalidate();
    final initiative = _presentedInitiative;
    if (initiative != null && !_controller.busy && _controller.reviewInitiative(initiative) == null) {
      // Never leave the last safe source on screen after withdrawal, expiry,
      // scope rotation, or a disabled initiative preference.
      _presentedInitiative = null;
      _initiativeInvalidated = initiative;
      _initiativeLifetime?.cancel();
    }
    _initiativeView.notifyListeners();
    if (mounted) setState(() {});
  }

  void _selectReply(String messageId, [TextSelection? selection]) {
    if (!_canInteract || _controller.busy || _draftPhoto != null) return;
    final quote = _controller.selectQuote(messageId,
      startUtf16: selection?.start ?? 0, endUtf16: selection?.end);
    if (quote == null) {
      showLunaToast(context, '该消息不可引用，请检查回忆授权与来源状态', isError: true);
      return;
    }
    setState(() {
      _resetScope();
      _draftQuote = quote;
    });
    focusComposer();
  }

  void _clearSentQuoteLinks() {
    _sentQuoteViewEpoch++;
    _feedQuoteAnchor = null;
    for (final link in _sentQuoteLinks.values) {
      _controller.discardSentQuoteLink(link);
    }
    _sentQuoteLinks.clear();
    _sentQuoteExpiry?.cancel();
    _sentQuoteExpiry = null;
  }

  void _pruneSentQuoteLinks() {
    _sentQuoteExpiry?.cancel();
    _sentQuoteExpiry = null;
    _sentQuoteLinks.removeWhere((_, link) {
      if (_controller.sentQuoteLinkIsCurrent(link)) return false;
      _controller.discardSentQuoteLink(link);
      return true;
    });
    if (_feedQuoteAnchor != null && !_sentQuoteLinks.containsKey(_feedQuoteAnchor)) {
      _feedQuoteAnchor = null;
    }
    Duration? next;
    for (final link in _sentQuoteLinks.values) {
      final remaining = _controller.sentQuoteTimeToExpiry(link);
      if (remaining != null && (next == null || remaining < next)) next = remaining;
    }
    if (next != null) {
      _sentQuoteExpiry = Timer(next, () {
        if (mounted) setState(_pruneSentQuoteLinks);
      });
    }
  }

  LunaChatMessage? _privateReplyPreview(String replyId, String sourceId) {
    final link = _sentQuoteLinks[replyId];
    // Consult the route itself too: its inherited status may not have rebuilt
    // yet when a previously captured tap runs.
    if (_feedQuoteAnchor != null && !_sentQuoteLinks.containsKey(_feedQuoteAnchor)) {
      _feedQuoteAnchor = null;
    }
    if (_feedQuoteAnchor != null && _feedQuoteAnchor != replyId) return null;
    if (!_canInteract || _quoteRoute?.isCurrent == false || _searching ||
        link == null || link.sourceMessageId != sourceId ||
        !_controller.sentQuoteLinkIsCurrentForReply(link, replyId)) return null;
    final excerpt = _controller.sentQuoteExcerpt(link);
    if (excerpt == null) return null;
    if (!mounted || !_canInteract || _quoteRoute?.isCurrent == false || _searching ||
        _feedQuoteAnchor != replyId || !identical(_sentQuoteLinks[replyId], link)) return null;
    return LunaChatMessage(
      id: sourceId,
      sender: sourceId.endsWith(':user') ? LunaMessageSender.user : LunaMessageSender.ai,
      text: excerpt,
      replyToMessageId: sourceId,
    );
  }

  bool _privateReplyCurrent(String replyId, String sourceId) {
    final link = _sentQuoteLinks[replyId];
    if (_feedQuoteAnchor != null && !_sentQuoteLinks.containsKey(_feedQuoteAnchor)) {
      _feedQuoteAnchor = null;
    }
    return mounted && _canInteract && _quoteRoute?.isCurrent != false && !_searching &&
        _feedQuoteAnchor == replyId && link != null && link.sourceMessageId == sourceId &&
        _controller.sentQuoteLinkIsCurrentForReply(link, replyId);
  }

  void _resetScope() {
    _invalidateRetry();
    final grant = _recentSessionGrant;
    if (grant != null) _controller.revokeRecentSessionGrant(grant);
    _scope = _SendScope.current;
    _scopeEpoch = null;
    _scopeRecentEpoch = null;
    _recentSessionGrant = null;
  }

  _SendScope get _effectiveScope {
    if (_scope == _SendScope.recent &&
        (_scopeEpoch != _controller.confirmationEpoch || !_controller.canIncludeRecentContext)) {
      return _SendScope.current;
    }
    if (_scope == _SendScope.continuousRecent &&
        (_scopeRecentEpoch == null || !_controller.canIncludeRecentContext ||
            _recentSessionGrant == null ||
            !_controller.recentSessionGrantIsCurrent(_recentSessionGrant!))) {
      return _SendScope.current;
    }
    return _scope;
  }

  List<LunaChatMessage> get _messages {
    final q = _searching ? _search.text.trim().toLowerCase() : '';
    final items = <LunaChatMessage>[
      for (final turn in _controller.turns)
        if (q.isEmpty || turn.user.toLowerCase().contains(q) ||
            turn.assistant.toLowerCase().contains(q)) ...[
          _pocketMessage(turn, user: true),
          if (turn.assistant.trim().isNotEmpty || _stickerFor(turn, false) != null)
            _pocketMessage(turn, user: false),
        ],
    ];
    final reminder = _reminder;
    if (reminder == null || !_reminderShownThisRoute ||
        (q.isNotEmpty && !reminder.text.toLowerCase().contains(q))) return items;
    final eventAt = reminder.triggeredAt.millisecondsSinceEpoch;
    final pos = items.indexWhere((item) => (item.sentAtMs ?? 0) > eventAt);
    items.insert(pos < 0 ? items.length : pos, LunaChatMessage(
        id: 'pocket-local-reminder:${reminder.id}',
      sender: LunaMessageSender.ai,
       text: '〔本机提醒 · 非模型生成〕${reminder.text}${_reminderStatusUnknown ? '\n〔状态未确认；保留上次显示，不会补发或重试〕' : ''}',
      sentAtMs: eventAt,
    ));
    return items;
  }

  PocketSticker? _stickerFor(PocketTurn turn, bool user) =>
      user ? turn.userSticker : turn.assistantSticker;

  PocketTurn? _assistantTextSource(String messageId) {
    for (final turn in _controller.turns) {
      if ('${turn.id}:assistant' == messageId && turn.assistant.trim().isNotEmpty &&
          turn.userPhoto == null) return turn;
    }
    return null;
  }

  Future<void> _readReply(String id) async {
    final owner = _controller;
    final source = _assistantTextSource(id);
    if (!_canInteract || source == null || owner.busy) return;
    final text = source.assistant;
    await _readAloud.request(context, text: text,
      isCurrent: () => _canInteract && identical(owner, _controller),
      rowStillValid: () => mounted && identical(owner, _controller) &&
          _assistantTextSource(id)?.assistant == text,
    );
  }

  LunaChatMessage _pocketMessage(PocketTurn turn, {required bool user}) {
    final sticker = _stickerFor(turn, user);
    final id = '${turn.id}:${user ? 'user' : 'assistant'}';
    final link = user ? _sentQuoteLinks[id] : null;
    final linkedSource = user && link != null && !_searching && _canInteract &&
        _controller.sentQuoteLinkIsCurrentForReply(link, id)
        ? link.sourceMessageId : null;
    return LunaChatMessage(
      id: id,
      sender: user ? LunaMessageSender.user : LunaMessageSender.ai,
      text: user ? turn.user : turn.assistant,
      replyToMessageId: linkedSource,
      inMemoryVoiceWav: user ? turn.userVoice?.wav : null,
      inMemoryPhoto: user ? turn.userPhoto : null,
      sticker: sticker == null ? null : LunaStickerAttachment(
        filePath: '',
        thumbPath: '',
        isAnimated: false,
        width: sticker.width,
        height: sticker.height,
        stickerId: sticker.id,
        mimeType: 'image/png',
        description: null,
        inMemoryPng: sticker.png,
      ),
      sentAtMs: turn.at,
    );
  }

  Future<void> _pickPocketPhoto() async {
    final controller = _controller;
    if (!_canInteract || _pickingPocketPhoto || !controller.ready || controller.busy) return;
    // The OS picker may pause/resume the Activity. A pick is not a grant to
    // send anything, regardless of whether the previous send epoch is stale.
    closeComposer();
    setState(() => _pickingPocketPhoto = true);
    try {
      final bytes = await LunaPhotoPicker.pickPocketPhoto();
      if (bytes == null) return;
      try {
        if (!mounted || !_routeCurrent || !identical(controller, _controller)) return;
        final photo = await preparePocketPhoto(bytes);
        if (_canInteract && identical(controller, _controller)) {
          setState(() {
            _invalidateRetry();
            _draftPhoto = photo;
          });
        }
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } catch (_) {
      if (_canInteract && identical(controller, _controller)) {
        showLunaToast(context, '暂时无法添加这张图片；请选择一张静态 JPEG 或 PNG', isError: true);
      }
    } finally {
      if (mounted) setState(() => _pickingPocketPhoto = false);
    }
  }

  void _cancelPocketCamera() {
    final operation = _cameraOperation;
    _cameraOperation = null;
    if (operation != null) {
      _capturingPocketPhoto = false;
      unawaited(_pocketCamera.cancel().catchError((Object _) {}));
    }
  }

  Future<void> _capturePocketPhoto() async {
    final controller = _controller;
    if (!_canInteract || !controller.ready || controller.busy ||
        _capturingPocketPhoto || _pickingPocketPhoto) return;
    if (_draftPhoto != null) {
      showLunaToast(context, '请先移除待发送图片，再拍摄新图', isError: true);
      return;
    }
    if (_draftQuote != null) {
      showLunaToast(context, '请先移除引用，再拍摄图片；文字草稿会保留', isError: true);
      return;
    }
    final token = Object();
    final foregroundEpoch = _foregroundEpoch;
    final confirmationEpoch = controller.confirmationEpoch;
    final draftRevision = _draftRevision;
    bool current() => pocketCameraResultIsCurrent(
      active: mounted && identical(_cameraOperation, token) && _draftPhoto == null && controller.ready && !controller.busy,
      foreground: _foreground && foregroundEpoch == _foregroundEpoch,
      routeCurrent: _routeCurrent && !_stoppedOnPop && !_controllerSwapPending,
      sameController: identical(controller, _controller),
      sameConfirmationEpoch: confirmationEpoch == controller.confirmationEpoch,
      sameDraftRevision: draftRevision == _draftRevision,
    );
    closeComposer();
    _cameraOperation = token;
    setState(() => _capturingPocketPhoto = true);
    Uint8List? bytes;
    try {
      bytes = await _pocketCamera.capture();
      if (bytes == null || !current()) return;
      final photo = await preparePocketPhoto(bytes);
      if (!current()) return;
      setState(() {
        _invalidateRetry();
        _draftPhoto = photo;
      });
    } catch (error) {
      if (current()) showLunaToast(context, pocketCameraErrorText(error), isError: true);
    } finally {
      if (bytes != null) bytes.fillRange(0, bytes.length, 0);
      if (identical(_cameraOperation, token)) {
        _cameraOperation = null;
        if (mounted) setState(() => _capturingPocketPhoto = false);
      }
    }
  }

  Future<void> _sendSticker(BuildContext chrome, StickerDto item) async {
    final controller = _controller;
    final generation = _foregroundEpoch;
    if (!_canInteract || !controller.canSendSticker || _waiting != null || _stickerBusy) return;
    setState(() {
      _invalidateRetry();
      _stickerBusy = true;
    });
    try {
      bool current() => _canInteract && identical(_controller, controller) &&
          generation == _foregroundEpoch && controller.canSendSticker;
      PocketStickerDestination? destination() => !identical(_controller, controller) || controller.busy
          ? null : PocketStickerDestination.tryCreate(
            endpoint: controller.endpoint, model: controller.model, epoch: controller.confirmationEpoch,
          );
      closeComposer();
      if (item.isAnimated) throw const FormatException('animated');
      final file = File(item.thumbPath);
      const limit = 2 * 1024 * 1024;
      final input = await file.open();
      final Uint8List bytes;
      try {
        bytes = await input.read(limit + 1);
      } finally {
        await input.close();
      }
      if (bytes.isEmpty || bytes.length > limit || !current()) return;
      final sticker = await _normaliseSticker(item.stickerId, bytes);
      if (!current()) return;
      final decision = await showPocketStickerDialog(
        chrome, sticker: sticker, canSaveLocally: controller.canSaveSticker,
        isCurrent: current, currentDestination: destination,
      );
      if (decision == null || !current()) return;
      final bool accepted;
      if (decision.action == PocketStickerAction.showToPerlica) {
        final ticket = decision.destination;
        final live = destination();
        final photo = decision.photo;
        if (ticket == null || live == null || photo == null ||
            ticket.endpoint != live.endpoint || ticket.model != live.model || ticket.epoch != live.epoch) return;
        _voiceReply.revoke();
        final reply = controller.send(pocketStickerReplyText,
          once: true, confirmExternal: true, externalEpoch: ticket.epoch,
          confirmedText: pocketStickerReplyText, photo: photo, confirmedPhoto: photo,
        );
        final waiting = controller.waitingForReply ? _PendingSend() : null;
        if (waiting != null) setState(() => _waiting = waiting);
        accepted = await (waiting == null ? reply : Future.any([reply, waiting.cancel.future]));
        if (!mounted || !identical(_controller, controller) ||
            (waiting != null && !identical(waiting, _waiting))) return;
        if (waiting != null) setState(() => _waiting = null);
      } else {
        accepted = await controller.sendSticker(sticker, once: decision.action == PocketStickerAction.localOnce);
      }
      if (!accepted && _canInteract && chrome.mounted) {
        showLunaToast(chrome, controller.status, isError: true);
      }
    } on Object catch (_) {
      if (_canInteract && chrome.mounted) {
        showLunaToast(chrome, '表情包不符合小佩私聊限制', isError: true);
      }
    } finally {
      if (mounted) setState(() => _stickerBusy = false);
    }
  }

  Future<PocketSticker> _normaliseSticker(String id, Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
      if (descriptor.width <= 0 || descriptor.height <= 0 ||
          descriptor.width > 1024 || descriptor.height > 1024) {
        throw const FormatException('size');
      }
      var edge = PocketSticker.maxEdge;
      while (edge >= 24) {
        final isWide = descriptor.width >= descriptor.height;
        final codec = await descriptor.instantiateCodec(
          targetWidth: isWide ? math.min(descriptor.width, edge) : null,
          targetHeight: isWide ? null : math.min(descriptor.height, edge),
        );
        try {
          if (codec.frameCount != 1) throw const FormatException('animated');
          final frame = await codec.getNextFrame();
          try {
            final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
            if (data == null) throw const FormatException('encode');
            final png = Uint8List.fromList(data.buffer.asUint8List());
            if (png.length <= PocketSticker.maxPngBytes) {
              return PocketSticker.fromPng(id: id, png: png);
            }
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
        edge = edge ~/ 2;
      }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
    throw const FormatException('too large');
  }

  Future<bool> _approveRecording(VoiceConfig config, Uint8List recording) async {
    if (_capturingPocketPhoto) return false;
    final controller = _controller;
    final generation = _foregroundEpoch;
    final epoch = controller.confirmationEpoch;
    if (!_canInteract || _authorizingRecording || controller.busy || epoch == null) return false;
    final destination = Uri.tryParse(config.base.trim());
    if (destination == null || destination.host.isEmpty ||
        (destination.scheme != 'https' && destination.scheme != 'http') ||
        destination.userInfo.isNotEmpty || destination.hasQuery || destination.hasFragment) {
      showLunaToast(context, '语音识别地址无效', isError: true);
      return false;
    }
    final PocketVoiceClip clip;
    try {
      clip = PocketVoiceClip.fromWav(recording);
    } on FormatException {
      showLunaToast(context, '这段录音无法发送，请录一段不超过 16 秒的语音', isError: true);
      return false;
    }
    setState(_invalidateRetry);
    _authorizingRecording = true;
    try {
      final approved = await _popup<bool>(
        context,
        title: '允许发送录音做语音识别？',
        content: (_) => Text(
          '录音：${clip.duration.inMilliseconds / 1000} 秒。\n'
          '语音识别服务：${destination.origin}。\n'
          '识别模型：${config.stt}。\n'
          '识别服务会收到这段录音，可能收费。识别后，仍需你确认才会将'
          '转写文字发给小佩的文本模型；取消第二步不能收回已用于识别的录音。',
        ),
        actions: (dialog) => [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('允许识别')),
        ],
      );
      return approved == true && _canInteract && identical(controller, _controller) &&
          generation == _foregroundEpoch && epoch == controller.confirmationEpoch &&
          identical(config, LunaVoice.config.value) && !controller.busy;
    } finally {
      _authorizingRecording = false;
    }
  }

  Future<bool> _sendVoice(BuildContext chrome, String text, Uint8List recording) async {
    final PocketVoiceClip clip;
    try {
      clip = PocketVoiceClip.fromWav(recording);
    } on FormatException {
      return false;
    }
    return _send(chrome, LunaOutgoingMessage(text: text), voiceClip: clip);
  }

  Future<void> _chooseSendScope(BuildContext chrome) async {
    final controller = _controller;
    final epoch = controller.confirmationEpoch;
    if (!_canInteract || controller.busy || epoch == null) return;
    final foregroundEpoch = _foregroundEpoch;
    final current = _effectiveScope;
    closeComposer();
    final choice = await showLunaChoices<_SendScope>(chrome, [
       (_SendScope.current, '标准发送 · 可继续多轮对话', (ink) => current == _SendScope.current ? LunaGlyph.check(color: ink) : LunaGlyph.bubble(color: ink)),
       (_SendScope.once, '仅本次 · 不保存', (ink) => current == _SendScope.once ? LunaGlyph.check(color: ink) : LunaGlyph.shield(color: ink)),
        (_SendScope.continuousRecent, current == _SendScope.continuousRecent
            ? '关闭本会话自动近期带入'
            : '本会话自动带最近两轮…',
          (ink) => current == _SendScope.continuousRecent ? LunaGlyph.check(color: ink) : LunaGlyph.context(color: ink)),
      (_SendScope.voiceReply, '语音合成回复 · 本轮', (ink) => current == _SendScope.voiceReply ? LunaGlyph.check(color: ink) : LunaGlyph.voiceWave(color: ink)),
      (_SendScope.stickerReply, '内置表情回复 · 本轮', (ink) => current == _SendScope.stickerReply ? LunaGlyph.check(color: ink) : LunaGlyph.sparkleStar(color: ink)),
      if (controller.canIncludeRecentContext)
         (_SendScope.recent, '接着刚才聊 · 本轮临时带入近两轮', (ink) => current == _SendScope.recent ? LunaGlyph.check(color: ink) : LunaGlyph.context(color: ink)),
      if (controller.canIncludeSavedContext)
        (_SendScope.savedContext, '本轮带入相关记录', (ink) => current == _SendScope.savedContext ? LunaGlyph.check(color: ink) : LunaGlyph.context(color: ink)),
      ], title: '会话可连续进行。默认只发送新消息；要带入旧内容，请另行选择并确认。');
    if (!_canInteract || choice == null || !identical(controller, _controller) ||
        foregroundEpoch != _foregroundEpoch || epoch != controller.confirmationEpoch ||
        controller.busy) {
      return;
    }
    if (choice == _SendScope.continuousRecent) {
      if (current == _SendScope.continuousRecent) {
        setState(_resetScope);
        return;
      }
      final disclosure = controller.recentSessionDisclosure();
      if (disclosure == null) {
        showLunaToast(chrome, '没有可授权的两轮近期对话；未改变发送范围', isError: true);
        return;
      }
      final approved = await _confirmRecentSessionGrant(chrome, controller, disclosure,
          epoch: epoch, foregroundEpoch: foregroundEpoch);
      if (!approved || !_canInteract || !identical(controller, _controller) ||
          epoch != controller.confirmationEpoch || foregroundEpoch != _foregroundEpoch) {
        controller.discardRecentSessionDisclosure(disclosure);
        return;
      }
      // Consume the exact object that was rendered and approved. Reissuing a
      // disclosure here changes its identity and can invalidate this grant.
      final grant = controller.grantRecentSession(disclosure);
      if (grant == null) {
        controller.discardRecentSessionDisclosure(disclosure);
        showLunaToast(chrome, '近期对话已变化；请重新预览并确认', isError: true);
        return;
      }
      setState(() {
        _invalidateRetry();
        _scope = _SendScope.continuousRecent;
        _scopeEpoch = epoch;
        _scopeRecentEpoch = controller.recentContextEpoch;
        _recentSessionGrant = grant;
      });
      return;
    }
    setState(() {
      _resetScope();
      _scope = choice;
      _scopeEpoch = epoch;
    });
  }

  Future<bool> _confirmRecentSessionGrant(BuildContext chrome,
      PerlicaPocketController controller, PocketRecentSessionDisclosure disclosure,
      {required String epoch, required int foregroundEpoch}) async {
    // This callback runs while the consent route is on top, so `_canInteract`
    // is intentionally not used here (it requires the chat page route to be
    // current).  The popup's own route and button guard the final action; the
    // checks below only bind the disclosure to this still-live owner.
    bool current() => mounted && !_stoppedOnPop && _foreground &&
        identical(controller, _controller) && controller.ready && !controller.busy &&
        controller.confirmationEpoch == epoch && foregroundEpoch == _foregroundEpoch &&
        controller.recentSessionDisclosureIsCurrent(disclosure);
    final lines = <String>[
      '此设置只在本会话内。标准文字消息自动带入最近十分钟内最多两轮已保存的普通文字，下方是当前内容。',
      '不带图片、贴纸、录音、引用或长期历史。每条模型外发仍要单独确认。',
      '来源撤回或被更正、关闭历史/回忆、结束本会话或切后台会使授权失效。',
      '可能增加费用；供应商可能留存请求。',
      for (final row in disclosure.rows) '\n${row['role'] == 'user' ? '你' : '小佩'}：\n${row['text']}',
    ];
    final result = await _popup<bool>(chrome,
      title: '授权本会话接续近期对话？',
      content: (_) => SingleChildScrollView(child: Text(lines.join('\n'))),
      actions: (dialog) => [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
        FilledButton(onPressed: () {
          if (ModalRoute.of(dialog)?.isCurrent != true) return;
          Navigator.pop(dialog, current());
        }, child: const Text('仅本会话允许')),
      ],
    );
    return result == true && current();
  }

  Future<bool> _send(BuildContext chrome, LunaOutgoingMessage message, {
    PocketVoiceClip? voiceClip,
    _FailedTextDraft? expectedRetry,
  }) async {
    if (_capturingPocketPhoto) return false;
    final controller = _controller;
    final photo = voiceClip == null ? _draftPhoto : null;
    final quote = voiceClip == null ? _draftQuote : null;
    final text = message.text.trim().isEmpty && photo != null
        ? '请说明这张图片的内容。' : message.text.trim();
    final epoch = controller.confirmationEpoch;
    if (!_canInteract || controller.busy || _waiting != null || _confirmingRetry != null || epoch == null ||
        text.isEmpty || message.photos.isNotEmpty ||
        message.replyToMessageId != quote?.messageId || (quote != null && photo != null)) {
      return false;
    }
    if (quote != null && !_controller.validQuote(quote)) {
      showLunaToast(chrome, '引用已失效，请移除或重新引用；未发送', isError: true);
      return false;
    }
    final scope = _effectiveScope;
    final retryEligible = voiceClip == null && photo == null && quote == null &&
        (scope == _SendScope.current || scope == _SendScope.once);
    final availableRetry = _readyRetry;
    final retry = retryEligible && availableRetry?.text == text ? availableRetry : null;
    if (expectedRetry != null && !identical(expectedRetry, retry)) return false;
    // A stale scope must not silently become a broader normal, saved turn.
    if (_scope == _SendScope.savedContext &&
        (_scopeEpoch != epoch || !controller.canIncludeSavedContext)) {
      showLunaToast(chrome, '相关记录权限已变化，请重新选择范围', isError: true);
      return false;
    }
    if (scope != _scope) {
      setState(_resetScope);
      showLunaToast(chrome, '发送权限已变化，请重新选择范围', isError: true);
      return false;
    }
    final foregroundEpoch = _foregroundEpoch;
    final draftRevision = _draftRevision;
    final voiceMode = scope == _SendScope.voiceReply;
    final stickerMode = scope == _SendScope.stickerReply;
    if ((voiceMode || stickerMode) && (voiceClip != null || photo != null || quote != null ||
        controller.admissionFor(text) != PocketAdmission.ordinary || pocketHasMemoryRefusal(text) ||
        (voiceMode && !PocketVoiceReplyCoordinator.isSafeText(text)))) {
      showLunaToast(chrome, '本次语音/表情回复只支持直接、无历史的普通文字消息', isError: true);
      return false;
    }
    _voiceReply.revoke();
    final identity = Object();
    _voiceSendIdentity = identity;
    final voiceScope = PocketVoiceReplyScope(session: controller, epoch: epoch, send: identity);
    final offer = voiceMode ? _voiceReply.prepare(voiceScope,
      route: ModalRoute.of(context),
      confirmationIsValid: () => mounted && _foreground && identical(controller, _controller) &&
          foregroundEpoch == _foregroundEpoch && draftRevision == _draftRevision &&
          controller.confirmationEpoch == epoch,
    ) : null;
    if (voiceMode && offer == null) {
      showLunaToast(chrome, '语音合成目前不可用；可另选文字发送范围', isError: true);
      return false;
    }
    final stickers = stickerMode ? pocketBuiltInReplyStickers : null;
    final once = quote != null || photo != null || voiceMode || stickerMode || scope == _SendScope.once;
    final withHistory = quote == null && photo == null && voiceClip == null && scope == _SendScope.savedContext;
    if (scope == _SendScope.savedContext && !withHistory) {
      showLunaToast(chrome, '带入相关记录只支持普通文字，请重新选择发送范围', isError: true);
      return false;
    }
    final savedPreview = withHistory ? controller.savedContextPreview(text) : null;
    if (withHistory && (savedPreview == null || savedPreview.rows.isEmpty)) {
      showLunaToast(chrome, '没有可带入的相关记录；未发送，草稿保留', isError: true);
      return false;
    }
    final contextChangeSerial = _controllerChangeSerial;
    bool savedStillCurrent() => mounted && _foreground && !_stoppedOnPop &&
        identical(controller, _controller) && foregroundEpoch == _foregroundEpoch &&
        epoch == controller.confirmationEpoch && contextChangeSerial == _controllerChangeSerial &&
        draftRevision == _draftRevision && _composer.text.trim() == text &&
        _scope == _SendScope.savedContext && _scopeEpoch == epoch &&
        _draftPhoto == null && _draftQuote == null && controller.canIncludeSavedContext;
    final recentDisclosure = quote == null && photo == null && voiceClip == null &&
            scope == _SendScope.recent
        ? controller.recentContextDisclosure(text)
        : null;
    final sessionGrant = scope == _SendScope.continuousRecent ? _recentSessionGrant : null;
    final sessionSendEpoch = scope == _SendScope.continuousRecent
        ? controller.recentContextEpoch : null;
    if (scope == _SendScope.continuousRecent &&
        (sessionGrant == null || !controller.recentSessionGrantIsCurrent(sessionGrant))) {
      setState(_resetScope);
      showLunaToast(chrome, '连续近期授权已失效；当前消息未发送，请重新授权', isError: true);
      return false;
    }
    final sessionQuestionRows = sessionGrant != null && !once && voiceClip == null
        ? controller.recentSessionQuestionRows(sessionGrant, text)
        : const <Map<String, String>>[];
    if (scope == _SendScope.continuousRecent && sessionQuestionRows.isEmpty) {
      showLunaToast(chrome, '这条消息无法带入近期内容；未发送，可重新选择范围', isError: true);
      return false;
    }
    if (scope == _SendScope.recent &&
        (recentDisclosure == null || recentDisclosure.rows.isEmpty)) {
      setState(_resetScope);
      showLunaToast(chrome, '近期上下文不可用或已变化；未发送，请重新选择范围', isError: true);
      return false;
    }
    final recent = recentDisclosure?.rows.map((row) => row['text']!).toList(growable: false);
    final recentEpoch = recent == null ? null : controller.recentContextEpoch;
    if (scope == _SendScope.continuousRecent &&
        (_scopeRecentEpoch == null || _scopeRecentEpoch != controller.recentContextEpoch)) {
      setState(_resetScope);
      showLunaToast(chrome, '连续近期授权已变化；请重新选择并确认', isError: true);
      return false;
    }
    if (scope == _SendScope.recent && recentDisclosure != null &&
        (recentDisclosure.question != text || recentEpoch != controller.recentContextEpoch ||
         !controller.canIncludeRecentContext || controller.busy ||
          _scope != scope || _scopeEpoch != epoch ||
         draftRevision != _draftRevision || _composer.text.trim() != text)) {
      controller.discardRecentContextDisclosure(recentDisclosure);
      setState(_resetScope);
      showLunaToast(chrome, '近期上下文已变化；请重新选择并预览', isError: true);
      return false;
    }
    if (recent != null && scope != _SendScope.continuousRecent && recent.isEmpty) {
      controller.discardRecentContextDisclosure(recentDisclosure!);
      setState(_resetScope);
      showLunaToast(chrome, '没有可随本次发送的近期内容，请重新选择范围', isError: true);
      return false;
    }
    final predictedArchiveBytes = !once
        ? controller.previewArchiveTurnBytes(user: text, assistant: '…')
        : null;
    final archivePressure = predictedArchiveBytes != null &&
        PerlicaPocketController.archiveBytesNearLimit(
          predictedArchiveBytes, controller.archiveLimitBytes,
        );
    final needsConfirmation = retry != null || once || withHistory ||
        scope == _SendScope.continuousRecent ||
        recent != null ||
        voiceClip != null || controller.needsConfirmation || archivePressure;
    final sessionGrantStillCurrent = scope == _SendScope.continuousRecent
        ? () => mounted && !_stoppedOnPop && !_controllerSwapPending && _foreground &&
            identical(controller, _controller) &&
            foregroundEpoch == _foregroundEpoch && draftRevision == _draftRevision &&
            _composer.text.trim() == text && _scope == _SendScope.continuousRecent &&
            identical(_recentSessionGrant, sessionGrant) &&
             controller.confirmationEpoch == epoch && !controller.busy &&
             _draftPhoto == null && _draftQuote == null &&
             controller.recentSessionGrantIsCurrent(sessionGrant!)
        : null;
    // Keep the recent scope live for the whole dialog; its currentness closure
    // must not observe a pre-confirmation reset. Reset after the dialog settles
    // (including cancel), before the controller crosses the provider bridge.
    if (needsConfirmation) {
      if (voiceClip == null && quote == null) closeComposer();
      bool approved = false;
      if (retry != null) _confirmingRetry = retry;
      try {
        approved = await _confirmExternal(
          chrome,
          controller: controller,
          text: text,
          once: once,
          includeContext: withHistory,
          savedContext: savedPreview,
          isCurrent: retry != null ? () => _retryStillCurrent(retry) &&
              !controller.busy && identical(_confirmingRetry, retry)
              : withHistory ? savedStillCurrent
               : recent != null ? () => mounted && _foreground && !_stoppedOnPop &&
                   !_controllerSwapPending && identical(controller, _controller) &&
                  foregroundEpoch == _foregroundEpoch && epoch == controller.confirmationEpoch &&
                  recentEpoch == controller.recentContextEpoch && draftRevision == _draftRevision &&
                   _composer.text.trim() == text && _scope == scope &&
                  _draftPhoto == null && _draftQuote == null &&
                  recentDisclosure != null &&
                  controller.recentDisclosureStillCurrent(recentDisclosure, text)
              : sessionGrantStillCurrent,
           recent: recent,
           recentDisclosure: recentDisclosure,
           recentSessionQuestionRows: sessionQuestionRows,
          isVoice: voiceClip != null,
          photo: photo,
          quote: quote,
          voiceOffer: offer,
          replyStickers: stickers,
          isRetry: retry != null,
          archivePressure: archivePressure,
          predictedArchiveBytes: predictedArchiveBytes,
          scope: scope,
        );
      } finally {
        if (identical(_confirmingRetry, retry)) _confirmingRetry = null;
        if (savedPreview != null && (!approved || !_canInteract || !savedStillCurrent())) {
          controller.discardSavedContextPreview(savedPreview);
        }
      }
      if (recentDisclosure != null &&
          (!approved || !_canInteract || !identical(controller, _controller) ||
           recentEpoch != controller.recentContextEpoch)) {
        controller.discardRecentContextDisclosure(recentDisclosure);
      }
        if (scope == _SendScope.recent &&
            !approved && _scope == scope) {
        setState(_resetScope);
      }
      if (!approved || !_canInteract || !chrome.mounted ||
          !identical(controller, _controller) || foregroundEpoch != _foregroundEpoch) {
        if (offer != null) _voiceReply.abandon(offer);
        return false;
      }
      if (epoch != controller.confirmationEpoch || draftRevision != _draftRevision ||
          (quote != null && !controller.validQuote(quote)) ||
          sessionGrantStillCurrent?.call() == false ||
          (photo != null && !identical(photo, _draftPhoto)) ||
          (quote != null && !identical(quote, _draftQuote)) ||
          (withHistory && !savedStillCurrent()) ||
          (retry != null && !_retryStillCurrent(retry))) {
        if (offer != null) _voiceReply.abandon(offer);
        showLunaToast(chrome, '草稿或权限已变化，请重新确认', isError: true);
        return false;
      }
    }
    if (scope == _SendScope.recent && _scope == scope) {
      setState(_resetScope);
    }
    String? acceptedId;
    final permit = offer == null ? null : _voiceReply.authorize(offer,
      explicitlyApproved: true,
      isCurrent: () => _canInteract && identical(_controller, controller) &&
          identical(_voiceSendIdentity, identity) && foregroundEpoch == _foregroundEpoch &&
          (acceptedId == null || controller.turns.any((row) => row.id == acceptedId)),
    );
    if (offer != null && permit == null) {
      showLunaToast(chrome, '语音授权已变化，未发送；请重新确认', isError: true);
      return false;
    }
    // Consume the notice before issuing this attempt. It carries no grant;
    // another explicit retry can only be offered on another actual ambiguity.
    if (_failedDraft != null) setState(_invalidateRetry);
    final retryGeneration = _retryGeneration;
    String? unconfirmedEpoch;
    final retryProvider = controller.provider;
    final retryModel = controller.model;
    final retryEndpoint = controller.endpoint;
    final quoteViewEpoch = _sentQuoteViewEpoch;
    final sendScopeEpoch = _scopeEpoch;
    PocketSentQuoteLink? acceptedQuote;
    final reply = controller.send(
      text,
      once: once,
      includeContext: withHistory,
      confirmedSavedContext: savedPreview,
      confirmedRecentContext: recent,
      confirmedRecentContextEpoch: recentEpoch,
      confirmedRecentPreview: scope == _SendScope.recent ? recentDisclosure : null,
      recentSessionGrant: sessionGrant,
      voiceClip: voiceClip,
      photo: photo,
      confirmedPhoto: photo,
      quote: quote,
      confirmedQuote: quote,
      onAcceptedQuote: quote == null ? null : (link) { acceptedQuote = link; },
      replyStickers: stickers,
      confirmedReplyStickers: stickers,
      onAcceptedTextReply: permit == null ? null : (id, reply) {
        acceptedId = id;
        unawaited(_voiceReply.reply(permit, scope: voiceScope, text: reply));
      },
      onUnconfirmedTextRequest: retryEligible ? () {
        unconfirmedEpoch = controller.confirmationEpoch;
      } : null,
      confirmExternal: needsConfirmation,
      externalEpoch: epoch,
      confirmedText: needsConfirmation ? text : null,
    );
    // `busy` alone also includes settings probes and local archive writes.
    // Only a send that actually enters the controller's request state gets a
    // visible cancel control; do not offer cancellation on a blocked input.
    final waiting = controller.waitingForReply ? _PendingSend() : null;
    if (waiting != null) setState(() => _waiting = waiting);
    final ok = await (waiting == null
        ? reply
        : Future.any<bool>([reply, waiting.cancel.future]));
    if (!mounted || !identical(controller, _controller) ||
        foregroundEpoch != _foregroundEpoch ||
        (waiting != null && !identical(_waiting, waiting))) {
      if (acceptedQuote case final link?) controller.discardSentQuoteLink(link);
      return false;
    }
    if (waiting != null) setState(() => _waiting = null);
    if (ok) {
      _invalidateRetry();
      final link = acceptedQuote;
      if (link != null && _canInteract && _quoteRoute?.isCurrent != false &&
          quoteViewEpoch == _sentQuoteViewEpoch &&
          controller.sentQuoteLinkIsCurrent(link)) {
        setState(() {
          _sentQuoteLinks[link.replyMessageId] = link;
          _feedQuoteAnchor = link.replyMessageId;
          if (_sentQuoteLinks.length > _maxSentQuoteLinks) {
            final evicted = _sentQuoteLinks.remove(_sentQuoteLinks.keys.first)!;
            controller.discardSentQuoteLink(evicted);
          }
          _pruneSentQuoteLinks();
        });
      } else if (link != null) {
        controller.discardSentQuoteLink(link);
      }
      if (scope == _SendScope.continuousRecent) {
        if (sessionSendEpoch != null && controller.recentContextEpoch == sessionSendEpoch + 1 &&
            controller.recentSessionGrantIsCurrent(sessionGrant!)) {
          setState(() => _scopeRecentEpoch = controller.recentContextEpoch);
        } else {
          setState(_resetScope);
        }
      }
      if ((once || withHistory) && _scope == scope && _scopeEpoch == sendScopeEpoch) {
        setState(_resetScope);
      }
      // Acknowledge only the text and objects included in this send. A late
      // reply must not consume an edit or an independently selected attachment.
      final samePhoto = identical(photo, _draftPhoto);
      final sameQuote = identical(quote, _draftQuote);
      if ((photo != null && samePhoto) || (quote != null && sameQuote)) {
        setState(() {
          if (photo != null && samePhoto) _draftPhoto = null;
          if (quote != null && sameQuote) _draftQuote = null;
        });
      }
       if (voiceClip == null && draftRevision == _draftRevision && samePhoto && sameQuote) {
        _composer.clear();
      }
    } else if (_canInteract && chrome.mounted) {
      _voiceReply.discard(permit);
      final failedEpoch = unconfirmedEpoch;
      if (failedEpoch != null && !controller.busy &&
          failedEpoch == controller.confirmationEpoch && retryGeneration == _retryGeneration &&
          draftRevision == _draftRevision && _composer.text.trim() == text &&
          _scope == scope && _draftPhoto == null && _draftQuote == null &&
          retryProvider == controller.provider && retryModel == controller.model &&
          retryEndpoint == controller.endpoint) {
        setState(() => _failedDraft = _FailedTextDraft(
          controller: controller,
          epoch: failedEpoch,
          foregroundEpoch: foregroundEpoch,
          draftRevision: draftRevision,
          scope: scope,
          text: text,
        ));
      }
      showLunaToast(chrome, controller.status, isError: true);
    }
    if (recentDisclosure != null &&
        (!ok || !_canInteract || !identical(controller, _controller) ||
         recentEpoch != controller.recentContextEpoch)) {
      controller.discardRecentContextDisclosure(recentDisclosure);
    }
    return ok;
  }

  void _finishWaiting() {
    _invalidateRetry();
    final waiting = _waiting;
    _waiting = null;
    if (waiting != null) waiting.cancel.complete(false);
  }

  void _cancelReply({required bool announce, BuildContext? chrome}) {
    if (_waiting == null) return;
    _voiceReply.revoke();
    setState(_finishWaiting);
    // stop invalidates the request generation before any late reply can commit.
    unawaited(_controller.stop());
    if (announce && chrome != null) {
      showLunaToast(chrome, '已停止等待，草稿保留');
    }
  }

  Future<bool> _confirmExternal(
    BuildContext chrome, {
    required PerlicaPocketController controller,
    required String text,
    required bool once,
    required bool includeContext,
    PocketSavedContextPreview? savedContext,
    bool Function()? isCurrent,
    List<String>? recent,
    PocketRecentContextPreview? recentDisclosure,
    List<Map<String, String>> recentSessionQuestionRows = const <Map<String, String>>[],
    bool isVoice = false,
    PocketPhoto? photo,
    PocketQuote? quote,
    PocketVoiceReplyOffer? voiceOffer,
    PocketReplyStickerBundle? replyStickers,
    bool isRetry = false,
    bool archivePressure = false,
    int? predictedArchiveBytes,
    _SendScope scope = _SendScope.current,
  }) async {
    final title = isRetry ? '确认重试这条消息？' : quote != null ? '确认发送这段引用？' : photo != null ? '发送这张图和文字？' : once ? '仅本次外发确认' : isVoice ? '将转写发给小佩？'
        : includeContext || recent != null || scope == _SendScope.continuousRecent
            ? '确认外发范围' : '首次外发确认';
    final details = <String>[
      if (isRetry) '请求结果可能未确认，重试可能重复处理或计费',
      if (archivePressure)
        '${predictedArchiveBytes! > controller.archiveLimitBytes ? '本轮预估存档已超过上限' : '本机档案接近上限'}（序列化估算约 ${(predictedArchiveBytes / 1024).ceil()} KiB / ${(controller.archiveLimitBytes / 1024).floor()} KiB）。请求仍会按下方范围发送；收到回复后可能只临时显示，不会覆盖已有历史。',
      '服务商：${controller.provider}',
      '模型：${controller.model}',
      '地址：${controller.endpoint}',
      '会发送下方消息及小佩角色说明。',
      if (voiceOffer != null) '本次额外授权语音合成：\n${voiceOffer.disclosure}',
      if (replyStickers != null) '允许模型从这三张内置静态表情的名称中选择：微笑、加油、点头。只发名称规则，不发送任何表情图片或你的表情库。仅本轮显示，不保存。',
      if (photo != null) '另附下方这 1 张重编码图片。不会发送文件名、原图元数据或旧记录。',
      if (isVoice) '这里只将转写文字发给小佩文本模型，不发送录音。',
      if (quote != null)
        '本轮仅另附下面明确选择的引用片段，其他旧记录不发送。含引用的本轮回复不保存、不纳入学习。'
      else if (once)
        '本轮不保存，不带入记录。'
       else if (includeContext)
         '本轮仅发送下方逐条列出的相关历史；不发送其他记录。'
        else if (recent != null || scope == _SendScope.continuousRecent)
          scope == _SendScope.continuousRecent
            ? '本次请求会带入下方列出的近期普通文字（最多两轮）。不含附件或其他长期历史；本次请求仍须单独确认。回复成功存档后窗口才更新；来源被撤回或更正、权限变化或离开会话会使授权失效。'
            : '近期内容仅带入本次请求：只发送下方列出的最多两轮普通文字，不含附件和其他长期记录。'
      else
        '不会发送旧记录。',
      if (!once && controller.historyEnabled) '本轮按本机历史设置保存。',
      '服务商可能留存数据并按用量计费。',
    ];
    return await _popup<bool>(
      chrome,
      title: title,
      content: (context) => ListenableBuilder(
        listenable: Listenable.merge(isCurrent == null ? const [] : [controller, _composer, _initiativeView]),
        builder: (context, _) {
          if (isCurrent != null && !isCurrent()) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted && ModalRoute.of(context)?.isCurrent == true) {
                Navigator.pop(context, false);
              }
            });
            return const Text('权限或草稿已变化；未发送');
          }
          return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(details.join('\n')),
          const SizedBox(height: 10),
          const Text('本次消息', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(text),
          if (quote != null) ...[
            const SizedBox(height: 10),
            const Text('本次引用', style: TextStyle(fontWeight: FontWeight.w600)),
            Text(quote.previewText),
          ],
          if (savedContext != null) ...[
            const SizedBox(height: 10),
            Text('本轮带入的相关记录（${savedContext.rows.length} 条，${savedContext.contextBytes} 字节）',
              style: const TextStyle(fontWeight: FontWeight.w600)),
            for (final (index, row) in savedContext.rows.indexed) ...[
              const SizedBox(height: 8),
              Text('记录 ${index + 1} · ${row['role']}',
                style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(row['text'] ?? ''),
            ],
          ],
          if (photo != null) PocketPhotoAttachmentPreview(photo: photo, onCancel: null),
          if (scope == _SendScope.continuousRecent && recentSessionQuestionRows.isNotEmpty)
            for (final (index, item) in recentSessionQuestionRows.indexed) ...[
              const SizedBox(height: 10),
              Text('近期内容 ${index + 1} · ${item['role'] == 'user' ? '你' : '小佩'}',
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(item['text'] ?? ''),
            ],
          if (recent != null) for (final (index, item) in recent.indexed) ...[
         const SizedBox(height: 10),
         Text('近期内容 ${index + 1} · ${recentDisclosure?.rows[index]['role'] ?? '上下文'}',
           style: const TextStyle(fontWeight: FontWeight.w600)),
         Text(item),
          ],
        ],
          );
        },
      ),
      actions: (context) => [
        TextButton(
          key: PocketChat.cancelExternalKey,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消外发'),
        ),
        FilledButton(
          key: PocketChat.confirmExternalKey,
          onPressed: () {
            if (ModalRoute.of(context)?.isCurrent != true) return;
            if (isCurrent != null && !isCurrent()) {
              Navigator.pop(context, false);
              return;
            }
            Navigator.pop(context, true);
          },
        child: Text(isRetry ? '确认重试' : voiceOffer != null ? '同意文字外发和本次语音' :
            replyStickers != null ? '确认外发并允许内置表情' :
            scope == _SendScope.continuousRecent ? '确认本次外发' : '确认外发'),
        ),
      ],
    ) == true;
  }

  Future<T?> _popup<T>(
    BuildContext chrome, {
    required String title,
    required WidgetBuilder content,
    required List<Widget> Function(BuildContext) actions,
  }) => showLunaGlassPopup<T>(
    chrome,
    builder: (context) {
      final scheme = prism.Theme.of(context).colorScheme;
      return Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        constraints: const BoxConstraints(maxWidth: 378),
        child: LunaSurface(
          level: prism.SurfaceLevel.floatingOf(scheme),
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
          overlayStyle: LiquidGlassOverlayStyle.frosted,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                child: Text(title, style: Theme.of(context).textTheme.titleMedium),
              ),
              const SizedBox(height: 8),
              Flexible(child: SingleChildScrollView(child: content(context))),
              const SizedBox(height: 8),
              Wrap(alignment: WrapAlignment.end, spacing: 8, children: actions(context)),
            ],
          ),
        ),
      );
    },
  );

  Future<void> _showMore(BuildContext chrome) async {
    if (!_canInteract || _waiting != null) return;
    closeComposer();
    final hasTurns = _controller.turns.isNotEmpty;
    final action = await showLunaChoices<_ChatAction>(chrome, [
      if (hasTurns) ...[
        (_ChatAction.search, '搜索会话', (ink) => LunaGlyph.search(color: ink)),
        (_ChatAction.withdraw, '撤回回合', (ink) => LunaGlyph.trash(color: ink)),
        (_ChatAction.helpful, '反馈：有帮助', (ink) => LunaGlyph.check(color: ink)),
        (_ChatAction.notHelpful, '反馈：需要改进', (ink) => LunaGlyph.rename(color: ink)),
      ],
      (_ChatAction.initiative, '查看主动建议', (ink) => LunaGlyph.sparkleStar(color: ink)),
      (_ChatAction.localReminder, '本机提醒', (ink) => LunaGlyph.sparkleStar(color: ink)),
      if (_readAloud.busy || _voiceReply.busy)
        (_ChatAction.stopReading, '停止朗读', (ink) => LunaGlyph.close(color: ink)),
      (_ChatAction.saveDraft, '保留文字草稿', (ink) => LunaGlyph.download(size: 18, color: ink)),
      (_ChatAction.restoreDraft, '恢复已保留草稿', (ink) => LunaGlyph.download(size: 18, color: ink)),
      (_ChatAction.deleteDraft, '删除已保留草稿', (ink) => LunaGlyph.trash(size: 18, color: ink)),
      (_ChatAction.topic, '新话题', (ink) => LunaGlyph.newChat(color: ink)),
      (_ChatAction.computer, '旧电脑 V3 入口', (ink) => LunaGlyph.protocol(color: ink)),
      if (hasTurns || _controller.historyEnabled)
        (_ChatAction.clear, '清空本机历史', (ink) => LunaGlyph.trash(color: ink)),
    ], title: '小佩');
    if (!_canInteract || !chrome.mounted || action == null) return;
    switch (action) {
      case _ChatAction.search:
        setState(() => _searching = true);
        _searchFocus.requestFocus();
      case _ChatAction.withdraw:
        await _modifyTurn(chrome);
      case _ChatAction.helpful:
        await _modifyTurn(chrome, feedback: 'helpful');
      case _ChatAction.notHelpful:
        await _modifyTurn(chrome, feedback: 'not_helpful');
      case _ChatAction.initiative:
        await _showInitiative(chrome);
      case _ChatAction.localReminder:
        await Navigator.of(context).push<void>(
          LunaGlassPageRoute<void>(builder: (_) => const PocketLocalReminderScreen()),
        );
        if (_canInteract) await _refreshReminder();
      case _ChatAction.stopReading:
        _readAloud.stop();
        _voiceReply.stop();
      case _ChatAction.saveDraft:
        await _runDraftAction(() => _savePrivateDraft(chrome));
      case _ChatAction.restoreDraft:
        await _runDraftAction(() => _restorePrivateDraft(chrome));
      case _ChatAction.deleteDraft:
        await _runDraftAction(() => _deletePrivateDraft(chrome));
      case _ChatAction.topic:
        setState(_invalidateRetry);
        await _controller.newTopic();
        if (_canInteract && chrome.mounted) showLunaToast(chrome, _controller.status);
      case _ChatAction.computer:
        await _openLegacyComputer(chrome);
      case _ChatAction.clear:
        await _clearHistory(chrome);
    }
  }

  Future<void> _modifyTurn(BuildContext chrome, {String? feedback}) async {
    final controller = _controller;
    final turns = controller.turns;
    final epoch = controller.confirmationEpoch;
    if (turns.isEmpty) return;
    final id = await _popup<String>(
      chrome,
      title: feedback == null ? '选择要撤回的回合' : '选择要反馈的回合',
      content: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (feedback == null) const Text('撤回后不再用于本机联想；服务商已收到的内容无法收回。'),
          for (final (index, turn) in turns.indexed.toList().reversed)
            LunaSettingsRow(
              title: '第 ${index + 1} 轮',
              subtitle: turn.user.replaceAll('\n', ' '),
              icon: (ink) => LunaGlyph.bubble(color: ink),
              showChevron: false,
              onTap: () => Navigator.pop(context, turn.id),
            ),
        ],
      ),
      actions: (context) => [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ],
    );
    if (!_canInteract || !chrome.mounted || id == null ||
        !identical(controller, _controller) || controller.confirmationEpoch != epoch ||
        !controller.turns.any((turn) => turn.id == id)) {
      return;
    }
    if (feedback == null) {
      await controller.withdraw(id);
    } else {
      controller.feedback(id, feedback);
      await controller.pendingWrites;
    }
    if (_canInteract && chrome.mounted) showLunaToast(chrome, controller.status);
  }

  Future<void> _clearHistory(BuildContext chrome) async {
    final controller = _controller;
    final confirmed = await showLunaDestructiveConfirmation(
      chrome,
      title: '清空小佩历史？',
      message: '仅清除小佩手机会话的本机历史，不影响 Luna 其他角色，也不删除单独加密保留的输入草稿；如需删除，请在「更多」中另行确认。',
      confirmLabel: '清空',
    );
    if (confirmed && _canInteract && identical(controller, _controller)) {
      setState(_invalidateRetry);
      await controller.clearHistory();
      if (_canInteract && chrome.mounted) showLunaToast(chrome, controller.status);
    }
  }

  Future<void> _showInitiative(BuildContext chrome) async {
    final controller = _controller;
    final displayed = _presentedInitiative;
    // Once a displayed candidate is invalidated, discard that cache before
    // resolving again.  This lets a genuinely new safe source be opened while
    // guaranteeing that the revoked/expired body itself cannot come back.
    final displayedInvalid = displayed != null && _initiativeInvalidated != null &&
        _sameInitiative(_initiativeInvalidated!, displayed);
    final candidate = displayed == null || displayedInvalid
        ? controller.initiativeCandidate
        : displayed;
    if (candidate == null || (_initiativeInvalidated != null &&
        _sameInitiative(_initiativeInvalidated!, candidate))) {
      showLunaToast(chrome, '暂无主动建议');
      return;
    }
    // Keep the exact candidate bound while the review route is alive so a
    // controller notification (disable, withdraw, scope/epoch rotation) can
    // synchronously invalidate it instead of allowing a later refresh to
    // resurrect the old body.
    if (!identical(_presentedInitiative, candidate)) {
      _presentedInitiative = candidate;
      _initiativeView.notifyListeners();
      if (mounted) setState(() {});
    }
    // The candidate is only a local opaque handle.  Resolve its review again
    // immediately before rendering and on every controller notification;
    // never render the cached candidate text as if it were still current.
    final epoch = _foregroundEpoch;
    final owner = controller;
    final displayToken = ++_initiativeDisplayToken;
    _initiativeLifetime?.cancel();
    _initiativeLifetime = Timer(const Duration(seconds: 60), () {
      if (displayToken != _initiativeDisplayToken) return;
      _initiativeInvalidated = candidate;
      _initiativeView.notifyListeners();
    });
    bool live([BuildContext? dialogContext]) => mounted && _foreground && !_stoppedOnPop &&
        epoch == _foregroundEpoch && identical(owner, _controller) &&
        (dialogContext == null || ModalRoute.of(dialogContext)?.isCurrent == true) &&
        displayToken == _initiativeDisplayToken &&
        !(_initiativeInvalidated != null && _sameInitiative(_initiativeInvalidated!, candidate));
    final listenable = Listenable.merge(<Listenable>[owner, _initiativeView]);
    await _popup<void>(
      chrome,
      title: '本机主动建议',
      content: (dialogContext) => ListenableBuilder(
        listenable: listenable,
        builder: (context, _) {
          final review = live(dialogContext) ? owner.reviewInitiative(candidate) : null;
          if (review == null) {
            return const Text('暂无建议\n\n这条本机建议已失效、被撤回或当前不可见。');
          }
          final localAt = DateTime.fromMillisecondsSinceEpoch(review.at).toLocal();
          String two(int value) => value.toString().padLeft(2, '0');
          final time = '${localAt.year}-${two(localAt.month)}-${two(localAt.day)} '
              '${two(localAt.hour)}:${two(localAt.minute)}';
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(review.title, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              const Text('固定本机建议（非模型生成）'),
              const SizedBox(height: 4),
              Text(review.prompt),
              const SizedBox(height: 10),
              const Text('安全来源片段（本机限定）', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(review.sourceText),
              const SizedBox(height: 4),
              Text('记录时间：$time'),
              const SizedBox(height: 10),
              const Text('仅供你查看；未执行任何动作，未联网。'),
            ],
          );
        },
      ),
      actions: (context) => [
        TextButton(
          onPressed: () {
            if (ModalRoute.of(context)?.isCurrent != true || !live(context)) return;
            Navigator.pop(context);
            // This is the existing persistent agenda dismissal only.  It does
            // not mutate the source turn and never invokes a model or action.
            unawaited(owner.dismissInitiative());
            _presentedInitiative = null;
            _initiativeInvalidated = candidate;
            _initiativeLifetime?.cancel();
            _initiativeView.notifyListeners();
            if (mounted) setState(() {});
          },
          child: const Text('不再显示'),
        ),
        OutlinedButton(
          onPressed: () {
            if (ModalRoute.of(context)?.isCurrent != true || !live(context) ||
                owner.reviewInitiative(candidate) == null) return;
            final reviewed = owner.reviewInitiative(candidate);
            if (reviewed == null) return;
            final prompt = '请只根据这条已保存记录，帮我复核下一步是否仍适用：\n${reviewed.sourceText}';
            Navigator.pop(context);
            // This prepares a question from the rechecked source only. It is
            // still an ordinary editable draft; any network request needs the
            // existing one-shot provider disclosure and explicit send button.
            WidgetsBinding.instance.addPostFrameCallback((_) {
               if (!_canInteract || !mounted || !identical(owner, _controller) ||
                   epoch != _foregroundEpoch || !owner.ready) return;
               _invalidateRetry();
               _scope = _SendScope.once;
              _scopeEpoch = owner.confirmationEpoch;
              _composer.value = TextEditingValue(
                text: prompt,
                selection: TextSelection.collapsed(offset: prompt.length),
              );
              _initiativePresented = false;
              _presentedInitiative = null;
              _initiativeLifetime?.cancel();
              _initiativeInvalidated = candidate;
              _initiativeView.notifyListeners();
              focusComposer();
            });
          },
          child: const Text('放入复核问题（只在本地准备）'),
        ),
        FilledButton(
          onPressed: () {
            if (ModalRoute.of(context)?.isCurrent != true) return;
            Navigator.pop(context);
          },
          child: const Text('关闭'),
        ),
      ],
    );
    _initiativeLifetime?.cancel();
  }

  static bool _sameInitiative(PocketInitiativeCandidate a, PocketInitiativeCandidate b) =>
      a.title == b.title && a.text == b.text && a.source == b.source &&
      a.sourceId == b.sourceId && a.controllerToken == b.controllerToken;

  void _offerInitiative(BuildContext chrome) {
    if (_initiativePresented || !_foreground || !_routeCurrent || _searching ||
        composerFocus.hasFocus || _composer.text.trim().isNotEmpty || _waiting != null) {
      return;
    }
    final controller = _controller;
    final candidate = controller.initiativeCandidate;
    // Toast only for a candidate whose source already passes the same strict
    // local review used by the modal; unsafe/expired rows stay silent.
    if (candidate == null || controller.reviewInitiative(candidate) == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_canInteract || !chrome.mounted || !identical(controller, _controller) ||
           _initiativePresented || _searching || composerFocus.hasFocus ||
           _composer.text.trim().isNotEmpty || _waiting != null ||
           controller.reviewInitiative(candidate) == null) {
        return;
      }
      final epoch = _foregroundEpoch;
      setState(() => _initiativePresented = true);
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!_canInteract || !identical(controller, _controller) ||
            _foregroundEpoch != epoch || !identical(_presentedInitiative, candidate)) {
          if (mounted && identical(controller, _controller)) {
            setState(() => _initiativePresented = false);
          }
          return;
        }
        final shown = await controller.initiativeShown(candidate);
        if (!mounted || !_canInteract || !identical(controller, _controller) ||
            _foregroundEpoch != epoch) return;
        if (!shown || controller.reviewInitiative(candidate) == null) {
          setState(() => _initiativePresented = false);
          return;
        }
        setState(() => _presentedInitiative = candidate);
        showLunaToast(chrome, '小佩有一条主动建议');
      });
    });
  }

  void _openSettings() {
    if (!_canInteract || _waiting != null) return;
    setState(_invalidateRetry);
    closeComposer();
    _searchFocus.unfocus();
    final page = widget.settingsPageBuilder;
    final controller = _controller;
    Navigator.of(context).push<void>(
      LunaGlassPageRoute<void>(
        builder: (_) => page?.call() ?? PocketSettings(controller: controller),
      ),
    );
  }

  Future<void> _openLegacyComputer(BuildContext chrome) async {
    final proceed = await _popup<bool>(
      chrome,
      title: '打开电脑 V3 入口？',
      content: (_) => const Text(
        '这是独立的旧电脑会话，不会搬运手机消息或自动连接；本专包没有旧设备绑定。',
      ),
      actions: (context) => [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('继续打开')),
      ],
    );
    if (proceed != true || !_canInteract) return;
    setState(_invalidateRetry);
    await Navigator.of(context).push<void>(
      LunaGlassPageRoute<void>(builder: (_) => const PerlicaScreen()),
    );
  }

  void _closeSearch() {
    _searchFocus.unfocus();
    _search.clear();
    setState(() => _searching = false);
  }

  Widget _scopeControl(BuildContext chrome, {required Key key, required String label, required VoidCallback onTap}) {
    final scheme = prism.Theme.of(chrome).colorScheme;
    return LunaSurface(
      key: key,
      level: prism.SurfaceLevel.floatingOf(scheme),
      borderRadius: 19,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 38),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    );
  }

  Widget _retryNotice(BuildContext chrome, _FailedTextDraft draft) {
    final scheme = prism.Theme.of(chrome).colorScheme;
    return SizedBox(
      height: _retryNoticeHeight,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: LunaSurface(
          level: prism.SurfaceLevel.floatingOf(scheme),
          borderRadius: 19,
          child: Row(
            children: [
              const SizedBox(width: 12),
              const Expanded(
                child: Text('请求结果未确认，草稿保留', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              TextButton(
                key: PocketChat.retryDraftKey,
                onPressed: () => unawaited(_send(
                  chrome, LunaOutgoingMessage(text: draft.text), expectedRetry: draft,
                )),
                child: const Text('重试'),
              ),
              const SizedBox(width: 4),
            ],
          ),
        ),
      ),
    );
  }

  void _updatePocketInputBarHeight() {
    updateInputBarHeight(_composerBodyHeight + (_readyRetry == null ? 0 : _retryNoticeHeight));
  }

  Widget _nativeChat(BuildContext chrome, BoxConstraints constraints) {
    final draftPhoto = _draftPhoto;
    final draftQuote = _draftQuote;
    _offerInitiative(chrome);
    final ink = LunaBackdropStyle.glassForegroundOf(chrome);
    final accent = LunaThemeScope.of(chrome).accentColor;
    final safe = MediaQuery.paddingOf(chrome);
    final top = safe.top + _topVerticalOffset;
    final waiting = _waiting != null;
    final retry = _readyRetry;
    // The feed's bottom clearance must include the added notice as well as
    // the measured input bar. Report after layout, not during this build.
    if ((inputBarVisibleHeight.value - _composerBodyHeight -
        (retry == null ? 0 : _retryNoticeHeight)).abs() > .5) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _updatePocketInputBarHeight();
      });
    }
    final messages = _messages;
    final obscured = _stoppedOnPop || _controllerSwapPending || !_foreground || !_routeCurrent;
    final showReminderRefresh = !obscured && !waiting && !_searching &&
        _reminder != null && _reminderShownThisRoute;
    final headerClearance = 184.0 + (showReminderRefresh ? _topButtonSize + 8 : 0);
    final maxPillWidth = math.max(
      44.0,
      math.min(264.0, constraints.maxWidth - headerClearance),
    );
    return IgnorePointer(
      ignoring: obscured,
      child: ExcludeSemantics(
        excluding: obscured,
        child: Opacity(
          opacity: obscured ? 0 : 1,
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: closeComposer,
                  child: messages.isEmpty
                      ? Center(
                          child: _searching
                              ? const Text('没有匹配的消息')
                              : const SizedBox.shrink(),
                        )
                      : RepaintBoundary(
                          child: LunaChatFeed(
                            conversationId: _searching ? 'perlica-pocket-search' : 'perlica-pocket',
                            messages: messages,
                            characterDisplayName: '小佩',
                            privateReplyPreview: _privateReplyPreview,
                            privateReplyCurrent: _privateReplyCurrent,
                            canReplyTo: (message) => !_controller.busy && _controller.selectQuote(message.id) != null,
                            onReply: _selectReply,
                            onReplySelection: _selectReply,
                            canReadAloud: (message) => _assistantTextSource(message.id) != null,
                            onReadAloud: (id) => unawaited(_readReply(id)),
                            inputBarHeightListenable: inputBarVisibleHeight,
                            drawerHeightListenable: drawerHeight,
                          ),
                        ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LunaKeyboardAwareInputBarSlot(
                  drawerHeight: drawerHeight,
                  panelLayoutHeight: panelLayoutHeight,
                    panel: LunaComposerPanel(
                      drawer: composerDrawer,
                       onAlbum: _controller.ready ? () => _pickPocketPhoto() : null,
                        onCamera: _controller.ready && !_controller.busy
                            ? () => _capturePocketPhoto() : null,
                     onManageStickers: openStickerLibrary,
                     onSticker: (item) => _sendSticker(chrome, item),
                   ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        retry == null ? const SizedBox.shrink() : _retryNotice(chrome, retry),
                        LiquidGlassInputBar(
                    controller: _composer,
                    focusNode: composerFocus,
                     onComposerTap: focusComposer,
                     onClearDraft: _composer.clear,
                         replySource: draftQuote == null ? null : LunaChatMessage(
                         id: draftQuote.messageId,
                         sender: draftQuote.part == PocketQuotePart.user ? LunaMessageSender.user : LunaMessageSender.ai,
                         text: draftQuote.excerpt,
                       ),
                       onCancelReply: () => setState(() => _draftQuote = null),
                        onSubmit: _controller.ready && !_controller.busy && !waiting && !_searching && !_capturingPocketPhoto
                           ? (message) => _send(chrome, message)
                           : null,
                       privateAttachmentPreview: draftPhoto != null
                           ? PocketPhotoAttachmentPreview(photo: draftPhoto, onCancel: () => setState(() => _draftPhoto = null))
                           : null,
                       onMore: _controller.ready && !waiting && !_searching ? toggleMore : null,
                        onVoice: _controller.ready && !_searching && !_capturingPocketPhoto && _draftPhoto == null && _draftQuote == null
                          ? (text, wav) => _sendVoice(chrome, text, wav) : null,
                      beforeVoiceRecognition: _approveRecording,
                      onStickers: !_searching && !waiting && _controller.canSendSticker
                          ? toggleStickers : null,
                     moreOpen: composerDrawer == LunaComposerDrawer.more,
                     stickersOpen: composerDrawer == LunaComposerDrawer.stickers,
                     onVisibleHeightChanged: (height) {
                       _composerBodyHeight = height;
                       _updatePocketInputBarHeight();
                     },
                    closeComposer: closeComposer,
                    fieldLabel: '输入一句话',
                     hideEmptyTrailingButton: !_controller.ready,
                        ),
                      ],
                    ),
                 ),
              ),
              Positioned(
                left: _topHorizontalInset,
                right: _topHorizontalInset,
                top: top,
                child: Row(
                  children: [
                    LiquidGlassCircleButton(
                      size: _topButtonSize,
                      rimIntensity: .72,
                      semanticsLabel: '返回',
                      onTap: () {
                        if (_searching) return _closeSearch();
                        closeComposer();
                        unawaited(Navigator.of(context).maybePop());
                      },
                      child: LunaGlyph.backArrow(color: ink),
                    ),
                    Expanded(
                      child: Center(
                        child: _searching
                            ? Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                child: TextField(
                                  controller: _search,
                                  focusNode: _searchFocus,
                                  decoration: const InputDecoration(
                                    hintText: '搜索会话',
                                    border: InputBorder.none,
                                    isDense: true,
                                  ),
                                ),
                              )
                            : LunaTopStatusLiquidPill(
                                displayName: '小佩',
                                isTyping: waiting,
                                typingText: '小佩正在回复',
                                accentColor: accent,
                                height: _topButtonSize,
                                minWidth: math.min(96.0, maxPillWidth),
                                maxWidth: maxPillWidth,
                                heartEasterEggChance: 0,
                                onTap: waiting ? null : () => _showMore(chrome),
                              ),
                      ),
                    ),
                    if (_searching)
                      LiquidGlassCircleButton(
                        semanticsLabel: '关闭搜索',
                        onTap: _closeSearch,
                        child: LunaGlyph.close(color: ink, size: 20),
                      )
                    else if (!waiting) ...[
                      if (showReminderRefresh) ...[
                        Tooltip(
                          message: '刷新本机提醒状态',
                          excludeFromSemantics: true,
                          child: LiquidGlassCircleButton(
                            key: PocketChat.refreshReminderKey,
                            size: _topButtonSize,
                            semanticsLabel: '刷新本机提醒状态',
                            onTap: _refreshDisplayedReminder,
                            child: LunaGlyph.refresh(color: ink),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      LiquidGlassCircleButton(
                        semanticsLabel: '更多',
                        onTap: () => _showMore(chrome),
                        child: LunaGlyph.menuBars(color: ink),
                      ),
                      const SizedBox(width: 8),
                      LiquidGlassCircleButton(
                        key: PocketChat.settingsKey,
                        size: _topButtonSize,
                        rimIntensity: .72,
                        motion: LiquidButtonMotion.composeJelly,
                        semanticsLabel: '小佩私聊设置',
                        onTap: _openSettings,
                        child: LunaGlyph.settingsGear(color: ink),
                      ),
                    ] else
                      const SizedBox(width: 100),
                  ],
                ),
              ),
              if (!_searching)
                Positioned(
                  top: top + 48,
                  left: _topHorizontalInset,
                  right: _topHorizontalInset,
                  child: Center(
                    child: waiting
                        ? _scopeControl(
                            chrome,
                            key: PocketChat.cancelReplyKey,
                            label: '取消回复',
                            onTap: () => _cancelReply(announce: true, chrome: chrome),
                          )
                        : !_controller.configured
                            ? _scopeControl(
                                chrome,
                                key: PocketChat.configureKey,
                                label: '未配置私聊 API',
                                onTap: _openSettings,
                              )
                            : _controller.ready && !_controller.busy
                                ? _scopeControl(
                                    chrome,
                                    key: PocketChat.sendScopeKey,
                                    label: switch (_effectiveScope) {
                                         _SendScope.current => '标准发送 · 可继续多轮对话',
                                        _SendScope.once => '临时发送',
                                         _SendScope.continuousRecent => '自动近两轮',
                                        _SendScope.voiceReply => '语音回复 · 本轮',
                                        _SendScope.stickerReply => '内置表情 · 本轮',
                                        _SendScope.recent => '接着刚才聊',
                                      _SendScope.savedContext => '带入记录',
                                    },
                                    onTap: () => _chooseSendScope(chrome),
                                  )
                                : const SizedBox.shrink(),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: composerDrawer == LunaComposerDrawer.closed && !_searching,
    onPopInvokedWithResult: (didPop, _) {
         if (didPop) {
    _clearSentQuoteLinks();
    _sentQuoteExpiry?.cancel();
    _sentQuoteExpiry = null;
           _readAloud.revoke(deferPlaybackStop: true);
          _voiceReply.revoke();
        if (!_stoppedOnPop) {
          _stoppedOnPop = true;
          _finishWaiting();
          unawaited(_controller.stop(deferNotification: true));
        }
      } else if (_searching) {
        _closeSearch();
      } else {
        closeComposer();
      }
    },
    child: Scaffold(
      key: PocketChat.screenKey,
      backgroundColor: LunaThemeScope.of(context).chatBackgroundColor,
      resizeToAvoidBottomInset: false,
      body: LunaPageBackdrop(
        isChat: true,
        adaptiveGlass: true,
        child: LayoutBuilder(builder: _nativeChat),
      ),
    ),
  );
}
