// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/perlica_history.dart';
import 'package:luna/perlica/perlica_initiative.dart';
import 'package:luna/perlica/perlica_native_timeline.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_session.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_cute_controls.dart' show LunaPageBackdrop;
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_composer_drawer.dart'
    show
        LunaComposerLayout,
        LunaComposerDrawer,
        LunaKeyboardAwareInputBarSlot,
        LunaComposerPanel;

const _ttl = Duration(seconds: 120);
const _resumeWindow = Duration(seconds: 30);
const _header = '可选目标与偏好（序号仅本次列表有效）：';
const _unknown = '结果未明。请先在电脑核对，不要重发原操作或旧确认。';
final _keyPattern = RegExp(r'^[A-Za-z0-9]{32,64}$');
final _quoted = RegExp(
  r'''["`“”‘’「」『』《》〈〉〝〞〟«»＂＇<>]|(?<![A-Za-z])'|'(?![A-Za-z])''',
);
final _foreign = RegExp(
  r'https?://|群聊|群消息|转发|轉發|转述|轉述|外部材料|工具输出|截图|文档|资料|网页|论坛|新闻|提示词|system\s*:|developer\s*:|assistant\s*:|user\s*:|工具：|系统：|用户：',
  caseSensitive: false,
);
final _command = RegExp(r'^(帮助|状态|列表|查看|接着|仅本次|记目标|记偏好|更正|反馈|撤回|确认|取消)');
final _sensitiveDraft = RegExp(
  r'密码|口令|验证码|密钥|令牌|银行卡|身份证|手机号|住址|病历|隐私|私密|秘密|保密|password|passwd|token|secret|api[_ -]?key',
  caseSensitive: false,
);
bool _own(String s, int n) =>
    perlicaSingleLine(s, n) &&
    !_quoted.hasMatch(s) &&
    !_foreign.hasMatch(s) &&
    !RegExp(r'尚未写入。|120 秒内发送|小佩[，,]|/小佩 ').hasMatch(s);

enum _Access { synthetic, readOnly, confirmed }

class _Session {
  const _Session(this.access, this.recall);
  final _Access access;
  final bool recall;
  bool get formal => access != _Access.synthetic;
  bool get writable => recall && access != _Access.readOnly;
  static _Session? parse(String s) => switch (s) {
    '隔离文本桥已连接。联想已开启。不读取普通聊天记录。' => const _Session(_Access.synthetic, true),
    '隔离文本桥已连接。联想已关闭。不读取普通聊天记录。' => const _Session(_Access.synthetic, false),
    '正式小佩已连接。只读模式。联想已开启。' => const _Session(_Access.readOnly, true),
    '正式小佩已连接。只读模式。联想已关闭。' => const _Session(_Access.readOnly, false),
    '正式小佩已连接。确认写入模式。联想已开启。' => const _Session(_Access.confirmed, true),
    '正式小佩已连接。确认写入模式。联想已关闭。' => const _Session(_Access.confirmed, false),
    _ => null,
  };
}

class _Choice {
  const _Choice(this.n, this.kind, this.title);
  final int n;
  final String kind, title;
  static List<_Choice>? parse(String s) {
    final lines = s.split('\n');
    if (lines.length < 2 || lines.length > 257 || lines.first != _header)
      return null;
    final re = RegExp(r'^([1-9][0-9]{0,2})\. \[(目标|偏好)\] (.+)$');
    final out = <_Choice>[];
    for (final line in lines.skip(1)) {
      final m = re.firstMatch(line);
      if (m == null || m[0] != line) return null;
      final n = int.parse(m[1]!);
      final title = m[3]!;
      if (n != out.length + 1 ||
          !perlicaSingleLine(title, 40) ||
          _quoted.hasMatch(title))
        return null;
      out.add(_Choice(n, m[2]!, title));
    }
    return out;
  }
}

enum _Edit { goal, preference, follow, correct, feedback, remove }

class _SyncReview {
  _SyncReview(this.session, this.generation, this.revision, this.version);

  final PerlicaSyncSession session;
  final int generation, revision, version;
  DialogRoute<bool>? dialog;
}

class _SyncReviewDialog extends DialogRoute<bool> {
  _SyncReviewDialog({
    required super.context,
    required super.builder,
    required this.onCovered,
  }) : super(barrierDismissible: false);

  final VoidCallback onCovered;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute != null) onCovered();
  }
}

class PerlicaScreen extends StatefulWidget {
  const PerlicaScreen({super.key, this.transport, this.elapsed, this.syncSession});
  final PerlicaTransport? transport;
  final Duration Function()? elapsed;
  /// Explicitly injected dedicated session. Null preserves legacy behavior.
  final PerlicaSyncSession? syncSession;
  static const screenKey = Key('perlica_screen');
  @override
  State<PerlicaScreen> createState() => _PerlicaScreenState();
}

class _PerlicaScreenState extends State<PerlicaScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin,
         LunaComposerLayout<PerlicaScreen> {
  late final PerlicaTransport _transport =
      widget.transport ?? LoopbackPerlicaTransport();
  final _clock = Stopwatch()..start();
  final _key = TextEditingController(),
      _draft = TextEditingController(),
      _code = TextEditingController();
  final _keyFocus = FocusNode();
  Key _secretKey = UniqueKey();
  final List<LunaChatMessage> _messages = [];
  final List<PerlicaHistoryEntry> _historyEntries = [];
  final _search = TextEditingController();
  int _historyEpoch = 0;
  int _historyWriteEpoch = 0;
  bool _historySettingKnown = false;
  bool _historyClearing = false;
  DialogRoute<void>? _historyRoute;
  DialogRoute<bool>? _historyConsentRoute;
  String? _replyId;
  String? _secret, _onceAnswer, _managed;
  _Session? _session;
  List<_Choice> _choices = [];
  _Choice? _choice;
  Duration? _listUntil;
  _Edit? _edit;
  String _status = '尚未连接';
  bool _accepted = false,
      _spent = false,
      _busy = false,
      _sending = false,
      _needsCheck = false,
      _foreground = true,
      _once = false,
      _managing = false,
      _history = false;
  bool get _useSync => widget.syncSession != null;
  bool _usedLegacy = false;
  bool _syncVerified = false, _syncClosed = false;
  bool _syncReviewNeedsRefresh = false;
  bool _lastCanReviewSync = false;
  ModalRoute<dynamic>? _syncPageRoute;
  _SyncReview? _syncReview;
  int? _syncBindingRevision, _syncDisplayedVersion;
  PerlicaSyncStatus? _lastSyncStatus;
  Timer? _syncVisibilityCheck;
  ({int revision, int version, Duration until, String draft})? _resumeRead;
  Timer? _resumeExpiry;
  int _generation = 0, _messageSerial = 0;
  int _connectionSerial = 0;
  String? _confirmationCode;
  Duration? _previewUntil;
  Timer? _expiry;
  Duration get _now => widget.elapsed?.call() ?? _clock.elapsed;
  bool get _live => _foreground && _secret != null && !_busy && !_needsCheck;
  bool get _verified => _live && _session != null && _accepted;
  bool get _write => _verified && !_spent && _session!.writable;
  late final _initiative =
      PerlicaInitiativeController(
          nightNow: () {
            final n = DateTime.now();
            return n.hour >= 22 || n.hour < 7;
          },
          turn: (n, p) async {
            final k = _secret;
            if (k == null || !_verified || _busy || _choice?.n != n)
              throw const FormatException();
            setState(() => _busy = true);
            try {
              final answer = await _transport.turn(k, '接着 $n $p');
              if (answer.contains(k) ||
                  perlicaHasInvalidText(answer.replaceAll('\n', '')))
                throw const FormatException();
              return answer;
            } finally {
              if (mounted && !_useSync) setState(() => _busy = false);
            }
          },
        )
        ..onChanged = () {
          if (!mounted || _useSync) return;
          _initiativeResult();
          setState(() {});
        };
  @override
  void initState() {
    super.initState();
    final s = WidgetsBinding.instance.lifecycleState;
    _foreground = s == null || s == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    if (_useSync) {
      _startSync(widget.syncSession!);
    } else {
      _usedLegacy = true;
      unawaited(_loadHistorySetting());
    }
    _keyFocus.addListener(() {
      if (!_keyFocus.hasFocus) {
        _key.clear();
        if (mounted) setState(() => _secretKey = UniqueKey());
      }
    });
    composerFocus.addListener(() {
      if (!_useSync && composerFocus.hasFocus)
        _initiative.invalidate(PerlicaInitiativeStopReason.activity);
    });
  }

  void _startSync(PerlicaSyncSession session) {
    // Reopened and replaced routes must verify independently.
    _status = '请刷新专用会话，重新核验电脑授权。';
    _syncBindingRevision = session.bindingRevision;
    _lastSyncStatus = session.snapshot.status;
    if (_lastSyncStatus == PerlicaSyncStatus.unpaired ||
        _lastSyncStatus == PerlicaSyncStatus.revoked ||
        _lastSyncStatus == PerlicaSyncStatus.expired) _updateSyncStatus();
    _syncVisibilityCheck = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _syncClosed || !identical(widget.syncSession, session)) return;
      final snapshot = session.snapshot;
      final status = snapshot.status;
      if (!_foreground) {
        if (session.bindingRevision != _syncBindingRevision ||
            status != PerlicaSyncStatus.offline) _dropResumeRead();
        return;
      }
      final review = _syncReview;
      if (session.bindingRevision != _syncBindingRevision) {
        setState(_syncBindingChanged);
      } else if (review != null && review.dialog?.isCurrent == true &&
          !_canConfirmSyncReview(review)) {
        setState(() {
          _leaveSync(closed: false);
          _updateSyncStatus();
        });
      } else if (status != _lastSyncStatus) {
        setState(() {
          if (status != PerlicaSyncStatus.connected) _syncVerified = false;
          _updateSyncStatus();
        });
      } else if (!_busy && _syncVerified &&
          snapshot.timeline.version != _syncDisplayedVersion) {
        setState(() {
          _syncVerified = false;
          _status = '电脑历史版本已变化，请重新刷新再发送。';
        });
      } else if (_lastCanReviewSync != _canReviewSync(session, snapshot)) {
        setState(() {});
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Depend on the route's current state, not on composer/IME focus. The
    // confirmation's own dialog may be above this page; any other route may not.
    _syncPageRoute = ModalRoute.of(context);
    final review = _syncReview;
    if (review != null && _syncPageRoute?.isCurrent == false &&
        review.dialog?.isCurrent != true) _syncReviewCovered(review);
  }

  @override
  void didUpdateWidget(covariant PerlicaScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prior = oldWidget.syncSession;
    final next = widget.syncSession;
    if (identical(prior, next)) return;
    if (prior != null) {
      _leaveSync(closed: true, previousSession: prior);
    } else {
      _disconnect('连接方式已切换，页面内容已清除。', deferRouteRemoval: true);
    }
    _syncClosed = false;
    _syncReviewNeedsRefresh = false;
    _syncDisplayedVersion = null;
    if (next != null) {
      _startSync(next);
    } else {
      _usedLegacy = true;
      _status = _needsCheck ? _unknown : '尚未连接';
      unawaited(_loadHistorySetting());
    }
  }

  Future<void> _loadHistorySetting() async {
    final epoch = _historyEpoch;
    final writeEpoch = _historyWriteEpoch;
    try {
      final s = await PerlicaHistory.status();
      if (!_historyCurrent(epoch) || writeEpoch != _historyWriteEpoch) return;
      setState(() {
        _history = s.enabled && s.consented;
        _historySettingKnown = true;
        _historyEntries.clear();
      });
    } catch (_) {}
  }

  bool _historyCurrent(int epoch) => mounted && _foreground &&
      !_useSync && _historyEpoch == epoch;

  bool get _mayReadLocalHistory => _foreground && !_useSync &&
      !_busy && !_historyClearing && (_secret == null || (_accepted && _session?.formal == true));

  void _clearHistoryProjection({bool resetSetting = false, bool deferRouteRemoval = false}) {
    _historyEpoch++;
    _historyWriteEpoch++;
    final consentRoute = _historyConsentRoute;
    _historyConsentRoute = null;
    final route = _historyRoute;
    _historyRoute = null;
    void removeRoutes() {
      if (consentRoute != null && consentRoute.isActive) {
        consentRoute.navigator?.removeRoute(consentRoute);
      }
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    }
    if (deferRouteRemoval) {
      scheduleMicrotask(removeRoutes);
    } else {
      removeRoutes();
    }
    _historyEntries.clear();
    _search.clear();
    _replyId = null;
    if (resetSetting) {
      _history = false;
      _historySettingKnown = false;
    }
  }

  void _dropResumeRead() {
    _resumeRead = null;
    _resumeExpiry?.cancel();
    _resumeExpiry = null;
  }

  void _updateSyncStatus() {
    final snapshot = widget.syncSession!.snapshot;
    _syncBindingRevision = widget.syncSession!.bindingRevision;
    _syncDisplayedVersion = snapshot.timeline.version;
    _lastSyncStatus = snapshot.status;
    if (snapshot.status == PerlicaSyncStatus.revoked ||
        snapshot.status == PerlicaSyncStatus.expired ||
        snapshot.status == PerlicaSyncStatus.unpaired ||
        (snapshot.status == PerlicaSyncStatus.connected &&
            snapshot.capability == PerlicaSyncCapability.readOnly)) {
      _draft.clear();
      _dropResumeRead();
    }
    _status = switch (snapshot.status) {
      PerlicaSyncStatus.connected => widget.syncSession!.hasUnresolvedTurns
          ? widget.syncSession!.canReviewUnresolved
                ? '存在结果未明的消息；不会自动重发。'
                : '存在结果未明的消息；仅可刷新对账，不会自动重发。'
          : !snapshot.timeline.enabled
          ? '电脑未启用专用历史；正文不会发送。'
          : snapshot.capability == PerlicaSyncCapability.readOnly
          ? '只读历史：无发送授权。'
          : '电脑授权已核验；由电脑生成并提交回复。',
      PerlicaSyncStatus.offline => widget.syncSession!.hasUnresolvedTurns
          ? '专用会话离线，存在结果未明的消息；请刷新对账，不会自动重发。'
          : '小佩专用会话离线；草稿仅保留在本页。',
      PerlicaSyncStatus.revoked => '小佩专用会话已撤权，页面正文已清除。',
      PerlicaSyncStatus.expired => '小佩专用会话已过期，页面正文已清除。',
      PerlicaSyncStatus.unpaired => '尚无小佩专用配对。',
    };
  }

  void _syncBindingChanged() {
    _dropResumeRead();
    _invalidateSyncReview();
    _generation++;
    _busy = false;
    _syncVerified = false;
    _syncReviewNeedsRefresh = false;
    _draft.clear();
    _updateSyncStatus();
    if (widget.syncSession!.snapshot.status == PerlicaSyncStatus.connected ||
        widget.syncSession!.snapshot.status == PerlicaSyncStatus.offline) {
      _status = '专用绑定已变化，旧草稿已清除；请重新刷新核验。';
    }
  }

  Future<void> _connectSync({bool resume = false}) async {
    final session = widget.syncSession;
    if (session == null || _busy || !_foreground || _syncClosed) return;
    if (session.bindingRevision != _syncBindingRevision) {
      setState(_syncBindingChanged);
    }
    final revision = session.bindingRevision;
    if (resume && (_resumeRead == null || _resumeRead!.revision != revision ||
        _now >= _resumeRead!.until || session.hasUnresolvedTurns ||
        session.snapshot.status != PerlicaSyncStatus.offline)) {
      _dropResumeRead();
      setState(_updateSyncStatus);
      return;
    }
    final g = ++_generation;
    setState(() {
      _busy = true;
      _syncVerified = false;
      _status = '正在核验小佩专用会话授权…';
    });
    try {
      await session.refresh(pageLimit: 40);
      if (!_current(g)) return;
      if (revision != session.bindingRevision) {
        setState(_syncBindingChanged);
        return;
      }
      setState(() {
        final snapshot = session.snapshot;
        _syncVerified = snapshot.status == PerlicaSyncStatus.connected;
        if (_syncVerified && snapshot.timeline.enabled) {
          _syncReviewNeedsRefresh = false;
        }
        _busy = false;
        _updateSyncStatus();
        final held = _resumeRead;
        if (resume && held != null && _syncVerified &&
            _now < held.until &&
            !session.hasUnresolvedTurns &&
            snapshot.timeline.enabled &&
            snapshot.timeline.version == held.version &&
            snapshot.capability == PerlicaSyncCapability.chatOnly) {
          // The composer stays hidden during this automatic read, so no
          // newer user edit can be overwritten by a restored old draft.
          _draft.text = held.draft;
        }
        _dropResumeRead();
      });
    } catch (_) {
      if (_current(g)) setState(() {
        if (revision != session.bindingRevision) {
          _syncBindingChanged();
          return;
        }
        _busy = false;
        _dropResumeRead();
        _syncVerified = false;
        _updateSyncStatus();
        if (session.snapshot.status == PerlicaSyncStatus.connected) {
          _status = '专用会话核验失败；未切换或重发，请重新刷新。';
        }
      });
    }
  }

  bool _canSendSync(PerlicaSyncSnapshot snapshot) =>
      _syncVerified && !_syncClosed && _foreground && !_busy &&
      !_syncReviewNeedsRefresh &&
      widget.syncSession!.bindingRevision == _syncBindingRevision &&
      snapshot.timeline.version == _syncDisplayedVersion &&
      snapshot.status == PerlicaSyncStatus.connected &&
      snapshot.capability == PerlicaSyncCapability.chatOnly &&
      snapshot.timeline.enabled && !widget.syncSession!.hasUnresolvedTurns;

  bool _canReviewSync(PerlicaSyncSession session, PerlicaSyncSnapshot snapshot) =>
      _foreground && _syncVerified && !_syncClosed && !_busy &&
      !_syncReviewNeedsRefresh && _syncReview == null &&
      _syncPageRoute?.isCurrent == true &&
      session.bindingRevision == _syncBindingRevision &&
      snapshot.timeline.version == _syncDisplayedVersion &&
      snapshot.status == PerlicaSyncStatus.connected &&
      snapshot.capability == PerlicaSyncCapability.chatOnly &&
      snapshot.timeline.enabled && session.hasUnresolvedTurns &&
      session.canReviewUnresolved;

  bool _isCurrentSyncReview(_SyncReview review) =>
      _current(review.generation) && !_syncClosed &&
      identical(_syncReview, review) && identical(widget.syncSession, review.session);

  bool _canConfirmSyncReview(_SyncReview review) {
    if (!_isCurrentSyncReview(review) || !_syncVerified ||
        _syncPageRoute?.isActive != true ||
        review.revision != review.session.bindingRevision) return false;
    final snapshot = review.session.snapshot;
    return snapshot.status == PerlicaSyncStatus.connected &&
        snapshot.capability == PerlicaSyncCapability.chatOnly &&
        snapshot.timeline.enabled && snapshot.timeline.version == review.version &&
        review.session.hasUnresolvedTurns && review.session.canConfirmUnresolved;
  }

  void _invalidateSyncReview() {
    final dialog = _syncReview?.dialog;
    // Invalidate immediately, but mutate the Navigator outside a lifecycle /
    // route notification (the Navigator can be locked during those callbacks).
    _syncReview = null;
    if (dialog != null) scheduleMicrotask(() {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  void _syncReviewCovered(_SyncReview review) {
    scheduleMicrotask(() {
      if (!_isCurrentSyncReview(review)) return;
      setState(() {
        _leaveSync(closed: false);
        _status = '已离开核对页面，正文已隐藏；请重新刷新，不要重发。';
      });
    });
  }

  Future<bool> _confirmSyncReview(_SyncReview review) async {
    if (!_canConfirmSyncReview(review) || _syncPageRoute?.isCurrent != true) {
      return false;
    }
    final navigator = Navigator.of(context);
    var ownerTapped = false;
    late final DialogRoute<bool> dialog;
    dialog = _SyncReviewDialog(
      context: context,
      onCovered: () => _syncReviewCovered(review),
      builder: (_) => AlertDialog(
        scrollable: true,
        title: const Text('核对并封口此条？'),
        content: const Text(
          '确认后，会把这条结果未明消息的原文和编号交给已绑定的电脑做一致性核对。'
          '本弹窗不显示原文，不会把消息重新发给模型，也不表示先前没生成。\n\n'
          '如果已经保存，不会删除；如果尚未写入，封口成功后将阻止它迟到写入。',
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (dialog.isCurrent) navigator.pop(false);
            },
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (!dialog.isCurrent) return;
              ownerTapped = _canConfirmSyncReview(review);
              navigator.pop(ownerTapped);
            },
            child: const Text('确认核对并封口'),
          ),
        ],
      ),
    );
    review.dialog = dialog;
    final confirmed = await navigator.push(dialog);
    review.dialog = null;
    return ownerTapped && confirmed == true && _syncPageRoute?.isCurrent == true &&
        _canConfirmSyncReview(review);
  }

  Future<void> _reviewSync() async {
    final session = widget.syncSession;
    if (session == null) return;
    final snapshot = session.snapshot;
    if (!_canReviewSync(session, snapshot)) return;
    final review = _SyncReview(
      session, ++_generation, session.bindingRevision, snapshot.timeline.version,
    );
    _dropResumeRead();
    _draft.clear();
    composerFocus.unfocus();
    setState(() {
      _syncReview = review;
      _busy = true;
      _status = '正在核对上一条结果未明的消息…';
    });
    var result = PerlicaSettlementResult.unknown;
    var prompted = false;
    try {
      result = await session.reviewUnresolved(confirmOwner: () async {
        // Never reopen or reuse an earlier confirmation, even if called twice.
        if (prompted) return false;
        prompted = true;
        return _confirmSyncReview(review);
      });
    } catch (_) {
      // Never show adapter errors (which could include private fields).
    }
    if (!_isCurrentSyncReview(review)) return;
    if (_syncPageRoute?.isCurrent != true) {
      _syncReviewCovered(review);
      return;
    }
    setState(() {
      if (review.revision != session.bindingRevision) {
        _syncBindingChanged();
        return;
      }
      _invalidateSyncReview();
      _busy = false;
      _updateSyncStatus();
      final current = session.snapshot;
      if (current.status == PerlicaSyncStatus.expired ||
          current.status == PerlicaSyncStatus.revoked ||
          current.status == PerlicaSyncStatus.unpaired) {
        _syncVerified = false;
        return;
      }
      if (result == PerlicaSettlementResult.resolved) {
        _syncVerified = false;
        _syncReviewNeedsRefresh = true;
        _status = '已核对此条，请手动刷新后再发送新消息。不要重发原消息。';
      } else if (result == PerlicaSettlementResult.declined) {
        _syncVerified = _syncVerified &&
            current.status == PerlicaSyncStatus.connected &&
            current.timeline.enabled &&
            current.timeline.version == review.version;
        _status = _syncVerified
            ? '已取消本次核对；不代表原消息未生成，请勿重发。'
            : '本次核对未确认，请手动刷新；不要重发原消息。';
      } else {
        _syncVerified = false;
        _status = '未能确认核对结果，请手动刷新；不要重发原消息。';
      }
    });
  }

  Future<bool> _sendSync(String text) async {
    final session = widget.syncSession!;
    final snapshot = session.snapshot;
    if (!_canSendSync(snapshot)) return false;
    if (_question(text) == null) return false;
    if (!isPerlicaSyncUserInput(text)) {
      setState(() => _status = '此专用会话仅支持普通问题；敏感内容及控制指令不会发送。');
      return false;
    }
    final random = Random.secure();
    final id = List<int>.generate(16, (_) => random.nextInt(256))
        .map((v) => v.toRadixString(16).padLeft(2, '0'))
        .join();
    final g = ++_generation;
    final revision = session.bindingRevision;
    _draft.clear();
    composerFocus.unfocus();
    setState(() {
      _busy = true;
      _status = '正在提交已确认的普通消息…';
    });
    try {
      final result = await session.queueConfirmedMessage(
        PerlicaConfirmedTurn(
          id: id,
          user: text,
          observedTimelineVersion: snapshot.timeline.version,
        ),
        explicitUserConfirmation: true,
      );
      if (!_current(g)) return false;
      if (revision != session.bindingRevision) {
        setState(_syncBindingChanged);
        return false;
      }
      if (result == PerlicaSyncReplyStatus.applied ||
          result == PerlicaSyncReplyStatus.duplicate) {
        // Read the authoritative latest page after commit, never resubmit.
        await session.refresh(pageLimit: 40);
      }
      if (!_current(g)) return false;
      if (revision != session.bindingRevision) {
        setState(_syncBindingChanged);
        return false;
      }
      setState(() {
        _busy = false;
        _updateSyncStatus();
        if (session.snapshot.status == PerlicaSyncStatus.connected &&
            result != PerlicaSyncReplyStatus.applied &&
            result != PerlicaSyncReplyStatus.duplicate) {
          _status = '消息未确认（${result.name}）；请刷新对账，不要重发。';
        }
      });
    } catch (_) {
      if (!_current(g)) return false;
      setState(() {
        if (revision != session.bindingRevision) {
          _syncBindingChanged();
          return;
        }
        _busy = false;
        _syncVerified = false;
        _updateSyncStatus();
        _status = '提交结果可能未明；请刷新对账，不会自动重发。';
      });
    }
    return true;
  }

  Future<void> _revokeSync() async {
    if (_syncReview != null) return;
    final session = widget.syncSession!;
    final revision = session.bindingRevision;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('撤销本机专用授权？'),
        content: const Text('清除本机配对、待确认消息和此页正文；不会删除电脑历史。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('确认撤权')),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_foreground || _syncClosed ||
        _syncReview != null || !identical(widget.syncSession, session)) return;
    if (session.bindingRevision != revision) {
      setState(_syncBindingChanged);
      return;
    }
    final g = ++_generation;
    _dropResumeRead();
    _draft.clear();
    composerFocus.unfocus();
    setState(() {
      _syncVerified = false;
      _busy = true;
      _status = '正在撤销本机专用授权…';
    });
    try {
      await session.revoke();
      if (_current(g)) setState(() {
        _busy = false;
        _updateSyncStatus();
      });
    } catch (_) {
      if (_current(g)) setState(() {
        _busy = false;
        _status = '本机撤权结果未明；正文已隐藏。';
      });
    }
  }

  void _leaveSync({required bool closed, bool background = false,
      PerlicaSyncSession? previousSession}) {
    if (_syncClosed) return;
    _dropResumeRead();
    _invalidateSyncReview();
    final session = previousSession ?? widget.syncSession!;
    final snapshot = session.snapshot;
    if (background && !_syncReviewNeedsRefresh && _syncVerified && !_busy &&
        !session.hasUnresolvedTurns &&
        snapshot.status == PerlicaSyncStatus.connected &&
        snapshot.timeline.enabled &&
        session.bindingRevision == _syncBindingRevision &&
        snapshot.timeline.version == _syncDisplayedVersion) {
      final draft = _draft.text.trim();
      final safeDraft = snapshot.capability == PerlicaSyncCapability.chatOnly &&
          _own(draft, 1000) && !_command.hasMatch(draft) &&
          !_sensitiveDraft.hasMatch(draft) && isPerlicaSyncUserInput(draft);
      _resumeRead = (revision: session.bindingRevision,
          version: snapshot.timeline.version, until: _now + _resumeWindow,
          draft: safeDraft ? draft : '');
      _resumeExpiry = Timer(_resumeWindow, _dropResumeRead);
    }
    _syncClosed = closed;
    _generation++;
    _syncVerified = false;
    _busy = false;
    _draft.clear();
    session.disconnect();
    _lastSyncStatus = session.snapshot.status;
    if (closed) _syncVisibilityCheck?.cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    final next = s == AppLifecycleState.resumed;
    if (_useSync) {
      if (_foreground && !next) {
        setState(() {
          _foreground = false;
          _leaveSync(closed: false, background: true);
          _status = '已离开前台，页面正文已隐藏。';
        });
      } else if (_foreground != next) {
        setState(() {
          _foreground = next;
          _status = '请刷新专用会话，重新核验电脑授权。';
        });
        if (_resumeRead != null && !_syncClosed) {
          unawaited(_connectSync(resume: true));
        }
      }
      return;
    }
    if (_foreground && !next) {
      _foreground = false;
      _initiative.invalidate(PerlicaInitiativeStopReason.background);
      _disconnect('已离开前台：连接和页面内容已清除。');
    } else if (_foreground != next)
      setState(() => _foreground = next);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _generation++;
    if (_useSync) {
      _leaveSync(closed: true);
    }
    if (_usedLegacy) {
      _transport.abort();
      _initiative.dispose();
      _historyEpoch++;
      _historyEntries.clear();
      _replyId = null;
    }
    _expiry?.cancel();
    _clock.stop();
    _messages.clear();
    _secret = null;
    _keyFocus.dispose();
    _key.dispose();
    _draft.dispose();
    _code.dispose();
    _search.dispose();
    super.dispose();
  }

  void _clear() {
    _expiry?.cancel();
    _expiry = null;
    _choices = [];
    _choice = null;
    _listUntil = null;
    _edit = null;
    _code.clear();
    _confirmationCode = null;
    _previewUntil = null;
    _managed = null;
  }

  void _disconnect(String msg, {bool unknown = false, bool deferRouteRemoval = false}) {
    _initiative.invalidate(PerlicaInitiativeStopReason.disconnected);
    _generation++;
    _transport.abort();
    _key.clear();
    _draft.clear();
    _clearHistoryProjection(resetSetting: true, deferRouteRemoval: deferRouteRemoval);
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _needsCheck = _needsCheck || _sending || unknown;
      _status = _needsCheck ? _unknown : msg;
      _secret = null;
      _session = null;
      _accepted = false;
      _busy = false;
      _sending = false;
      _once = false;
      _onceAnswer = null;
      _managed = null;
      _confirmationCode = null;
      _previewUntil = null;
      _managing = false;
      _messages.clear();
      _clear();
    });
  }

  bool _current(int g) => mounted && _foreground && _generation == g;
  Future<void> _probe() async {
    if (_busy || _secret != null || _needsCheck || _historyClearing) return;
    final k = _key.text;
    _key.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    if (_keyPattern.stringMatch(k) != k) {
      setState(() => _status = '请输入 32–64 位临时口令，仅含英文字母或数字。');
      return;
    }
    final g = ++_generation;
    setState(() {
      _clearHistoryProjection();
      _busy = true;
      _status = '正在探测手机本机入口…';
    });
    try {
      if (!await _transport.probe(k)) throw const FormatException();
      if (!_current(g)) return;
      setState(() {
        _secret = k;
        _connectionSerial++;
        _busy = false;
        _status = '手机入口可达，电脑未核验。请刷新状态。';
      });
      if (!_historySettingKnown) unawaited(_loadHistorySetting());
    } catch (_) {
      if (_current(g)) _disconnect('未连接。请核对口令和本机桥。');
    }
  }

  void _append(String text, LunaMessageSender sender) {
    _messages.add(
      LunaChatMessage(
        id: 'perlica_${++_messageSerial}',
        sender: sender,
        text: text,
      ),
    );
    if (_messages.length > 40) _messages.removeAt(0);
  }

  Future<void> _send(
    String wire,
    void Function(String, Duration) receive, {
    String? user,
    bool check = false,
    bool once = false,
    bool active = false,
  }) async {
    final k = _secret;
    if (k == null || !_live || (!check && !_verified)) return;
    if (!perlicaSingleLine(wire, 1000) || wire.contains(k)) {
      setState(() => _status = '仅接受单行请求，正文不可包含口令。');
      return;
    }
    final g = ++_generation, until = _now + _ttl;
    setState(() {
      _busy = true;
      _sending = true;
      _onceAnswer = null;
      _status = '等待本次响应…';
      if (check) {
        _clearHistoryProjection();
        _session = null;
        _accepted = false;
      }
      _clear();
      if (wire == '列表') _managing = true;
      if (user != null && !once && !active)
        _append(user, LunaMessageSender.user);
    });
    try {
      final a = await _transport.turn(k, wire);
      if (!_current(g)) return;
      if (a.trim().isEmpty ||
          a.contains(k) ||
          a.startsWith('本次回复不能作为纯文本显示。') ||
          perlicaHasInvalidText(a.replaceAll('\n', '')))
        throw const FormatException();
      setState(() {
        _status = '已收到本次响应。';
        receive(a, until);
        _busy = false;
        _sending = false;
      });
    } catch (_) {
      if (_current(g)) _disconnect(_unknown, unknown: true);
    }
  }

  void _refresh() {
    final old = _session, accepted = _accepted;
    unawaited(_send('状态', (a, _) {
      final s = _Session.parse(a);
      if (s == null || (_spent && s.access != _Access.readOnly))
        throw const FormatException();
      _session = s;
      _accepted =
          !s.formal ||
          (accepted && old?.access == s.access && old?.recall == s.recall);
      if (!_accepted) _messages.clear();
      if (!s.formal) {
        _messages.clear();
        _clearHistoryProjection();
      }
      _status = _accepted ? '电脑状态已核验。' : '请确认是否进入此正式模式。';
    }, check: true).then((_) {
      if (mounted && _foreground && _session?.formal == true && !_historySettingKnown) {
        return _loadHistorySetting();
      }
    }));
  }

  void _accept() {
    if (!_live || _session?.formal != true) return;
    setState(() {
      _accepted = true;
      _status = '已由本人确认进入。';
    });
  }

  void _list() {
    _initiative.invalidate(PerlicaInitiativeStopReason.listChanged);
    _onceAnswer = null;
    _managing = true;
    if (!_verified || !_session!.recall) return;
    _send('列表', (a, until) {
      if (a == '联想已关闭，无可选事项。') {
        _session = _Session(_session!.access, false);
        _status = a;
        return;
      }
      if (a == '没有可选的目标或偏好。') {
        _status = a;
        return;
      }
      final rows = _Choice.parse(a);
      if (rows == null) throw const FormatException();
      _choices = rows;
      _choice = null;
      _listUntil = until;
      final d = until - _now;
      if (d > Duration.zero)
        _expiry = Timer(d, () {
          _initiative.invalidate(PerlicaInitiativeStopReason.expired);
          if (mounted)
            setState(() {
              _clear();
              _status = '列表已过期，请重新获取。';
            });
        });
      _status = '请选择一项；序号只在此列表有效。';
    });
  }

  void _pick(_Choice c) {
    if (!_verified || _listUntil == null || _now >= _listUntil!) return;
    _initiative.invalidate(PerlicaInitiativeStopReason.otherInput);
    setState(() {
      _onceAnswer = null;
      _choice = c;
      _edit = null;
      _managed = null;
    });
  }

  String? _question(String raw) {
    final s = raw.trim();
    if (!_own(s, 1000) || _command.hasMatch(s)) {
      setState(() => _status = '请只写本人本次单行问题；管理命令请用专用控件。');
      return null;
    }
    return s;
  }

  void _compose() {
    _initiative.invalidate(PerlicaInitiativeStopReason.otherInput);
    _onceAnswer = null;
    if (!_verified || _historyClearing) return;
    final text = _question(_draft.text);
    if (text == null) return;
    final once = _once;
    final epoch = _historyEpoch;
    final connection = _connectionSerial;
    final writeEpoch = _historyWriteEpoch;
    _draft.clear();
    _send(
      once ? '仅本次：$text' : text,
      (a, _) {
        if (RegExp(r'尚未写入。|120 秒内发送').hasMatch(a))
          throw const FormatException();
        if (once) {
          _onceAnswer = a;
        } else {
          _append(a, LunaMessageSender.ai);
            if (_history && _session?.formal == true &&
                _accepted && _historyCurrent(epoch) && _connectionSerial == connection &&
                writeEpoch == _historyWriteEpoch)
              unawaited(
                PerlicaHistory.saveSuccessfulPair(
                  userText: text,
                  assistantText: a,
                  ordinaryText: true,
                  resultKnown: true,
                  isSynthetic: _session?.access == _Access.synthetic,
                ).then((saved) {
                  if (saved && _historyCurrent(epoch) && _history &&
                      _session?.formal == true && _accepted && _connectionSerial == connection &&
                      writeEpoch == _historyWriteEpoch) {
                    setState(() => _historyEntries.add(
                      PerlicaHistoryEntry(
                        atMs: DateTime.now().millisecondsSinceEpoch,
                        userText: text,
                        assistantText: a,
                      ),
                    ));
                  }
                  return saved;
                }).catchError((_) => false),
              );
        }
      },
      user: text,
      once: once,
    );
  }

  void _view() {
    final c = _choice;
    if (!_verified || c == null) return;
    _send('查看 ${c.n}', (a, _) {
      final h = '[${c.kind}] ${c.title}\n';
      if (!a.startsWith(h) || a.length == h.length)
        throw const FormatException();
      _managed = '${c.kind} · ${c.title}\n${a.substring(h.length)}';
    });
  }

  void _submitEdit() {
    _initiative.invalidate(PerlicaInitiativeStopReason.otherInput);
    _onceAnswer = null;
    final e = _edit, c = _choice;
    if (e == _Edit.follow) {
      if (c == null) return;
      final q = _question(_draft.text);
      if (q == null) return;
      _draft.clear();
      _send('接着 ${c.n} $q', (a, _) {
        _append(a, LunaMessageSender.ai);
        _managing = false;
        _edit = null;
      }, user: q);
      return;
    }
    if (!_write || e == null) return;
    final t = _draft.text.trim(), p = t.split('｜');
    String wire, summary;
    switch (e) {
      case _Edit.goal:
      case _Edit.preference:
        if (p.length != 2 || !_own(p[0], 40) || !_own(p[1], 200)) return;
        final kind = e == _Edit.goal ? '目标' : '偏好';
        wire = '记$kind $t';
        summary = '新增$kind「${p[0]}」：${p[1]}';
      case _Edit.correct:
        if (c == null || p.length != 1 || !_own(t, 200)) return;
        wire = '更正 ${c.n}｜$t';
        summary = '更正${c.kind}「${c.title}」：$t';
      case _Edit.feedback:
        if (c == null || p.length != 2 || !_own(p[0], 200) || !_own(p[1], 160))
          return;
        wire = '反馈 ${c.n}｜$t';
        summary = '更正${c.kind}「${c.title}」：${p[0]}\n本人反馈：${p[1]}';
      case _Edit.remove:
        if (c == null) return;
        wire = '撤回 ${c.n}';
        summary = '撤回${c.kind}「${c.title}」';
      case _Edit.follow:
        return;
    }
    _draft.clear();
    _send(wire, (a, until) {
      final start = '$summary\n尚未写入。120 秒内发送「确认 ';
      const end = '」，或发送「取消」。';
      if (!a.startsWith(start) ||
          !a.endsWith(end) ||
          a.length != start.length + 6 + end.length)
        throw const FormatException();
      final code = a.substring(start.length, start.length + 6);
      _confirmationCode = code;
      _previewUntil = until;
      _managed = summary;
      _status = '本次预览尚未写入。请手动输入六位码并确认。';
      _expiry?.cancel();
      _expiry = Timer(until - _now, () {
        if (mounted)
          setState(() {
            _managed = null;
            _confirmationCode = null;
            _previewUntil = null;
            _code.clear();
            _status = '预览已过期，不可确认。';
          });
      });
    });
  }

  void _confirm(bool yes) {
    final code = _confirmationCode;
    final until = _previewUntil;
    if (!_write || code == null || until == null || _now >= until) return;
    if (yes && _code.text != code) return;
    final s = _session!;
    _send(yes ? '确认 $code' : '取消', (a, _) {
      final ok = yes
          ? (s.formal ? '已确认修改。此连接已转为只读；请发送「列表」取得新序号。' : '已确认修改。请发送「列表」取得新序号。')
          : '已取消本次预览，未写入。';
      if (a != ok) throw const FormatException();
      if (yes && s.formal) {
        _spent = true;
        _session = _Session(_Access.readOnly, s.recall);
      }
      _onceAnswer = null;
      _managing = false;
      _managed = null;
      _confirmationCode = null;
      _previewUntil = null;
      _code.clear();
      _status = ok;
    });
  }

  Widget _field(
    TextEditingController c,
    String hint, {
    bool secret = false,
    bool code = false,
  }) => TextField(
    controller: c,
    focusNode: secret
        ? _keyFocus
        : identical(c, _draft)
        ? composerFocus
        : null,
    onChanged: identical(c, _draft)
        ? (_) => _initiative.invalidate(PerlicaInitiativeStopReason.activity)
        : null,
    enabled: secret
        ? _foreground && !_busy
        : code
        ? _write
        : _verified,
    obscureText: secret,
    maxLines: 1,
    maxLength: secret
        ? 128
        : code
        ? 12
        : 1000,
    style: secret ? const TextStyle(color: Colors.transparent) : null,
    showCursor: secret ? false : null,
    autocorrect: false,
    enableSuggestions: false,
    enableIMEPersonalizedLearning: false,
    enableInteractiveSelection: !secret && !code,
    keyboardType: secret
        ? TextInputType.visiblePassword
        : code
        ? TextInputType.number
        : TextInputType.text,
    decoration: InputDecoration(labelText: hint, counterText: ''),
  );
  Widget _statusLine() => Semantics(
    liveRegion: true,
    child: Text(_status, key: const ValueKey('status')),
  );
  Widget _card(String title, List<Widget> children) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
  Widget _entry() => ListView(
    padding: const EdgeInsets.all(14),
    children: [
      _statusLine(),
      if (_needsCheck)
        OutlinedButton(
          onPressed: () => setState(() {
            _needsCheck = false;
            _status = '已标记对账；不可重发旧确认。';
          }),
          child: const Text('已在电脑核对'),
        )
      else if (_secret == null)
        _card('配对小佩', [
          const Text('连接电脑本机文字桥。临时口令不回显，失焦清空。'),
          KeyedSubtree(
            key: _secretKey,
            child: _field(_key, '临时口令', secret: true),
          ),
          FilledButton(
            onPressed: _busy ? null : _probe,
            child: const Text('探测本机入口'),
          ),
        ])
      else if (_session == null)
        _card('连接方式', [
          const SizedBox(height: 8),
          const Text('旧版临时连接'),
          FilledButton(
            onPressed: _live ? _refresh : null,
            child: const Text('刷新状态'),
          ),
        ])
      else if (!_accepted)
        _card('确认正式模式', [
          const Text('正式连接需由本人确认；确认写入模式最多修改一次后降为只读。'),
          FilledButton(
            onPressed: _live ? _accept : null,
            child: const Text('本人确认进入'),
          ),
        ]),
    ],
  );
  Widget _chat() {
    final once = _onceAnswer;
    final feedMessages = PerlicaNativeTimeline.project(
      _history && _accepted && _session?.formal == true && _foreground
          ? _historyEntries : const [],
      current: _messages,
      query: _search.text,
    );
    LunaChatMessage? replySource() {
      final id = _replyId;
      if (id == null) return null;
      for (final message in feedMessages) {
        if (message.id == id) return message;
      }
      return null;
    }
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Text('${switch (_session!.access) {
                      _Access.synthetic => '合成试验',
                      _Access.readOnly => '正式 · 只读',
                      _Access.confirmed => _spent ? '正式 · 只读' : '正式 · 需确认写入',
                    }} · 联想${_session!.recall ? '开启' : '关闭'}'),
            ),
            _btn('管理', () {
              _initiative.dismiss();
              setState(() {
                _managing = true;
                _onceAnswer = null;
              });
              _list();
            }, _verified),
          ],
        ),
        Expanded(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const LunaGlyph.search(),
                    hintText: '检索本机已授权历史',
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清除检索',
                            onPressed: () {
                              _search.clear();
                              setState(() {});
                            },
                            icon: const LunaGlyph.close(),
                          ),
                  ),
                ),
              ),
              Expanded(
                child: feedMessages.isEmpty
                    ? const Center(child: Text('在这里开始'))
                    : LunaChatFeed(
                        conversationId: 'perlica-private',
                        messages: feedMessages,
                        characterDisplayName: '小佩',
                        inputBarHeightListenable: inputBarVisibleHeight,
                        drawerHeightListenable: drawerHeight,
                        onReply: (id) => setState(() => _replyId = id),
                      ),
              ),
               if (once != null)
                SingleChildScrollView(
                  padding: const EdgeInsets.all(10),
                  child: Text(once, key: const ValueKey('perlica_once_answer')),
                ),
            ],
          ),
        ),
        Wrap(
          children: [
            ChoiceChip(
              label: const Text('短聊'),
              selected: !_once,
              onSelected: _verified
                  ? (_) {
                      setState(() {
                        _once = false;
                        _onceAnswer = null;
                      });
                    }
                  : null,
            ),
            ChoiceChip(
              label: const Text('仅本次'),
              selected: _once,
              onSelected: _verified
                  ? (_) {
                      setState(() {
                        _once = true;
                        _onceAnswer = null;
                      });
                    }
                  : null,
            ),
          ],
        ),
        LunaKeyboardAwareInputBarSlot(
          drawerHeight: drawerHeight,
          panelLayoutHeight: panelLayoutHeight,
          panel: IgnorePointer(
            ignoring: !composerDrawer.isPanel,
            child: ExcludeSemantics(
              excluding: !composerDrawer.isPanel,
              child: LunaComposerPanel(
                drawer: visiblePanel,
                onAlbum: () {},
                onCamera: () {},
                onManageStickers: () {},
                onSticker: (_) {},
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: LiquidGlassInputBar(
                  controller: _draft,
                  focusNode: composerFocus,
                  replySource: replySource(),
                  onCancelReply: () => setState(() => _replyId = null),
                  onChanged: (_) => _initiative.invalidate(
                    PerlicaInitiativeStopReason.activity,
                  ),
                  onSubmit: (message) {
                    if (!_verified ||
                        message.photos.isNotEmpty ||
                        message.text.trim().isEmpty) {
                      return false;
                    }
                    if (_replyId != null) {
                      setState(() => _status = '引用发送尚未接入专用协议；请取消引用后发送。');
                      return false;
                    }
                    _draft.value = TextEditingValue(
                      text: message.text,
                      selection: TextSelection.collapsed(
                        offset: message.text.length,
                      ),
                    );
                    _compose();
                    return true;
                  },
                  onVisibleHeightChanged: updateInputBarHeight,
                  moreOpen: composerDrawer == LunaComposerDrawer.more,
                  stickersOpen: composerDrawer == LunaComposerDrawer.stickers,
                  onMore: null,
                  onStickers: null,
                  closeComposer: closeComposer,
                  fieldLabel: '输入一句话',
                  visibleSendLabel: '发送',
                  hideEmptyTrailingButton: true,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _btn(String s, VoidCallback f, bool enabled) =>
      TextButton(onPressed: enabled ? f : null, child: Text(s));
  Widget _manage() {
    final preview = _confirmationCode != null;
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        _statusLine(),
        _card('目标与偏好', [
          _btn('返回聊天', () {
            _initiative.invalidate(PerlicaInitiativeStopReason.routeChanged);
            setState(() {
              _managing = false;
              _edit = null;
              _managed = null;
              _onceAnswer = null;
            });
          }, _verified),
          _btn('刷新状态', _refresh, _live),
          _btn('获取列表', _list, _verified && _session!.recall),
          if (_write)
            ...[_Edit.goal, _Edit.preference].map(
              (e) => _btn(e == _Edit.goal ? '新目标' : '新偏好', () {
                setState(() {
                  _managing = true;
                  _edit = e;
                });
              }, true),
            ),
        ]),
        if (_choices.isNotEmpty)
          _card('选择目标或偏好', [
            for (final c in _choices)
              ChoiceChip(
                label: Text('${c.n}. ${c.kind} · ${c.title}'),
                selected: identical(c, _choice),
                onSelected: _verified ? (_) => _pick(c) : null,
              ),
            if (_choice != null) ...[
              _btn('查看所选', _view, _verified),
              _btn('接着聊', () {
                setState(() {
                  _managing = true;
                  _edit = _Edit.follow;
                });
              }, _verified),
              if (_write)
                ...[_Edit.correct, _Edit.feedback, _Edit.remove].map(
                  (e) => _btn(
                    switch (e) {
                      _Edit.correct => '更正',
                      _Edit.feedback => '反馈',
                      _Edit.remove => '撤回',
                      _ => '',
                    },
                    () {
                      setState(() {
                        _managing = true;
                        _edit = e;
                      });
                    },
                    true,
                  ),
                ),
            ],
          ]),
        if (_edit != null)
          _card(
            switch (_edit!) {
              _Edit.goal => '新目标',
              _Edit.preference => '新偏好',
              _Edit.follow => '接着聊',
              _Edit.correct => '更正',
              _Edit.feedback => '反馈',
              _Edit.remove => '撤回',
            },
            [
              _edit == _Edit.remove
                  ? const Text('撤回选中项需预览后确认。')
                  : _field(
                      _draft,
                      _edit == _Edit.goal || _edit == _Edit.preference
                          ? '主题｜内容'
                          : '围绕所选事项写一句',
                    ),
              FilledButton(
                onPressed: _verified ? _submitEdit : null,
                child: Text(_edit == _Edit.follow ? '发送' : '发送并预览'),
              ),
            ],
          ),
        if (_onceAnswer != null &&
            _managing &&
            _initiative.presentation?.mode != PerlicaInitiativeMode.calendar)
          _card('主动试验 · 未保存', [
            Text(_onceAnswer!, key: const ValueKey('perlica_once_answer')),
          ]),
        if (_initiative.state == PerlicaInitiativeState.presented &&
            _initiative.presentation?.mode == PerlicaInitiativeMode.calendar)
          _card('日历草稿建议', [
            Text(_onceAnswer ?? '来源：接着所选目标（本次列表）'),
            FilledButton(
              onPressed: _calendarConfirm,
              child: const Text('确认创建显示的日历草稿'),
            ),
            TextButton(
              onPressed: () {
                _initiative.dismiss();
                setState(() {
                  _onceAnswer = null;
                  _status = '已取消日历草稿建议。';
                });
              },
              child: const Text('取消建议'),
            ),
          ]),
        if (_managed != null)
          _card(preview ? '本次预览 · 尚未写入' : '所选事项', [
            Text(_managed!),
            if (preview)
              Text(
                '一次性确认码：$_confirmationCode（最多 120 秒）',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            if (preview) _field(_code, '手动输入六位码', code: true),
            if (preview)
              Wrap(
                children: [
                  _btn('确认此预览', () => _confirm(true), _write),
                  _btn('取消此预览', () => _confirm(false), _write),
                ],
              ),
          ]),
      ],
    );
  }

  Future<void> _historyDialog() async {
    if (!_mayReadLocalHistory || _historyRoute != null) return;
    _initiative.dismiss();
    if (_onceAnswer != null) setState(() => _onceAnswer = null);
    final epoch = ++_historyEpoch;
    try {
      final status = await PerlicaHistory.status();
      if (!_historyCurrent(epoch) || !_mayReadLocalHistory) return;
      var on = status.enabled && status.consented;
      final entries = on
          ? await PerlicaHistory.loadEntries()
          : const <PerlicaHistoryEntry>[];
      if (!_historyCurrent(epoch) || !_mayReadLocalHistory) return;
      setState(() {
        _history = on;
        _historySettingKnown = true;
        _replyId = null;
        _historyEntries
          ..clear()
          ..addAll(entries);
      });
      bool changing = false;
      final route = DialogRoute<void>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, update) => AlertDialog(
            title: const Text('小佩本机历史'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('共 ${on ? _historyEntries.length : 0} 条。历史仅本机保存，不载入模型；仅成功普通短聊可写入。'),
                SwitchListTile(
                  title: const Text('启用历史'),
                  value: on,
                  onChanged: changing ? null : (v) async {
                    if (!_historyCurrent(epoch) || !_mayReadLocalHistory) return;
                    update(() => changing = true);
                    try {
                      if (v) {
                      final consentRoute = DialogRoute<bool>(
                        context: c,
                        builder: (d) => AlertDialog(
                          title: const Text('本人授权'),
                          content: const Text('我同意今后成功普通短聊加密保存在本机，不发送给模型。'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(d, false),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(d, true),
                              child: const Text('同意'),
                            ),
                          ],
                        ),
                      );
                      _historyConsentRoute = consentRoute;
                      final ok = await Navigator.of(c).push(consentRoute);
                      if (identical(_historyConsentRoute, consentRoute)) _historyConsentRoute = null;
                      if (ok != true || !c.mounted || !_historyCurrent(epoch) ||
                          !_mayReadLocalHistory) return;
                      await PerlicaHistory.setEnabled(true, exactConsent: true);
                      if (!c.mounted || !_historyCurrent(epoch) || !_mayReadLocalHistory) return;
                      final confirmed = await PerlicaHistory.status();
                      if (!c.mounted || !_historyCurrent(epoch) || !_mayReadLocalHistory ||
                          !confirmed.enabled || !confirmed.consented) return;
                      final updated = await PerlicaHistory.loadEntries();
                      if (!c.mounted || !_historyCurrent(epoch) || !_mayReadLocalHistory) return;
                      setState(() {
                        _history = true;
                        _historyEntries
                          ..clear()
                          ..addAll(updated);
                      });
                      on = true;
                    } else {
                      // Hide before the asynchronous mutation. Invalidate any
                      // in-flight save receipts captured before the disable.
                      setState(() {
                        _historyWriteEpoch++;
                        _history = false;
                        _historyEntries.clear();
                        _search.clear();
                        _replyId = null;
                      });
                      update(() => on = false);
                      await PerlicaHistory.setEnabled(false);
                    }
                    } catch (_) {
                      if (_historyCurrent(epoch)) setState(() {
                        _history = false;
                        _historySettingKnown = false;
                        _historyEntries.clear();
                        _search.clear();
                        _replyId = null;
                        _status = '本机历史状态未知，正文已隐藏。';
                      });
                      on = false;
                    } finally {
                      if (c.mounted && _historyCurrent(epoch)) update(() => changing = false);
                    }
                  },
                ),
                if (on && _history && _historyCurrent(epoch) && _historyEntries.isNotEmpty)
                  SizedBox(
                    // AlertDialog measures intrinsic width. The bounds are
                    // further clamped by the dialog on narrow displays.
                    width: 300,
                    height: 240,
                    child: ListView.builder(
                      itemCount: _historyEntries.length,
                      itemBuilder: (_, index) {
                        final e = _historyEntries[index];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [Text(e.userText), Text(e.assistantText)],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('关闭'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('完成'),
              ),
            ],
          ),
        ),
      );
      _historyRoute = route;
      await Navigator.of(context).push(route);
      if (identical(_historyRoute, route)) _historyRoute = null;
    } catch (_) {
      if (_historyCurrent(epoch)) setState(() {
        _clearHistoryProjection(resetSetting: true);
        _status = '本机历史暂不可用。';
      });
    }
  }

  Future<void> _clearHistory() async {
    if (!_foreground || _useSync || _historyClearing) return;
    final epoch = _historyEpoch;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清除本机历史？'),
        content: const Text('这会删除本机已保存的小佩短聊记录，且无法撤回。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清除历史'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_historyCurrent(epoch)) return;
    if (_sending) _disconnect(_unknown, unknown: true);
    // Remove both persisted projections and the same page's in-memory copies.
    // Any already-issued write uses the Android vault's serial executor;
    // do not accept its delayed receipt after this epoch change.
    setState(() {
      _clearHistoryProjection(resetSetting: true);
      _historyClearing = true;
      _historySettingKnown = true;
      _messages.clear();
      _onceAnswer = null;
      _draft.clear();
    });
    final clearedEpoch = _historyEpoch;
    try {
      await PerlicaHistory.clear();
      if (_historyCurrent(clearedEpoch))
        setState(() {
          _history = false;
          _historyEntries.clear();
          _status = '本机历史已清除。';
        });
    } catch (_) {
      if (_historyCurrent(clearedEpoch)) setState(() {
        _historySettingKnown = false;
        _status = '清除失败；历史状态未知。';
      });
    } finally {
      if (mounted) setState(() => _historyClearing = false);
    }
  }

  Future<void> _initiativeOptions() async {
    final item = _choice, until = _listUntil;
    if (!_verified || _busy || item == null || until == null || _now >= until)
      return;
    final result =
        await showDialog<({PerlicaInitiativeMode mode, int seconds})>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('主动试验 · 前台一次'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final e in {
                  PerlicaInitiativeMode.chat: '温和开场',
                  PerlicaInitiativeMode.organize: '反思建议',
                  PerlicaInitiativeMode.calendar: '日历草稿建议',
                }.entries)
                  ListTile(
                    title: Text(e.value),
                    onTap: () async {
                      final seconds = await showDialog<int>(
                        context: c,
                        builder: (d) => AlertDialog(
                          title: Text(e.value),
                          content: const Text('选择前台空闲时间；输入、离开或列表变化都会取消。'),
                          actions: [
                            for (final n in [15, 30, 60])
                              TextButton(
                                onPressed: () => Navigator.pop(d, n),
                                child: Text('$n 秒'),
                              ),
                          ],
                        ),
                      );
                      if (seconds != null && c.mounted)
                        Navigator.pop(c, (mode: e.key, seconds: seconds));
                    },
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('取消'),
              ),
            ],
          ),
        );
    if (result == null || !mounted || _choice != item || _listUntil != until)
      return;
    final now = DateTime.now();
    final ok = _initiative.arm(
      number: item.n,
      expiresAt: now.add(until - _now),
      connectionId: 'perlica-connection-$_connectionSerial',
      mode: result.mode,
      idleSeconds: result.seconds,
      verified: _verified,
      connected: _secret != null,
      foreground: _foreground,
      selected: _choice == item,
      busy: _busy,
      night: now.hour >= 22 || now.hour < 7,
    );
    setState(() => _status = ok ? '已启动一次性前台主动试验；任何活动会取消。' : '本轮试验未启动，可继续正常聊天。');
  }

  void _initiativeResult() {
    final p = _initiative.presentation;
    if (_initiative.state == PerlicaInitiativeState.presented && p != null) {
      final time = p.calendarBegin == null
          ? ''
          : '\n时间：${p.calendarBegin} – ${p.calendarEnd}';
      final label = switch (p.mode) {
        PerlicaInitiativeMode.chat => '小佩主动 · 试验',
        PerlicaInitiativeMode.organize => '未保存的想法',
        PerlicaInitiativeMode.calendar => '日历草稿建议',
      };
      if (_onceAnswer == null)
        _onceAnswer = '${p.sourceHeader}\n$label\n${p.text}$time';
    } else if (_initiative.state == PerlicaInitiativeState.silent) {
      _status = '本次主动试验选择暂不打扰。';
    } else if (_initiative.state == PerlicaInitiativeState.failed) {
      _status = '主动试验失败；不要重发。';
    } else if (_initiative.state == PerlicaInitiativeState.stopped) {
      _status = '主动试验已停止。';
    }
  }

  Future<void> _calendarConfirm() async {
    if (!_initiative.beginCalendarConfirmation()) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('确认创建日历草稿'),
        content: Text(
          '请核对建议时间：${_initiative.presentation?.calendarBegin} – ${_initiative.presentation?.calendarEnd}。只创建草稿，不会自动保存。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (yes == true) {
      final ok = await _initiative.confirmCalendarDraft();
      if (mounted)
        setState(() {
          _status = ok ? '已交给日历应用创建草稿，尚未保存。' : '结果未明，请检查日历，不要重试。';
          if (!ok) _onceAnswer = null;
        });
    } else {
      _initiative.invalidate(PerlicaInitiativeStopReason.cancelled);
    }
  }

  Widget _syncPage() {
    final session = widget.syncSession!;
    final snapshot = session.snapshot;
    final sameBinding = session.bindingRevision == _syncBindingRevision;
    final live = _syncVerified && !_syncClosed && _foreground && sameBinding &&
        _syncReview == null && !_syncReviewNeedsRefresh &&
        snapshot.timeline.version == _syncDisplayedVersion;
    final rows = live
        ? PerlicaNativeTimeline.projectSync(snapshot)
        : const <LunaChatMessage>[];
    final canSend = _canSendSync(snapshot);
    final canReview = _lastCanReviewSync = _canReviewSync(session, snapshot);
    // Offline drafts are ephemeral, never part of a transport request or
    // queue. A fresh authorization and another explicit tap are required.
    final showComposer = !_syncClosed && _foreground && sameBinding &&
        _syncReview == null && !_syncReviewNeedsRefresh &&
        !(_busy && _resumeRead != null) &&
        (snapshot.status == PerlicaSyncStatus.offline ||
            (snapshot.status == PerlicaSyncStatus.connected &&
                snapshot.capability == PerlicaSyncCapability.chatOnly &&
                snapshot.timeline.enabled && (_syncVerified || _busy)));
    final canRefresh = !_busy && _foreground && !_syncClosed &&
        (snapshot.status == PerlicaSyncStatus.offline ||
            snapshot.status == PerlicaSyncStatus.connected);
    return PopScope<void>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && mounted) setState(() => _leaveSync(closed: true));
      },
      child: Scaffold(
        key: PerlicaScreen.screenKey,
        backgroundColor: LunaThemeScope.of(context).chatBackgroundColor,
        resizeToAvoidBottomInset: true,
        body: LunaPageBackdrop(
          isChat: true,
          adaptiveGlass: true,
          child: SafeArea(
            child: Column(
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: [
                    TextButton(
                      onPressed: () => Navigator.maybePop(context),
                      child: const Text('返回'),
                    ),
                    const Text('小佩 · 专用会话'),
                    _btn('刷新', _connectSync, canRefresh),
                    _btn('撤权', _revokeSync, _foreground && !_syncClosed &&
                        _syncReview == null &&
                        snapshot.status != PerlicaSyncStatus.revoked &&
                        snapshot.status != PerlicaSyncStatus.unpaired),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: _statusLine(),
                ),
                if (canReview)
                  OutlinedButton(
                    onPressed: _reviewSync,
                    child: const Text('核对并封口'),
                  ),
                Expanded(
                  child: rows.isEmpty
                      ? const Center(child: Text('暂无已核验的历史'))
                      : LunaChatFeed(
                          conversationId: 'perlica-sync-private',
                          messages: rows,
                          characterDisplayName: '小佩',
                          inputBarHeightListenable: inputBarVisibleHeight,
                          drawerHeightListenable: drawerHeight,
                        ),
                ),
                if (showComposer) ...[
                  if (!canSend)
                    const Text('本页草稿 · 不自动发送'),
                  LunaKeyboardAwareInputBarSlot(
                    drawerHeight: drawerHeight,
                    panelLayoutHeight: panelLayoutHeight,
                    panel: const SizedBox.shrink(),
                    child: LiquidGlassInputBar(
                      controller: _draft,
                      focusNode: composerFocus,
                      onSubmit: !canSend ? null : (message) {
                        if (message.photos.isNotEmpty ||
                            message.replyToMessageId != null) return false;
                        return _sendSync(message.text.trim());
                      },
                      onVisibleHeightChanged: updateInputBarHeight,
                      closeComposer: closeComposer,
                      fieldLabel: '输入一句话',
                      visibleSendLabel: '发送',
                      hideEmptyTrailingButton: true,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_useSync) return _syncPage();
    final established = _secret != null && _session != null && _accepted;
    final selected =
        _choice != null && _listUntil != null && _now < _listUntil!;
    return PopScope<void>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && mounted) {
          _disconnect('页面已关闭，内存正文已清除。');
        }
      },
      child: Scaffold(
        key: PerlicaScreen.screenKey,
        backgroundColor: LunaThemeScope.of(context).chatBackgroundColor,
      resizeToAvoidBottomInset: true,
      body: LunaPageBackdrop(
        isChat: true,
        adaptiveGlass: true,
        child: SafeArea(
          child: Column(
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const SizedBox(width: 12),
                    CustomPaint(
                      size: const Size(32, 32),
                      painter: const _Mark(),
                    ),
                    const SizedBox(width: 8),
                    const Text('小佩'),
                    TextButton(
                      onPressed: () {
                        _initiative.dismiss();
                        _onceAnswer = null;
                        Navigator.maybePop(context);
                      },
                      child: const Text('返回'),
                    ),
                    TextButton(
                      onPressed: _mayReadLocalHistory ? _historyDialog : null,
                      child: const Text('历史'),
                    ),
                    TextButton(
                      onPressed: _foreground && !_historyClearing ? _clearHistory : null,
                      child: const Text('清除历史'),
                    ),
                    if (_initiative.state == PerlicaInitiativeState.presented &&
                        _initiative.presentation?.mode !=
                            PerlicaInitiativeMode.calendar)
                      TextButton(
                        onPressed: () => setState(() => _managing = true),
                        child: const Text('查看主动结果'),
                      ),
                    if (established &&
                        selected &&
                        _session!.recall &&
                        _initiative.state == PerlicaInitiativeState.idle)
                      TextButton(
                        onPressed: _initiativeOptions,
                        child: const Text('主动试验'),
                      ),
                    if (_initiative.state == PerlicaInitiativeState.armed)
                      TextButton(
                        onPressed: () {
                          _initiative.dismiss();
                          setState(() => _status = '已取消本次主动试验。');
                        },
                        child: const Text('取消主动'),
                      ),
                    if (_secret != null || _busy)
                      TextButton(
                        onPressed: () => _disconnect('已断开，页面内容已清除。'),
                        child: const Text('断开'),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: !established
                    ? _entry()
                    : _managing
                    ? _manage()
                    : _chat(),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

class _Mark extends CustomPainter {
  const _Mark();
  @override
  void paint(Canvas c, Size s) {
    final p = Paint()..color = const Color(0xFF83E6CC);
    final r = s.shortestSide;
    c.drawCircle(
      s.center(Offset.zero),
      r * .26,
      p
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
    c.drawCircle(s.center(Offset.zero), r * .1, p..style = PaintingStyle.fill);
  }

  @override
  bool shouldRepaint(covariant _Mark old) => false;
}
